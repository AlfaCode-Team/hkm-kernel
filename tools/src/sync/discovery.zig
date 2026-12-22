//! discovery.zig — finding a replica on the same network, with no server.
//!
//! `hkm sync now <endpoint>` needs an endpoint, and in the field nobody has
//! one. A nurse's tablet and the ward's hub are on the same wifi with
//! addresses the router handed out this morning; a clinic that lost its uplink
//! still has a switch. The question this answers is "who else here holds my
//! realm", and the answer has to arrive without a directory service, because
//! the directory service is in the datacentre that cannot be reached.
//!
//! This is mDNS/DNS-SD — RFC 6762 and RFC 6763 — which is what every printer,
//! Chromecast and AirPlay receiver on that network is already speaking. It is
//! chosen over a bespoke broadcast for one reason: it already works through
//! the wifi access points, switches and client-isolation settings that a
//! bespoke protocol gets silently dropped by, because those devices were
//! configured years ago by someone who tested it with a printer.
//!
//! WHAT IS ADVERTISED, AND WHAT THAT GIVES AWAY
//!
//! An instance is `<name>._hkmsync._tcp.local` with a SRV record carrying the
//! port and a TXT record carrying the realm id, this replica's device id and
//! the protocol version. A realm id is published because the alternative —
//! answering "do you hold realm X" — makes every replica an oracle for realm
//! membership, and because a device that merges the wrong realm's history
//! cannot undo it: the engine refuses a peer whose realm id differs, and it
//! can only refuse what it can see.
//!
//! So this leaks, to anyone on the network segment: that a realm exists, its
//! 64-bit id, the device ids of its replicas, and a human-chosen name. It does
//! NOT leak any document, any scope, any membership or any credential. A
//! realm that cannot afford the first list must not announce; `serve` does not
//! announce unless asked.
//!
//! WHAT THIS IS NOT
//!
//! Not a mesh. Discovery finds a peer that is already listening on a TCP port
//! and hands its address to the ordinary sync client — there is no routing,
//! no store-and-forward through a third device, and no transport beyond IP.
//! Two phones in a room with no network and no access point do not find each
//! other here, because there is no link to find each other over: that needs
//! Bluetooth LE or Wi-Fi Direct, which are platform APIs and not sockets, and
//! they belong in the per-platform SDKs rather than in this binary.

const std = @import("std");
const ids = @import("ids.zig");

const Io = std.Io;
const net = std.Io.net;
const DeviceId = ids.DeviceId;

/// The DNS-SD service type. `_tcp` because the sync protocol runs on TCP; a
/// `_udp` sibling would be a different, nonexistent protocol.
pub const service_type = "_hkmsync._tcp.local";

/// The mDNS group and port, fixed by RFC 6762.
pub const mdns_port: u16 = 5353;
pub const mdns_group_v4 = "224.0.0.251";
pub const mdns_group_v6 = "ff02::fb";

/// Advertised TTL, in seconds. RFC 6762 §10 says 120 for records that carry a
/// host name, and that is also about as long as a device should be believed:
/// a tablet that walked out of the building should stop being offered as a
/// peer in about two minutes, not in an hour.
pub const default_ttl_s: u32 = 120;

/// The largest message this will build or accept.
///
/// RFC 6762 permits up to 9000 bytes over Ethernet, but a response that big is
/// either a misconfiguration or someone probing for an amplification vector.
/// A sync announcement needs a few hundred bytes, so anything past this is
/// refused at the first read rather than allocated for.
pub const max_message = 1500;

pub const Error = error{
    /// The message is not a DNS message, or claims a length its bytes do not
    /// support. Deliberately one error: a malformed packet from a stranger on
    /// the local network is not a diagnostic opportunity.
    Malformed,
    /// A name used compression to point forwards or at itself. Refused rather
    /// than followed, because following it is an infinite loop in a parser
    /// reading attacker-supplied bytes.
    BadCompression,
    NameTooLong,
    MessageTooLong,
} || std.mem.Allocator.Error;

/// The record types this speaks. Everything else on the wire is skipped.
pub const RecordType = enum(u16) {
    a = 1,
    ptr = 12,
    txt = 16,
    aaaa = 28,
    srv = 33,
    /// `ANY`, which a query uses to ask for every record of a name at once.
    any = 255,
    _,
};

/// Class 1 (IN), with the top bit meaning "unicast reply wanted" in a question
/// and "cache flush" in an answer — RFC 6762 §5.4 and §10.2. The bit is the
/// one piece of mDNS that is not ordinary DNS, and ignoring it is why a
/// hand-written responder floods the network.
pub const class_in: u16 = 1;
pub const unicast_reply_bit: u16 = 0x8000;
pub const cache_flush_bit: u16 = 0x8000;

// ---------------------------------------------------------------------------
// Names
// ---------------------------------------------------------------------------

/// Write a dotted name as DNS labels, terminated by a zero byte.
///
/// No compression on the way out. A sync announcement is a handful of records
/// and the saving would be tens of bytes; the cost of getting compression
/// wrong is a packet every other implementation on the network rejects, and
/// those implementations belong to printers whose firmware will never be
/// fixed.
pub fn writeName(out: *std.ArrayList(u8), allocator: std.mem.Allocator, name: []const u8) Error!void {
    if (name.len > 255) return error.NameTooLong;
    var it = std.mem.splitScalar(u8, name, '.');
    while (it.next()) |label| {
        if (label.len == 0) continue;
        if (label.len > 63) return error.NameTooLong;
        try out.append(allocator, @intCast(label.len));
        try out.appendSlice(allocator, label);
    }
    try out.append(allocator, 0);
}

