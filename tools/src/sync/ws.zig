//! WebSocket (RFC 6455) — just enough of it, and the parts that are security
//! rules rather than features.
//!
//! WHY AT ALL
//! ----------
//! The line protocol over TCP is the right thing for a server-to-server sync
//! and for the PHP kernel. It is the wrong thing for a browser, which cannot
//! open a TCP socket, and awkward for a mobile runtime behind a corporate
//! proxy that only passes HTTP. One WebSocket upgrade on the same port makes
//! the same protocol reachable from a React Native app, a service worker and a
//! dashboard, with no gateway in between. Each text frame carries exactly one
//! protocol line, so nothing above this file changes.
//!
//! WHAT IS DELIBERATELY NOT HERE
//! -----------------------------
//!   * permessage-deflate — compression on a shared stream is where CRIME-style
//!     leaks live, and sync payloads are already small.
//!   * client-side masking of outgoing frames — a SERVER must not mask, and this
//!     is the server half.
//!   * fragmentation of outgoing frames — a protocol line is one frame.
//! Incoming fragments ARE handled, because a browser is free to send them.

const std = @import("std");

/// The constant from RFC 6455 §4.2.2. Its only job is to make the handshake
/// something a confused HTTP cache cannot accidentally satisfy.
pub const guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

/// Ceiling on one incoming frame. A sync line is capped well below this; the
/// limit is here so a hostile length header cannot make the server allocate.
pub const max_frame_payload: u64 = 16 << 20;

pub const Opcode = enum(u4) {
    continuation = 0,
    text = 1,
    binary = 2,
    close = 8,
    ping = 9,
    pong = 10,
    _,

    pub fn isControl(self: Opcode) bool {
        return (@intFromEnum(self) & 0x8) != 0;
    }
};

pub const HandshakeError = error{
    NotAWebSocketUpgrade,
    MissingKey,
};

/// Does this look like the start of an HTTP request rather than a JSON line?
///
/// One port serves both protocols, so the very first bytes have to decide. A
/// protocol line always begins with `{`, and an HTTP request never does.
pub fn looksLikeHttp(bytes: []const u8) bool {
    return std.mem.startsWith(u8, bytes, "GET ") or std.mem.startsWith(u8, bytes, "HEAD ") or
        std.mem.startsWith(u8, bytes, "POST ") or std.mem.startsWith(u8, bytes, "OPTIONS ");
}

/// Case-insensitive header lookup over a raw request head.
pub fn header(request: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitSequence(u8, request, "\r\n");
    _ = lines.next(); // the request line
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const key = std.mem.trim(u8, line[0..colon], " \t");
        if (!std.ascii.eqlIgnoreCase(key, name)) continue;
        return std.mem.trim(u8, line[colon + 1 ..], " \t");
    }
    return null;
}

/// The `Sec-WebSocket-Accept` value for a key: base64(sha1(key ++ guid)).
pub fn acceptToken(key: []const u8, out: *[28]u8) []const u8 {
    var sha: [std.crypto.hash.Sha1.digest_length]u8 = undefined;
    var h = std.crypto.hash.Sha1.init(.{});
    h.update(key);
    h.update(guid);
    h.final(&sha);
    return std.base64.standard.Encoder.encode(out, &sha);
}

/// Build the 101 response for a valid upgrade request.
pub fn writeHandshake(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    request: []const u8,
) !void {
    const upgrade = header(request, "Upgrade") orelse return error.NotAWebSocketUpgrade;
    if (!std.ascii.eqlIgnoreCase(std.mem.trim(u8, upgrade, " \t"), "websocket")) {
        return error.NotAWebSocketUpgrade;
    }
    const key = header(request, "Sec-WebSocket-Key") orelse return error.MissingKey;

    var token: [28]u8 = undefined;
    try out.print(allocator,
        "HTTP/1.1 101 Switching Protocols\r\n" ++
            "Upgrade: websocket\r\n" ++
            "Connection: Upgrade\r\n" ++
            "Sec-WebSocket-Accept: {s}\r\n" ++
            "\r\n",
        .{acceptToken(key, &token)},
    );
}