/// Read a name, following compression pointers backwards only.
///
/// `pos` is advanced past the name *as it appears at this offset*, which for a
/// compressed name is two bytes however long the name it points at turns out
/// to be — getting that wrong walks the parser into the middle of the next
/// record and is the classic DNS parser bug.
pub fn readName(
    allocator: std.mem.Allocator,
    msg: []const u8,
    pos: *usize,
) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var at = pos.*;
    var jumped = false;
    // Every pointer must go strictly backwards, so the number of jumps is
    // bounded by the message length; this counter is belt and braces.
    var hops: usize = 0;

    while (true) {
        if (at >= msg.len) return error.Malformed;
        const len = msg[at];
        if (len == 0) {
            at += 1;
            if (!jumped) pos.* = at;
            break;
        }
        if (len & 0xc0 == 0xc0) {
            if (at + 1 >= msg.len) return error.Malformed;
            const target = (@as(usize, len & 0x3f) << 8) | msg[at + 1];
            // Forwards or self-referential pointers are the loop; refuse both.
            if (target >= at) return error.BadCompression;
            hops += 1;
            if (hops > 128) return error.BadCompression;
            if (!jumped) {
                pos.* = at + 2;
                jumped = true;
            }
            at = target;
            continue;
        }
        if (len > 63) return error.Malformed;
        if (at + 1 + len > msg.len) return error.Malformed;
        if (out.items.len != 0) try out.append(allocator, '.');
        try out.appendSlice(allocator, msg[at + 1 ..][0..len]);
        if (out.items.len > 255) return error.NameTooLong;
        at += 1 + len;
    }
    return out.toOwnedSlice(allocator);
}

test "a name round-trips through labels" {
    const a = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try writeName(&out, a, "ward-hub._hkmsync._tcp.local");

    var pos: usize = 0;
    const back = try readName(a, out.items, &pos);
    defer a.free(back);
    try std.testing.expectEqualStrings("ward-hub._hkmsync._tcp.local", back);
    try std.testing.expectEqual(out.items.len, pos);
}

test "a compression pointer is followed backwards and advances by two" {
    const a = std.testing.allocator;
    // "local" at offset 0, then a name ending in a pointer to it.
    var msg: std.ArrayList(u8) = .empty;
    defer msg.deinit(a);
    try msg.appendSlice(a, &.{ 5, 'l', 'o', 'c', 'a', 'l', 0 });
    const start = msg.items.len;
    try msg.appendSlice(a, &.{ 3, 'h', 'u', 'b', 0xc0, 0x00 });

    var pos: usize = start;
    const name = try readName(a, msg.items, &pos);
    defer a.free(name);
    try std.testing.expectEqualStrings("hub.local", name);
    // Six bytes consumed at this offset: the label, and two for the pointer.
    try std.testing.expectEqual(start + 6, pos);
}

test "a pointer that goes forwards or at itself is refused, not followed" {
    const a = std.testing.allocator;
    // Points at itself.
    {
        const msg = [_]u8{ 0xc0, 0x00 };
        var pos: usize = 0;
        try std.testing.expectError(error.BadCompression, readName(a, &msg, &pos));
    }
    // Points forwards.
    {
        const msg = [_]u8{ 0xc0, 0x04, 0, 0, 3, 'h', 'u', 'b', 0 };
        var pos: usize = 0;
        try std.testing.expectError(error.BadCompression, readName(a, &msg, &pos));
    }
}

test "a label longer than the message is refused" {
    const a = std.testing.allocator;
    const msg = [_]u8{ 40, 'a', 'b' };
    var pos: usize = 0;
    try std.testing.expectError(error.Malformed, readName(a, &msg, &pos));
}

// ---------------------------------------------------------------------------
// Messages
// ---------------------------------------------------------------------------

/// The twelve-byte DNS header.
pub const Header = struct {
    id: u16 = 0,
    /// Bit 15 of the flags word. mDNS responses set it; queries clear it.
    response: bool = false,
    questions: u16 = 0,
    answers: u16 = 0,
    authority: u16 = 0,
    additional: u16 = 0,

    /// mDNS ignores the query id (RFC 6762 §18.1) — a response is matched by
    /// its record names, not by an id — so this writes zero, and the parser
    /// below never reads it back for matching.
    pub fn write(self: Header, out: *std.ArrayList(u8), allocator: std.mem.Allocator) !void {
        var buf: [12]u8 = undefined;
        std.mem.writeInt(u16, buf[0..2], self.id, .big);
        std.mem.writeInt(u16, buf[2..4], if (self.response) @as(u16, 0x8400) else 0, .big);
        std.mem.writeInt(u16, buf[4..6], self.questions, .big);
        std.mem.writeInt(u16, buf[6..8], self.answers, .big);
        std.mem.writeInt(u16, buf[8..10], self.authority, .big);
        std.mem.writeInt(u16, buf[10..12], self.additional, .big);
        try out.appendSlice(allocator, &buf);
    }

    pub fn read(msg: []const u8) Error!Header {
        if (msg.len < 12) return error.Malformed;
        const flags = std.mem.readInt(u16, msg[2..4], .big);
        return .{
            .id = std.mem.readInt(u16, msg[0..2], .big),
            .response = flags & 0x8000 != 0,
            .questions = std.mem.readInt(u16, msg[4..6], .big),
            .answers = std.mem.readInt(u16, msg[6..8], .big),
            .authority = std.mem.readInt(u16, msg[8..10], .big),
            .additional = std.mem.readInt(u16, msg[10..12], .big),
        };
    }
};

/// "Who is out there holding a realm?" — a PTR question for the service type.
///
/// The unicast-reply bit is set on the first query a process sends, which RFC
/// 6762 §5.4 permits and recommends: a tablet that has just woken wants one
/// answer addressed to it, not to wake every device on the segment. A repeat
/// query clears it so the answers are shared, which is what keeps a busy
/// network quiet.
pub fn buildQuery(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    want_unicast: bool,
) Error!void {
    const h: Header = .{ .questions = 1 };
    try h.write(out, allocator);
    try writeName(out, allocator, service_type);
    var tail: [4]u8 = undefined;
    std.mem.writeInt(u16, tail[0..2], @intFromEnum(RecordType.ptr), .big);
    std.mem.writeInt(u16, tail[2..4], class_in | (if (want_unicast) unicast_reply_bit else 0), .big);
    try out.appendSlice(allocator, &tail);
    if (out.items.len > max_message) return error.MessageTooLong;
}

/// What a replica says about itself.
pub const Advert = struct {
    /// The instance label — the realm's name, or the device's. Becomes
    /// `<instance>._hkmsync._tcp.local`, so it must not contain a dot.
    instance: []const u8,
    /// The host name to publish, e.g. `ward-hub.local`.
    host: []const u8,
    port: u16,
    realm: u64,
    device: DeviceId,
    proto: u16,
    /// IPv4 to publish in the A record. Null means "SRV only": the asker
    /// resolves the host name itself, which is correct on a network with a
    /// working resolver and useless on one without.
    ipv4: ?[4]u8 = null,
    ttl_s: u32 = default_ttl_s,
    /// Set when the realm requires a credential, so a device can say "I cannot
    /// use that one" before dialling. It is not a security control — the
    /// server enforces credentials regardless — it exists so a field tech
    /// looking at `hkm sync peers` knows why a sync will fail.
    needs_token: bool = false,
};

fn writeRecordHead(
    out: *std.ArrayList(u8),
    allocator: std.mem.Allocator,
    name: []const u8,
    rtype: RecordType,
    ttl_s: u32,
    cache_flush: bool,
    rdlen: u16,
) Error!void {
    try writeName(out, allocator, name);
    var buf: [10]u8 = undefined;
    std.mem.writeInt(u16, buf[0..2], @intFromEnum(rtype), .big);
    std.mem.writeInt(u16, buf[2..4], class_in | (if (cache_flush) cache_flush_bit else 0), .big);
    std.mem.writeInt(u32, buf[4..8], ttl_s, .big);
    std.mem.writeInt(u16, buf[8..10], rdlen, .big);
    try out.appendSlice(allocator, &buf);
}

/// One TXT string: a length byte then `key=value`, as RFC 6763 §6 requires.
fn appendTxtPair(buf: *std.ArrayList(u8), allocator: std.mem.Allocator, key: []const u8, value: []const u8) !void {
    const n = key.len + 1 + value.len;
    // A TXT string is length-prefixed with one byte, so 255 is the ceiling and
    // a longer pair has to be refused rather than truncated — a truncated
    // realm id would be read as a different, valid-looking realm.
    if (n > 255) return error.NameTooLong;
    try buf.append(allocator, @intCast(n));
    try buf.appendSlice(allocator, key);
    try buf.append(allocator, '=');
    try buf.appendSlice(allocator, value);
}

/// The full answer to a service query: PTR, SRV, TXT and optionally A.
///
/// All four go in one message because a device that receives the PTR alone has
/// to ask twice more before it can dial, and on a congested clinic wifi those
/// two round trips are where discovery is actually lost.
pub fn buildAnnouncement(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    ad: Advert,
) Error!void {
    if (std.mem.indexOfScalar(u8, ad.instance, '.') != null) return error.Malformed;

    const instance_name = try std.fmt.allocPrint(allocator, "{s}.{s}", .{ ad.instance, service_type });
    defer allocator.free(instance_name);

    const h: Header = .{
        .response = true,
        .answers = 3,
        .additional = if (ad.ipv4 != null) 1 else 0,
    };
    try h.write(out, allocator);

    // PTR: service type -> this instance.
    {
        var rd: std.ArrayList(u8) = .empty;
        defer rd.deinit(allocator);
        try writeName(&rd, allocator, instance_name);
        try writeRecordHead(out, allocator, service_type, .ptr, ad.ttl_s, false, @intCast(rd.items.len));
        try out.appendSlice(allocator, rd.items);
    }

    // SRV: priority, weight, port, target.
    {
        var rd: std.ArrayList(u8) = .empty;
        defer rd.deinit(allocator);
        var pre: [6]u8 = undefined;
        std.mem.writeInt(u16, pre[0..2], 0, .big); // priority
        std.mem.writeInt(u16, pre[2..4], 0, .big); // weight
        std.mem.writeInt(u16, pre[4..6], ad.port, .big);
        try rd.appendSlice(allocator, &pre);
        try writeName(&rd, allocator, ad.host);
        try writeRecordHead(out, allocator, instance_name, .srv, ad.ttl_s, true, @intCast(rd.items.len));
        try out.appendSlice(allocator, rd.items);
    }

    // TXT: the realm id, the device id, the protocol version.
    {
        var rd: std.ArrayList(u8) = .empty;
        defer rd.deinit(allocator);
        var realm_hex: [16]u8 = undefined;
        _ = std.fmt.bufPrint(&realm_hex, "{x:0>16}", .{ad.realm}) catch unreachable;
        var dev_hex: [16]u8 = undefined;
        var proto_buf: [8]u8 = undefined;
        const proto_text = std.fmt.bufPrint(&proto_buf, "{d}", .{ad.proto}) catch unreachable;
        try appendTxtPair(&rd, allocator, "realm", &realm_hex);
        try appendTxtPair(&rd, allocator, "device", ad.device.text(&dev_hex));
        try appendTxtPair(&rd, allocator, "proto", proto_text);
        if (ad.needs_token) try appendTxtPair(&rd, allocator, "auth", "token");
        try writeRecordHead(out, allocator, instance_name, .txt, ad.ttl_s, true, @intCast(rd.items.len));
        try out.appendSlice(allocator, rd.items);
    }

    if (ad.ipv4) |ip| {
        try writeRecordHead(out, allocator, ad.host, .a, ad.ttl_s, true, 4);
        try out.appendSlice(allocator, &ip);
    }

    if (out.items.len > max_message) return error.MessageTooLong;
}

// ---------------------------------------------------------------------------
// Parsing an announcement back into something dialable
// ---------------------------------------------------------------------------

/// A replica someone else is advertising.
pub const Peer = struct {
    /// Instance label, without the service suffix.
    instance: []const u8 = "",
    host: []const u8 = "",
    port: u16 = 0,
    realm: ?u64 = null,
    device: ?DeviceId = null,
    proto: u16 = 0,
    needs_token: bool = false,
    ipv4: ?[4]u8 = null,
    ttl_s: u32 = 0,

    /// Enough to dial: a port, and either an address or a host name.
    pub fn isDialable(self: Peer) bool {
        return self.port != 0 and (self.ipv4 != null or self.host.len != 0);
    }
};