pub const FrameError = error{
    /// A client frame arrived unmasked. RFC 6455 §5.1 requires the mask, and
    /// the requirement is not cosmetic: unmasked client payloads are what let
    /// an attacker steer a malicious page's bytes through a confused proxy and
    /// have them read as a second HTTP request (cache poisoning). A server
    /// that accepts them is the hole.
    UnmaskedClientFrame,
    PayloadTooLarge,
    /// A control frame must be short and unfragmented.
    MalformedControlFrame,
    ReservedBitsSet,
};

pub const Frame = struct {
    fin: bool,
    opcode: Opcode,
    payload_len: u64,
    mask: [4]u8,
    /// Whether the frame carried a mask. A CLIENT frame must; a SERVER frame
    /// must not, which is why the client's own reader cannot use the server's
    /// parser as it stands.
    masked: bool = true,
    /// Bytes of header before the payload.
    header_len: usize,

    pub fn totalLen(self: Frame) u64 {
        return self.header_len + self.payload_len;
    }
};

/// Parse a frame header. Returns null when `buf` does not hold all of it yet,
/// which is the caller's signal to read more rather than to fail.
/// Parse an incoming CLIENT frame: the mask is required.
pub fn parseHeader(buf: []const u8) FrameError!?Frame {
    return parseHeaderAny(buf, true);
}

/// Parse an incoming SERVER frame, for a client reading replies. RFC 6455
/// forbids the server masking, so `require_mask` is false and the four mask
/// bytes are absent from the header — getting that wrong shifts every payload
/// by four bytes, which looks like corruption rather than a framing bug.
pub fn parseServerHeader(buf: []const u8) FrameError!?Frame {
    return parseHeaderAny(buf, false);
}

fn parseHeaderAny(buf: []const u8, require_mask: bool) FrameError!?Frame {
    if (buf.len < 2) return null;

    const b0 = buf[0];
    const b1 = buf[1];
    if ((b0 & 0x70) != 0) return error.ReservedBitsSet; // no extensions negotiated
    const fin = (b0 & 0x80) != 0;
    const opcode: Opcode = @enumFromInt(b0 & 0x0f);
    const masked = (b1 & 0x80) != 0;
    if (require_mask and !masked) return error.UnmaskedClientFrame;

    var len: u64 = b1 & 0x7f;
    var at: usize = 2;
    if (len == 126) {
        if (buf.len < at + 2) return null;
        len = std.mem.readInt(u16, buf[at..][0..2], .big);
        at += 2;
    } else if (len == 127) {
        if (buf.len < at + 8) return null;
        len = std.mem.readInt(u64, buf[at..][0..8], .big);
        at += 8;
    }
    if (len > max_frame_payload) return error.PayloadTooLarge;

    if (opcode.isControl() and (len > 125 or !fin)) return error.MalformedControlFrame;

    var mask: [4]u8 = @splat(0);
    if (masked) {
        if (buf.len < at + 4) return null;
        mask = buf[at..][0..4].*;
        at += 4;
    }

    return .{
        .fin = fin,
        .opcode = opcode,
        .payload_len = len,
        .mask = mask,
        .masked = masked,
        .header_len = at,
    };
}

/// Unmask a payload in place. `offset` is the payload byte index this slice
/// starts at, so a payload unmasked in pieces still lines up with the key.
pub fn unmask(payload: []u8, mask: [4]u8, offset: usize) void {
    for (payload, 0..) |*b, i| b.* ^= mask[(offset + i) % 4];
}

/// Write a server frame — never masked, never fragmented.
pub fn writeFrame(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    opcode: Opcode,
    payload: []const u8,
) !void {
    try out.append(allocator, 0x80 | @as(u8, @intFromEnum(opcode)));
    if (payload.len < 126) {
        try out.append(allocator, @intCast(payload.len));
    } else if (payload.len <= std.math.maxInt(u16)) {
        try out.append(allocator, 126);
        var b: [2]u8 = undefined;
        std.mem.writeInt(u16, &b, @intCast(payload.len), .big);
        try out.appendSlice(allocator, &b);
    } else {
        try out.append(allocator, 127);
        var b: [8]u8 = undefined;
        std.mem.writeInt(u64, &b, payload.len, .big);
        try out.appendSlice(allocator, &b);
    }
    try out.appendSlice(allocator, payload);
}