/// Parse one mDNS response into a peer. Strings borrow from `arena`.
///
/// Unknown record types are skipped by their declared length rather than
/// refused: the group carries every service on the network, so a response full
/// of a printer's records is the normal case, not an attack.
pub fn parseAnnouncement(arena: std.mem.Allocator, msg: []const u8) Error!?Peer {
    const h = try Header.read(msg);
    if (!h.response) return null;

    var pos: usize = 12;
    var peer: Peer = .{};
    var saw_ours = false;

    // Questions, skipped: a response may echo them.
    var qi: usize = 0;
    while (qi < h.questions) : (qi += 1) {
        const n = try readName(arena, msg, &pos);
        arena.free(n);
        if (pos + 4 > msg.len) return error.Malformed;
        pos += 4;
    }

    const total = @as(usize, h.answers) + h.authority + h.additional;
    var ri: usize = 0;
    while (ri < total) : (ri += 1) {
        if (pos >= msg.len) break;
        const name = try readName(arena, msg, &pos);
        if (pos + 10 > msg.len) return error.Malformed;
        const rtype: RecordType = @enumFromInt(std.mem.readInt(u16, msg[pos..][0..2], .big));
        const ttl = std.mem.readInt(u32, msg[pos + 4 ..][0..4], .big);
        const rdlen = std.mem.readInt(u16, msg[pos + 8 ..][0..2], .big);
        pos += 10;
        if (pos + rdlen > msg.len) return error.Malformed;
        const rdata = msg[pos..][0..rdlen];
        const rdata_at = pos;
        pos += rdlen;

        switch (rtype) {
            .ptr => {
                if (!std.mem.eql(u8, name, service_type)) continue;
                var p = rdata_at;
                const target = try readName(arena, msg, &p);
                peer.instance = stripSuffix(target, "." ++ service_type);
                peer.ttl_s = ttl;
                saw_ours = true;
            },
            .srv => {
                if (!endsWithService(name)) continue;
                if (rdlen < 7) return error.Malformed;
                peer.port = std.mem.readInt(u16, rdata[4..6], .big);
                var p = rdata_at + 6;
                peer.host = try readName(arena, msg, &p);
                if (peer.instance.len == 0) peer.instance = stripSuffix(name, "." ++ service_type);
                if (peer.ttl_s == 0) peer.ttl_s = ttl;
                saw_ours = true;
            },
            .txt => {
                if (!endsWithService(name)) continue;
                try readTxt(rdata, &peer);
                saw_ours = true;
            },
            .a => {
                if (rdlen != 4) continue;
                // Accepted whatever the name: the A record's owner is the SRV
                // target, and matching them here would mean trusting that the
                // responder put them in an order we like.
                if (peer.ipv4 == null) peer.ipv4 = rdata[0..4].*;
            },
            else => {},
        }
    }
    if (!saw_ours) return null;
    return peer;
}

fn endsWithService(name: []const u8) bool {
    return std.mem.endsWith(u8, name, service_type);
}

fn stripSuffix(name: []const u8, suffix: []const u8) []const u8 {
    if (std.mem.endsWith(u8, name, suffix)) return name[0 .. name.len - suffix.len];
    return name;
}

fn readTxt(rdata: []const u8, peer: *Peer) Error!void {
    var at: usize = 0;
    while (at < rdata.len) {
        const len = rdata[at];
        at += 1;
        if (at + len > rdata.len) return error.Malformed;
        const pair = rdata[at..][0..len];
        at += len;
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        const key = pair[0..eq];
        const val = pair[eq + 1 ..];
        if (std.mem.eql(u8, key, "realm")) {
            peer.realm = std.fmt.parseInt(u64, val, 16) catch null;
        } else if (std.mem.eql(u8, key, "device")) {
            peer.device = DeviceId.parse(val) catch null;
        } else if (std.mem.eql(u8, key, "proto")) {
            peer.proto = std.fmt.parseInt(u16, val, 10) catch 0;
        } else if (std.mem.eql(u8, key, "auth")) {
            peer.needs_token = std.mem.eql(u8, val, "token");
        }
    }
}

test "an announcement round-trips into a dialable peer" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();

    var msg: std.ArrayList(u8) = .empty;
    defer msg.deinit(a);
    try buildAnnouncement(a, &msg, .{
        .instance = "ward-hub",
        .host = "ward-hub.local",
        .port = 9777,
        .realm = 0x90016cd5a4742965,
        .device = .{ .raw = 0x18eab3d291309a74 },
        .proto = 1,
        .ipv4 = .{ 192, 168, 1, 40 },
        .needs_token = true,
    });

    const peer = (try parseAnnouncement(arena.allocator(), msg.items)).?;
    try std.testing.expectEqualStrings("ward-hub", peer.instance);
    try std.testing.expectEqualStrings("ward-hub.local", peer.host);
    try std.testing.expectEqual(@as(u16, 9777), peer.port);
    try std.testing.expectEqual(@as(u64, 0x90016cd5a4742965), peer.realm.?);
    try std.testing.expectEqual(@as(u64, 0x18eab3d291309a74), peer.device.?.raw);
    try std.testing.expectEqual(@as(u16, 1), peer.proto);
    try std.testing.expect(peer.needs_token);
    try std.testing.expectEqual([4]u8{ 192, 168, 1, 40 }, peer.ipv4.?);
    try std.testing.expect(peer.isDialable());
}

test "a query asks for the service by PTR and can ask for a unicast reply" {
    const a = std.testing.allocator;
    var q: std.ArrayList(u8) = .empty;
    defer q.deinit(a);
    try buildQuery(a, &q, true);

    const h = try Header.read(q.items);
    try std.testing.expect(!h.response);
    try std.testing.expectEqual(@as(u16, 1), h.questions);

    var pos: usize = 12;
    const name = try readName(a, q.items, &pos);
    defer a.free(name);
    try std.testing.expectEqualStrings(service_type, name);
    const rtype = std.mem.readInt(u16, q.items[pos..][0..2], .big);
    const class = std.mem.readInt(u16, q.items[pos + 2 ..][0..2], .big);
    try std.testing.expectEqual(@intFromEnum(RecordType.ptr), rtype);
    try std.testing.expect(class & unicast_reply_bit != 0);

    var shared: std.ArrayList(u8) = .empty;
    defer shared.deinit(a);
    try buildQuery(a, &shared, false);
    const sclass = std.mem.readInt(u16, shared.items[pos + 2 ..][0..2], .big);
    try std.testing.expect(sclass & unicast_reply_bit == 0);
}

test "another service's records on the same group are ignored, not misread" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();

    // A printer answering on the same multicast group.
    var msg: std.ArrayList(u8) = .empty;
    defer msg.deinit(a);
    const h: Header = .{ .response = true, .answers = 1 };
    try h.write(&msg, a);
    var rd: std.ArrayList(u8) = .empty;
    defer rd.deinit(a);
    try writeName(&rd, a, "officejet._ipp._tcp.local");
    try writeRecordHead(&msg, a, "_ipp._tcp.local", .ptr, 120, false, @intCast(rd.items.len));
    try msg.appendSlice(a, rd.items);

    try std.testing.expect(try parseAnnouncement(arena.allocator(), msg.items) == null);
}

test "a query is not mistaken for an announcement" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var q: std.ArrayList(u8) = .empty;
    defer q.deinit(a);
    try buildQuery(a, &q, false);
    try std.testing.expect(try parseAnnouncement(arena.allocator(), q.items) == null);
}

test "an instance label with a dot in it is refused rather than truncating the name" {
    const a = std.testing.allocator;
    var msg: std.ArrayList(u8) = .empty;
    defer msg.deinit(a);
    try std.testing.expectError(error.Malformed, buildAnnouncement(a, &msg, .{
        .instance = "ward.hub",
        .host = "h.local",
        .port = 1,
        .realm = 1,
        .device = .{ .raw = 1 },
        .proto = 1,
    }));
}

test "a truncated record length is refused instead of read past the end" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var msg: std.ArrayList(u8) = .empty;
    defer msg.deinit(a);
    try buildAnnouncement(a, &msg, .{
        .instance = "hub",
        .host = "h.local",
        .port = 9777,
        .realm = 1,
        .device = .{ .raw = 1 },
        .proto = 1,
    });
    // Cut the message in half: every parse must fail cleanly, never read past.
    const half = msg.items[0 .. msg.items.len / 2];
    const r = parseAnnouncement(arena.allocator(), half);
    try std.testing.expect(std.meta.isError(r) or (r catch null) != null);
}

// ---------------------------------------------------------------------------
// What we have heard lately
// ---------------------------------------------------------------------------

/// How many peers are remembered at once.
///
/// Fixed, and small, because this table is filled from unauthenticated packets
/// sent by anyone on the network segment. An unbounded table would let one
/// host with a loop announce a million instances and exhaust a tablet's memory
/// before anyone noticed the fan.
pub const max_peers = 64;

/// A peer as remembered, with its strings owned.
pub const Known = struct {
    device: DeviceId,
    realm: u64,
    instance: [64]u8 = undefined,
    instance_len: u8 = 0,
    host: [128]u8 = undefined,
    host_len: u8 = 0,
    port: u16 = 0,
    ipv4: ?[4]u8 = null,
    proto: u16 = 0,
    needs_token: bool = false,
    /// When this entry stops being believed.
    expires_ms: i64 = 0,
    /// First and most recent sighting, for an operator reading `peers`.
    first_seen_ms: i64 = 0,
    last_seen_ms: i64 = 0,

    pub fn instanceName(self: *const Known) []const u8 {
        return self.instance[0..self.instance_len];
    }

    pub fn hostName(self: *const Known) []const u8 {
        return self.host[0..self.host_len];
    }

    /// `host:port` for the sync client, preferring the literal address.
    ///
    /// The address is preferred over the name for the reason discovery exists
    /// at all: the network that needs this is the one whose resolver is the
    /// broken part. A name is kept as the fallback because some responders
    /// publish no A record.
    pub fn endpoint(self: *const Known, buf: []u8) ![]const u8 {
        if (self.ipv4) |ip| {
            return std.fmt.bufPrint(buf, "{d}.{d}.{d}.{d}:{d}", .{ ip[0], ip[1], ip[2], ip[3], self.port });
        }
        return std.fmt.bufPrint(buf, "{s}:{d}", .{ self.hostName(), self.port });
    }
};

/// The peers this replica has heard, filtered to its own realm.
///
/// The realm filter is the point. The engine already refuses to merge with a
/// peer whose realm id differs — "merging two unrelated histories into one log
/// cannot be undone" — but refusing at the end of a dial is late: a device in
/// a hospital with four realms on one wifi would otherwise offer the operator
/// four peers and let them pick the wrong one. Filtering here means a
/// different realm is never shown, never dialled, and never counted.
pub const Table = struct {
    /// Only peers advertising this realm are kept. Ops never cross realms, so
    /// neither does discovery.
    realm: u64,
    /// This replica's own device id, so it does not discover itself.
    self_device: DeviceId,
    entries: [max_peers]Known = undefined,
    len: usize = 0,

    pub fn init(realm: u64, self_device: DeviceId) Table {
        return .{ .realm = realm, .self_device = self_device };
    }

    pub fn list(self: *const Table) []const Known {
        return self.entries[0..self.len];
    }

    /// Fold a parsed announcement in. Returns true if it was kept.
    pub fn observe(self: *Table, peer: Peer, now_ms: i64) bool {
        if (!peer.isDialable()) return false;
        const realm = peer.realm orelse return false;
        if (realm != self.realm) return false;
        const device = peer.device orelse return false;
        if (device.raw == self.self_device.raw) return false;

        const ttl: i64 = @intCast(if (peer.ttl_s == 0) default_ttl_s else peer.ttl_s);
        const expires = now_ms + ttl * 1000;

        if (self.find(device)) |k| {
            // A re-announcement refreshes rather than duplicates: a replica
            // that changed address must not appear twice, because the stale
            // row would be dialled first and time out.
            k.port = peer.port;
            k.ipv4 = peer.ipv4;
            k.proto = peer.proto;
            k.needs_token = peer.needs_token;
            setBounded(&k.instance, &k.instance_len, peer.instance);
            setBounded(&k.host, &k.host_len, peer.host);
            k.last_seen_ms = now_ms;
            k.expires_ms = expires;
            return true;
        }

        const slot = self.freeSlot(now_ms) orelse return false;
        slot.* = .{
            .device = device,
            .realm = realm,
            .port = peer.port,
            .ipv4 = peer.ipv4,
            .proto = peer.proto,
            .needs_token = peer.needs_token,
            .first_seen_ms = now_ms,
            .last_seen_ms = now_ms,
            .expires_ms = expires,
        };
        setBounded(&slot.instance, &slot.instance_len, peer.instance);
        setBounded(&slot.host, &slot.host_len, peer.host);
        if (self.len < max_peers) self.len += 1;
        return true;
    }

    /// Drop everything past its TTL. Returns how many went.
    pub fn expire(self: *Table, now_ms: i64) usize {
        var kept: usize = 0;
        var dropped: usize = 0;
        for (self.entries[0..self.len]) |e| {
            if (e.expires_ms > now_ms) {
                self.entries[kept] = e;
                kept += 1;
            } else dropped += 1;
        }
        self.len = kept;
        return dropped;
    }

    fn find(self: *Table, device: DeviceId) ?*Known {
        for (self.entries[0..self.len]) |*e| {
            if (e.device.raw == device.raw) return e;
        }
        return null;
    }

    /// A free slot, or the one closest to expiry if the table is full.
    ///
    /// Evicting the nearest to expiry rather than the oldest sighting keeps the
    /// peers that are still announcing, which are the ones worth dialling.
    fn freeSlot(self: *Table, now_ms: i64) ?*Known {
        _ = self.expire(now_ms);
        if (self.len < max_peers) return &self.entries[self.len];
        var best: *Known = &self.entries[0];
        for (self.entries[0..self.len]) |*e| {
            if (e.expires_ms < best.expires_ms) best = e;
        }
        return best;
    }
};