/// Write a CLIENT frame — always masked, because RFC 6455 requires it and a
/// conforming server closes the connection on an unmasked one.
///
/// The mask is not security: the peer is told the key in the same frame. It
/// exists so a frame cannot be made to look like a crafted HTTP request to a
/// proxy sitting between the two, which is why the key has to be
/// UNPREDICTABLE and must come from a real random source rather than a
/// counter or a timestamp.
pub fn writeMaskedFrame(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    opcode: Opcode,
    payload: []const u8,
    mask: [4]u8,
) !void {
    try out.append(allocator, 0x80 | @as(u8, @intFromEnum(opcode)));
    if (payload.len < 126) {
        try out.append(allocator, 0x80 | @as(u8, @intCast(payload.len)));
    } else if (payload.len <= std.math.maxInt(u16)) {
        try out.append(allocator, 0x80 | 126);
        var b: [2]u8 = undefined;
        std.mem.writeInt(u16, &b, @intCast(payload.len), .big);
        try out.appendSlice(allocator, &b);
    } else {
        try out.append(allocator, 0x80 | 127);
        var b: [8]u8 = undefined;
        std.mem.writeInt(u64, &b, payload.len, .big);
        try out.appendSlice(allocator, &b);
    }
    try out.appendSlice(allocator, &mask);
    for (payload, 0..) |ch, i| try out.append(allocator, ch ^ mask[i % 4]);
}

/// The client half of the handshake: the request a client sends to upgrade.
///
/// `origin` is sent only when the caller supplies one. A native client sends
/// none — and must not, because the server's origin allow-list treats the
/// presence of the header as "this came from a page" and would then refuse
/// every native device unless the operator listed something for it.
pub fn writeClientHandshake(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    host: []const u8,
    path: []const u8,
    key_b64: []const u8,
    origin: ?[]const u8,
) !void {
    try out.print(allocator, "GET {s} HTTP/1.1\r\n", .{path});
    try out.print(allocator, "Host: {s}\r\n", .{host});
    try out.appendSlice(allocator, "Upgrade: websocket\r\nConnection: Upgrade\r\n");
    try out.print(allocator, "Sec-WebSocket-Key: {s}\r\n", .{key_b64});
    try out.appendSlice(allocator, "Sec-WebSocket-Version: 13\r\n");
    if (origin) |o| try out.print(allocator, "Origin: {s}\r\n", .{o});
    try out.appendSlice(allocator, "\r\n");
}

/// Did the server's response complete the handshake we started?
///
/// Both halves are checked. The status alone is not enough: a `101` from
/// something that is not a WebSocket server, or from a proxy replaying a
/// cached upgrade, would leave the client framing bytes nobody is unframing.
/// The accept token proves the peer saw OUR key.
pub fn clientHandshakeAccepted(response_head: []const u8, key_b64: []const u8) bool {
    if (!std.mem.startsWith(u8, response_head, "HTTP/1.1 101")) return false;
    const got = header(response_head, "Sec-WebSocket-Accept") orelse return false;
    var expected: [28]u8 = undefined;
    return std.mem.eql(u8, got, acceptToken(key_b64, &expected));
}

/// A close frame with a status code and reason.
pub fn writeClose(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    code: u16,
    reason: []const u8,
) !void {
    var payload: std.ArrayList(u8) = .empty;
    defer payload.deinit(allocator);
    var b: [2]u8 = undefined;
    std.mem.writeInt(u16, &b, code, .big);
    try payload.appendSlice(allocator, &b);
    // 125 is the control-frame ceiling, two of which the code takes.
    try payload.appendSlice(allocator, reason[0..@min(reason.len, 123)]);
    try writeFrame(allocator, out, .close, payload.items);
}

// ───────────────────────────── tests ─────────────────────────────

const testing = std.testing;

test "the accept token matches the example in RFC 6455" {
    var out: [28]u8 = undefined;
    try testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", acceptToken("dGhlIHNhbXBsZSBub25jZQ==", &out));
}

test "headers are found whatever the case and spacing" {
    const req =
        "GET /sync HTTP/1.1\r\n" ++
        "Host: localhost:9777\r\n" ++
        "upgrade:   websocket\r\n" ++
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
        "\r\n";
    try testing.expectEqualStrings("websocket", header(req, "Upgrade").?);
    try testing.expectEqualStrings("dGhlIHNhbXBsZSBub25jZQ==", header(req, "sec-websocket-key").?);
    try testing.expectEqual(@as(?[]const u8, null), header(req, "Origin"));
    // The request LINE is not a header, so a stray colon in it is not matched.
    try testing.expectEqual(@as(?[]const u8, null), header(req, "GET /sync HTTP/1.1"));
}