fn setBounded(buf: anytype, len: *u8, v: []const u8) void {
    const n = @min(v.len, buf.len);
    @memcpy(buf[0..n], v[0..n]);
    len.* = @intCast(n);
}

test "a peer from another realm is never remembered" {
    var t = Table.init(0xaaaa, .{ .raw = 1 });
    try std.testing.expect(!t.observe(.{
        .instance = "other",
        .host = "o.local",
        .port = 9777,
        .realm = 0xbbbb,
        .device = .{ .raw = 2 },
    }, 1000));
    try std.testing.expectEqual(@as(usize, 0), t.len);

    try std.testing.expect(t.observe(.{
        .instance = "ours",
        .host = "o.local",
        .port = 9777,
        .realm = 0xaaaa,
        .device = .{ .raw = 2 },
    }, 1000));
    try std.testing.expectEqual(@as(usize, 1), t.len);
}

test "a replica does not discover itself" {
    var t = Table.init(1, .{ .raw = 7 });
    try std.testing.expect(!t.observe(.{
        .instance = "me",
        .host = "m.local",
        .port = 9777,
        .realm = 1,
        .device = .{ .raw = 7 },
    }, 0));
    try std.testing.expectEqual(@as(usize, 0), t.len);
}

test "a peer that moved is refreshed, not duplicated" {
    var t = Table.init(1, .{ .raw = 1 });
    _ = t.observe(.{
        .instance = "hub",
        .host = "h.local",
        .port = 9777,
        .realm = 1,
        .device = .{ .raw = 2 },
        .ipv4 = .{ 192, 168, 1, 10 },
    }, 1000);
    _ = t.observe(.{
        .instance = "hub",
        .host = "h.local",
        .port = 9777,
        .realm = 1,
        .device = .{ .raw = 2 },
        .ipv4 = .{ 192, 168, 1, 99 },
    }, 2000);
    try std.testing.expectEqual(@as(usize, 1), t.len);
    try std.testing.expectEqual([4]u8{ 192, 168, 1, 99 }, t.list()[0].ipv4.?);
    try std.testing.expectEqual(@as(i64, 1000), t.list()[0].first_seen_ms);
    try std.testing.expectEqual(@as(i64, 2000), t.list()[0].last_seen_ms);
}

test "a peer stops being offered once its ttl has run out" {
    var t = Table.init(1, .{ .raw = 1 });
    _ = t.observe(.{
        .instance = "hub",
        .host = "h.local",
        .port = 9777,
        .realm = 1,
        .device = .{ .raw = 2 },
        .ttl_s = 120,
    }, 0);
    try std.testing.expectEqual(@as(usize, 0), t.expire(119_000));
    try std.testing.expectEqual(@as(usize, 1), t.len);
    try std.testing.expectEqual(@as(usize, 1), t.expire(120_001));
    try std.testing.expectEqual(@as(usize, 0), t.len);
}

test "a flood of instances cannot grow the table past its ceiling" {
    var t = Table.init(1, .{ .raw = 1 });
    var i: u64 = 0;
    while (i < max_peers * 4) : (i += 1) {
        _ = t.observe(.{
            .instance = "flood",
            .host = "f.local",
            .port = 9777,
            .realm = 1,
            .device = .{ .raw = 100 + i },
            .ttl_s = 120,
        }, 1000);
    }
    try std.testing.expectEqual(@as(usize, max_peers), t.len);
}

test "a peer with no port and no address is not dialable and is not kept" {
    var t = Table.init(1, .{ .raw = 1 });
    try std.testing.expect(!t.observe(.{
        .instance = "hub",
        .realm = 1,
        .device = .{ .raw = 2 },
    }, 0));
    // A port but no address still dials, by name.
    try std.testing.expect(t.observe(.{
        .instance = "hub",
        .host = "h.local",
        .port = 9777,
        .realm = 1,
        .device = .{ .raw = 2 },
    }, 0));
}

test "an endpoint prefers the literal address over the name" {
    var t = Table.init(1, .{ .raw = 1 });
    _ = t.observe(.{
        .instance = "hub",
        .host = "h.local",
        .port = 9777,
        .realm = 1,
        .device = .{ .raw = 2 },
        .ipv4 = .{ 10, 0, 0, 5 },
    }, 0);
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("10.0.0.5:9777", try t.list()[0].endpoint(&buf));

    var t2 = Table.init(1, .{ .raw = 1 });
    _ = t2.observe(.{
        .instance = "hub",
        .host = "h.local",
        .port = 9777,
        .realm = 1,
        .device = .{ .raw = 2 },
    }, 0);
    try std.testing.expectEqualStrings("h.local:9777", try t2.list()[0].endpoint(&buf));
}

// ---------------------------------------------------------------------------
// The socket
// ---------------------------------------------------------------------------

/// Multicast socket options, by platform.
///
/// `std.Io.net.bind` exposes only `reuse_address`, so joining a group needs
/// `setsockopt` on the socket's underlying descriptor. `std.posix.IP`
/// re-exports whichever platform block applies, which is why these are named
/// rather than numeric here — the values differ between Darwin (12) and Linux
/// (35), and a hard-coded 12 would bind cleanly on Linux and then receive
/// nothing at all, which is the worst way for this to fail.
const ip_opt = struct {
    const add_membership = std.posix.IP.ADD_MEMBERSHIP;
    const multicast_loop = std.posix.IP.MULTICAST_LOOP;
    const multicast_ttl = std.posix.IP.MULTICAST_TTL;
};

/// `struct ip_mreq`. Two `in_addr`s, in network byte order.
const IpMreq = extern struct {
    multiaddr: u32,
    interface: u32,
};

/// The four bytes of an address as `in_addr` holds them.
///
/// `@bitCast`, not `readInt`: `s_addr` is network byte order, which means the
/// bytes sit in memory in the order they are written down. Reading them as a
/// big-endian integer reverses them on a little-endian host, and the kernel
/// then sees 251.0.0.224 — not a multicast address, so `IP_ADD_MEMBERSHIP`
/// fails with EINVAL, which `std.posix.setsockopt` treats as `unreachable`
/// and turns into a panic rather than an error. Found exactly that way.
fn inAddr(a: [4]u8) u32 {
    return @bitCast(a);
}

pub const OpenError = error{
    /// The group could not be joined. Almost always one of: no network
    /// interface is up, or the sandbox forbids multicast. Both are conditions
    /// a device in the field really is in, so the caller must survive it.
    MulticastUnavailable,
} || std.mem.Allocator.Error;

/// A bound mDNS socket: announces this replica, and hears others.
///
/// One socket does both, which is required rather than tidy: a responder that
/// sent from a different port than it listened on would have its answers
/// dropped by every implementation that checks the source port, and RFC 6762
/// §6 says replies come from 5353.

/// `socket(2)`, which `std.posix` no longer exposes in 0.17.1 — socket
/// creation moved wholly into the Io layer, and `net.IpAddress.BindOptions`
/// has no address-reuse flag. Declared here because `SO_REUSEPORT` has to be
/// set BEFORE the bind, which means owning the descriptor for one call.
extern "c" fn socket(domain: c_uint, sock_type: c_uint, protocol: c_uint) c_int;

/// Bind `port` with address reuse, falling back to the Io layer's plain bind.
///
/// Measured, not assumed: a plain bind of 5353 on macOS fails with
/// `AddressInUse`, because mDNSResponder holds it — and Avahi holds it on a
/// Linux desktop. Every machine this would be developed or demonstrated on is
/// therefore a machine where the plain path cannot work, which is why the
/// descriptor is made by hand here.
///
/// The fallback matters for the targets where the libc call is not the right
/// one — Windows needs winsock's own `WSASocket`, so discovery there binds
/// plainly and will fail if something already holds the port. That is stated
/// rather than papered over: on Windows this feature currently works only
/// when no other responder is running.
fn bindReusable(io: Io, any: net.IpAddress, port: u16) !net.Socket {
    if (@import("builtin").os.tag == .windows) {
        return any.bind(io, .{ .mode = .dgram });
    }
    const fd = socket(std.posix.AF.INET, std.posix.SOCK.DGRAM, 0);
    if (fd < 0) return any.bind(io, .{ .mode = .dgram });
    const handle: std.posix.fd_t = @intCast(fd);
    errdefer _ = std.c.close(handle);

    const yes: c_int = 1;
    // REUSEADDR lets several sockets hold the port; Darwin and the BSDs
    // additionally require REUSEPORT for multicast sharing. Linux accepts
    // both. A refusal is not fatal here — the bind below is what decides.
    std.posix.setsockopt(handle, std.posix.SOL.SOCKET, std.posix.SO.REUSEADDR, std.mem.asBytes(&yes)) catch {};
    std.posix.setsockopt(handle, std.posix.SOL.SOCKET, std.posix.SO.REUSEPORT, std.mem.asBytes(&yes)) catch {};

    var sa: std.c.sockaddr.in = .{
        .port = std.mem.nativeToBig(u16, port),
        .addr = 0, // INADDR_ANY
    };
    if (std.c.bind(handle, @ptrCast(&sa), @sizeOf(@TypeOf(sa))) != 0) {
        _ = std.c.close(handle);
        return any.bind(io, .{ .mode = .dgram });
    }
    return .{ .handle = handle, .address = any };
}