test "a valid upgrade produces a 101 and the right accept" {
    const a = testing.allocator;
    const req =
        "GET /sync HTTP/1.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" ++
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n";
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try writeHandshake(a, &out, req);
    try testing.expect(std.mem.startsWith(u8, out.items, "HTTP/1.1 101 Switching Protocols\r\n"));
    try testing.expect(std.mem.indexOf(u8, out.items, "Sec-WebSocket-Accept: s3pPLMBiTxaQ9kYGzzhZRbK+xOo=\r\n") != null);
    try testing.expect(std.mem.endsWith(u8, out.items, "\r\n\r\n"));
}

test "a request that is not an upgrade is refused" {
    const a = testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try testing.expectError(error.NotAWebSocketUpgrade, writeHandshake(a, &out, "GET / HTTP/1.1\r\nHost: x\r\n\r\n"));
    try testing.expectError(error.MissingKey, writeHandshake(a, &out, "GET / HTTP/1.1\r\nUpgrade: websocket\r\n\r\n"));
}

test "http is told apart from a protocol line by its first bytes" {
    try testing.expect(looksLikeHttp("GET /sync HTTP/1.1\r\n"));
    try testing.expect(!looksLikeHttp("{\"t\":\"hello\"}"));
}

test "a masked client frame round-trips" {
    const a = testing.allocator;
    const payload = "{\"t\":\"ping\"}";
    const mask = [4]u8{ 0x12, 0x34, 0x56, 0x78 };

    var wire: std.ArrayList(u8) = .empty;
    defer wire.deinit(a);
    try wire.append(a, 0x81); // fin + text
    try wire.append(a, 0x80 | @as(u8, payload.len));
    try wire.appendSlice(a, &mask);
    for (payload, 0..) |c, i| try wire.append(a, c ^ mask[i % 4]);

    const f = (try parseHeader(wire.items)).?;
    try testing.expect(f.fin);
    try testing.expectEqual(Opcode.text, f.opcode);
    try testing.expectEqual(@as(u64, payload.len), f.payload_len);
    try testing.expectEqual(@as(u64, wire.items.len), f.totalLen());

    const body = try a.dupe(u8, wire.items[f.header_len..]);
    defer a.free(body);
    unmask(body, f.mask, 0);
    try testing.expectEqualStrings(payload, body);
}

test "unmasking in pieces matches unmasking in one go" {
    const a = testing.allocator;
    const mask = [4]u8{ 1, 2, 3, 4 };
    const original = "abcdefghij";

    var masked: [10]u8 = undefined;
    for (original, 0..) |c, i| masked[i] = c ^ mask[i % 4];

    const whole = try a.dupe(u8, &masked);
    defer a.free(whole);
    unmask(whole, mask, 0);

    const pieces = try a.dupe(u8, &masked);
    defer a.free(pieces);
    unmask(pieces[0..3], mask, 0);
    unmask(pieces[3..7], mask, 3);
    unmask(pieces[7..], mask, 7);

    try testing.expectEqualStrings(whole, pieces);
    try testing.expectEqualStrings(original, pieces);
}

test "an unmasked client frame is refused" {
    // 0x81 0x05 "hello" — a frame a naive server would happily accept.
    try testing.expectError(error.UnmaskedClientFrame, parseHeader(&[_]u8{ 0x81, 0x05, 'h', 'e', 'l', 'l', 'o' }));
}

test "reserved bits and oversized frames are refused" {
    try testing.expectError(error.ReservedBitsSet, parseHeader(&[_]u8{ 0xC1, 0x80, 0, 0, 0, 0 }));

    var huge: [14]u8 = @splat(0);
    huge[0] = 0x82; // fin + binary
    huge[1] = 0xFF; // masked, 64-bit length follows
    std.mem.writeInt(u64, huge[2..10], max_frame_payload + 1, .big);
    try testing.expectError(error.PayloadTooLarge, parseHeader(&huge));
}

test "a fragmented or long control frame is refused" {
    // ping, fin clear
    try testing.expectError(error.MalformedControlFrame, parseHeader(&[_]u8{ 0x09, 0x80, 0, 0, 0, 0 }));
    // close, 126-byte payload
    try testing.expectError(error.MalformedControlFrame, parseHeader(&[_]u8{ 0x88, 0xFE, 0, 126, 0, 0, 0, 0 }));
}