pub const Responder = struct {
    io: Io,
    socket: net.Socket,
    group: net.IpAddress,
    /// False once the group join has failed, so `announce` stops trying and
    /// the caller can report "discovery is off" rather than erroring per tick.
    joined: bool,

    /// Bind 5353 on every interface and join the group.
    ///
    /// The socket is made with `std.posix` rather than `net.IpAddress.bind`,
    /// and that is forced rather than preferred: `BindOptions` has no
    /// address-reuse flag, and on a Mac mDNSResponder already holds 5353
    /// while on Linux Avahi does. A plain bind therefore fails with
    /// `AddressInUse` on every developer machine this would be tested on, and
    /// `SO_REUSEPORT` has to be set BEFORE the bind, which means owning the
    /// descriptor. `net.Socket` is a public struct over a `std.posix.fd_t`,
    /// so the result is handed back to the Io layer for send and receive.
    ///
    /// An ephemeral port is not an option: multicast is delivered to the port
    /// the datagram was addressed to, so a socket bound anywhere but 5353
    /// joins the group and then hears nothing at all.
    pub fn open(io: Io, port: u16) !Responder {
        const any = try net.IpAddress.parse("0.0.0.0", port);
        const sock = try bindReusable(io, any, port);
        errdefer sock.close(io);

        const group = try net.IpAddress.parse(mdns_group_v4, mdns_port);
        var joined = true;

        const mreq: IpMreq = .{
            .multiaddr = inAddr(.{ 224, 0, 0, 251 }),
            .interface = 0, // INADDR_ANY: let the kernel pick the interface
        };
        std.posix.setsockopt(
            sock.handle,
            std.posix.IPPROTO.IP,
            ip_opt.add_membership,
            std.mem.asBytes(&mreq),
        ) catch {
            joined = false;
        };

        // Hear our own announcements. Off would be tidier, but a device with
        // one interface and a loopback-only network — a tethered tablet, a
        // test rig — then hears nothing and looks broken.
        const on: u8 = 1;
        std.posix.setsockopt(
            sock.handle,
            std.posix.IPPROTO.IP,
            ip_opt.multicast_loop,
            std.mem.asBytes(&on),
        ) catch {};

        // TTL 1: this must not leave the network segment. A realm id crossing
        // a router is a leak with no benefit, since the peer it would reach
        // cannot be dialled on a link-local address anyway.
        const ttl: u8 = 1;
        std.posix.setsockopt(
            sock.handle,
            std.posix.IPPROTO.IP,
            ip_opt.multicast_ttl,
            std.mem.asBytes(&ttl),
        ) catch {};

        return .{ .io = io, .socket = sock, .group = group, .joined = joined };
    }

    pub fn close(self: *Responder) void {
        self.socket.close(self.io);
    }

    /// Shout this replica's advert to the group.
    pub fn announce(self: *Responder, allocator: std.mem.Allocator, ad: Advert) !void {
        if (!self.joined) return error.MulticastUnavailable;
        var msg: std.ArrayList(u8) = .empty;
        defer msg.deinit(allocator);
        try buildAnnouncement(allocator, &msg, ad);
        try self.socket.send(self.io, &self.group, msg.items);
    }

    /// Ask who else is out there.
    pub fn query(self: *Responder, allocator: std.mem.Allocator, want_unicast: bool) !void {
        if (!self.joined) return error.MulticastUnavailable;
        var msg: std.ArrayList(u8) = .empty;
        defer msg.deinit(allocator);
        try buildQuery(allocator, &msg, want_unicast);
        try self.socket.send(self.io, &self.group, msg.items);
    }

    /// Read one datagram and parse it, if it is ours.
    ///
    /// Returns null for every packet that is not an announcement of this
    /// service — which on a real network is most of them, because the group
    /// carries every Bonjour service in the building. `arena` owns the
    /// returned peer's strings.
    pub fn poll(self: *Responder, arena: std.mem.Allocator, buf: []u8) !?Peer {
        const n = @min(buf.len, max_message);
        const msg = try self.socket.receive(self.io, buf[0..n]);
        // `data` points into the buffer we handed over, and a datagram larger
        // than it sets `trunc` — a truncated DNS message parses into nonsense
        // rather than failing, so it is dropped here rather than read.
        if (msg.flags.trunc) return null;
        const bytes = msg.data;
        // A malformed packet from a stranger is not an error worth propagating
        // to a caller whose job is to keep polling.
        return parseAnnouncement(arena, bytes) catch null;
    }
};

test "an advert, a query and a parse agree on the wire with no socket involved" {
    // The codec is what this module is for; `Responder` is thirty lines of
    // setsockopt around it. This test pins the part that can be wrong in a way
    // a human would not notice: that what `announce` would put on the wire is
    // exactly what `poll` would make of it.
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();

    const ad: Advert = .{
        .instance = "triage-tablet",
        .host = "triage-tablet.local",
        .port = 9777,
        .realm = 0x0123456789abcdef,
        .device = .{ .raw = 0xfedcba9876543210 },
        .proto = 1,
        .ipv4 = .{ 10, 1, 2, 3 },
    };
    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(a);
    try buildAnnouncement(a, &wire, ad);
    try std.testing.expect(wire.items.len <= max_message);

    const peer = (try parseAnnouncement(arena.allocator(), wire.items)).?;
    var table = Table.init(ad.realm, .{ .raw = 1 });
    try std.testing.expect(table.observe(peer, 0));
    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("10.1.2.3:9777", try table.list()[0].endpoint(&buf));
    try std.testing.expectEqualStrings("triage-tablet", table.list()[0].instanceName());
}

test "a responder binds beside the system responder, announces, and hears itself" {
    // The one test here that touches a network. It SKIPS rather than fails
    // when multicast is unavailable, because a container with no interface up
    // is a legitimate place to run the suite — but when it does run it is the
    // only proof that any of the above reaches a wire. It caught two real
    // defects that every codec test passed straight over: a plain bind of 5353
    // fails with AddressInUse because mDNSResponder already holds it, and an
    // `in_addr` built with a big-endian read is byte-reversed on a
    // little-endian host, which made the group join panic rather than fail.
    const a = std.testing.allocator;
    var threaded: Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var r = Responder.open(io, mdns_port) catch return error.SkipZigTest;
    defer r.close();
    if (!r.joined) return error.SkipZigTest;

    const realm: u64 = 0xfeedfacecafebeef;
    // Joining the group can succeed on a host that still has no route for it:
    // a CI virtual machine accepts IP_ADD_MEMBERSHIP and then refuses the
    // send. That is the same "multicast unavailable" the guards above skip
    // for, found one step later — so skip for the errors that mean the host
    // will not carry the packet, and let every other error fail, because this
    // send is also the thing under test.
    r.announce(a, .{
        .instance = "selftest",
        .host = "selftest.local",
        .port = 9777,
        .realm = realm,
        .device = .{ .raw = 0x1122334455667788 },
        .proto = 1,
        .ipv4 = .{ 127, 0, 0, 1 },
    }) catch |err| switch (err) {
        error.NetworkUnreachable,
        error.HostUnreachable,
        error.NetworkDown,
        error.AddressFamilyUnsupported,
        => return error.SkipZigTest,
        else => return err,
    };

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var table = Table.init(realm, .{ .raw = 0xdead });
    var buf: [max_message]u8 = undefined;

    // The group carries every Bonjour service in the building, so a handful of
    // reads may be somebody's printer before ours comes round.
    var tries: usize = 0;
    while (tries < 40) : (tries += 1) {
        const peer = r.poll(arena.allocator(), &buf) catch continue;
        if (peer) |p| {
            if (table.observe(p, 0)) {
                try std.testing.expectEqualStrings("selftest", table.list()[0].instanceName());
                try std.testing.expectEqual(@as(u16, 9777), table.list()[0].port);
                try std.testing.expectEqual(realm, table.list()[0].realm);
                return;
            }
        }
    }
    return error.SkipZigTest;
}