test "a partial header asks for more bytes instead of failing" {
    try testing.expectEqual(@as(?Frame, null), try parseHeader(&[_]u8{0x81}));
    // length 126 means two more length bytes, which are not here yet
    try testing.expectEqual(@as(?Frame, null), try parseHeader(&[_]u8{ 0x81, 0xFE }));
    // ...and the mask is still missing
    try testing.expectEqual(@as(?Frame, null), try parseHeader(&[_]u8{ 0x81, 0xFE, 0x01, 0x00 }));
}

test "the three payload length encodings are written and read back" {
    const a = testing.allocator;
    const sizes = [_]usize{ 0, 125, 126, 1000, 65535, 65536 };
    for (sizes) |n| {
        const payload = try a.alloc(u8, n);
        defer a.free(payload);
        @memset(payload, 'x');

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(a);
        try writeFrame(a, &out, .text, payload);

        // A server frame is unmasked, so parseHeader (the client-side rule)
        // rejects it; check the bytes directly.
        try testing.expectEqual(@as(u8, 0x81), out.items[0]);
        try testing.expectEqual(@as(u8, 0), out.items[1] & 0x80);
        const declared: u64 = switch (out.items[1] & 0x7f) {
            126 => std.mem.readInt(u16, out.items[2..4], .big),
            127 => std.mem.readInt(u64, out.items[2..10], .big),
            else => out.items[1] & 0x7f,
        };
        try testing.expectEqual(@as(u64, n), declared);
        try testing.expectEqual(n, out.items.len - (out.items.len - n));
    }
}

test "a close frame carries its code and a truncated reason" {
    const a = testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    const long: [200]u8 = @splat('r');
    try writeClose(a, &out, 1008, &long);
    try testing.expectEqual(@as(u8, 0x88), out.items[0]);
    try testing.expectEqual(@as(u8, 125), out.items[1]);
    try testing.expectEqual(@as(u16, 1008), std.mem.readInt(u16, out.items[2..4], .big));
}

test "a client frame is masked, and a server unmasks it to the same bytes" {
    const a = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    const mask = [4]u8{ 0x37, 0xfa, 0x21, 0x3d };
    try writeMaskedFrame(a, &out, .text, "{\"t\":\"ping\"}", mask);

    const f = (try parseHeader(out.items)).?;
    try std.testing.expectEqual(Opcode.text, f.opcode);
    try std.testing.expectEqual(mask, f.mask);
    const payload = out.items[f.header_len..@intCast(f.totalLen())];
    const copy = try a.dupe(u8, payload);
    defer a.free(copy);
    unmask(copy, f.mask, 0);
    try std.testing.expectEqualStrings("{\"t\":\"ping\"}", copy);
}

test "the client only accepts a 101 that answers its own key" {
    const a = std.testing.allocator;
    const key = "dGhlIHNhbXBsZSBub25jZQ==";
    var token: [28]u8 = undefined;
    const accept = acceptToken(key, &token);

    const good = try std.fmt.allocPrint(a, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nSec-WebSocket-Accept: {s}\r\n\r\n", .{accept});
    defer a.free(good);
    try std.testing.expect(clientHandshakeAccepted(good, key));

    // Right status, wrong token: a proxy or a different server.
    const wrong = "HTTP/1.1 101 Switching Protocols\r\nSec-WebSocket-Accept: AAAAAAAAAAAAAAAAAAAAAAAAAAA=\r\n\r\n";
    try std.testing.expect(!clientHandshakeAccepted(wrong, key));
    try std.testing.expect(!clientHandshakeAccepted("HTTP/1.1 403 Forbidden\r\n\r\n", key));
}

test "a client handshake names no origin unless it was given one" {
    const a = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try writeClientHandshake(a, &out, "realm.example:9777", "/sync", "abc==", null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "Origin:") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "Host: realm.example:9777\r\n") != null);

    out.clearRetainingCapacity();
    try writeClientHandshake(a, &out, "h", "/sync", "abc==", "https://app.example.com");
    try std.testing.expect(std.mem.indexOf(u8, out.items, "Origin: https://app.example.com\r\n") != null);
}
