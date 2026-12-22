//! notify.zig — telling something outside the realm that it changed.
//!
//! A device that is asleep is not holding a socket, so it learns nothing from
//! `pull`. Every mobile platform answers that with a push service, and a push
//! service is a third party: Apple's, Google's, or whatever a particular fleet
//! uses. This engine therefore does NOT try to be a push gateway. It emits a
//! signed webhook, and a relay the operator runs turns that into an APNs or
//! FCM call.
//!
//! That shape was not chosen for neatness; it is what the platform demands and
//! what this runtime can actually honour:
//!
//!   * APNs accepts only HTTP/2. There is no HTTP/2 client here, and writing
//!     one — HPACK, streams, flow control — to deliver a 200-byte payload is
//!     not a trade worth making inside a sync engine.
//!   * FCM's HTTP v1 API authenticates with an RS256 service-account JWT.
//!     Zig's standard library ships no RSA signer (verified: there is no
//!     `std.crypto.sign.rsa`), so that token cannot be minted here at all.
//!   * A signed webhook needs HMAC-SHA256 and nothing else, which std does
//!     have, and every push provider — including both of the above — is one
//!     short relay away from it.
//!
//! So the engine's job is the part only the engine can do: notice the write,
//! coalesce the burst, and deliver a message that cannot be forged or
//! replayed. `apns` and `fcm` below build the provider payloads anyway, so a
//! relay has no JSON to invent and no field name to get wrong.
//!
//! WHAT A NOTIFICATION DELIBERATELY DOES NOT CARRY
//!
//! No values. A notification travels over infrastructure the realm's operator
//! does not control and, for APNs and FCM, is readable by Apple and Google. An
//! event says that `patients/p-001` changed in scope `acme.clinic`, how many
//! ops landed and the cursor range they occupy — enough for a device to decide
//! to wake and pull, and not enough to be a data leak. A realm whose documents
//! are encrypted at rest would otherwise be announcing its contents in the
//! clear to two advertising companies.
//!
//! PUSH TARGETS ARE SERVER-LOCAL, LIKE CREDENTIALS
//!
//! Targets live in `<realm>/push.json`, never in the oplog. A push token is an
//! operational secret: replicating it would hand every replica of the realm
//! the ability to send notifications to every device in it, and a revoked
//! token would stay in the history for ever. `creds.json` is kept out of the
//! log for the same reason, and this file follows it.

const std = @import("std");
const ids = @import("ids.zig");
const scope_mod = @import("scope.zig");
const op_mod = @import("op.zig");
const value_mod = @import("value.zig");
const store_mod = @import("store.zig");
const http = @import("http.zig");
const tls_mod = @import("tls.zig");

const Io = std.Io;
const Dir = std.Io.Dir;
const net = std.Io.net;
const DeviceId = ids.DeviceId;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;

/// The side file, beside `creds.json` and for the same reason.
pub const targets_file = "push.json";

/// A secret shorter than this is not a secret. The same floor the realm token
/// uses, so an operator meets one rule rather than two.
pub const min_secret_len = 16;

/// Beyond this many undelivered events for one target, the oldest are dropped.
///
/// A target that has been down for an hour does not need an hour of history —
/// it needs to know that it is behind, which the cursor range in the newest
/// event already tells it. The alternative is an unbounded queue in a process
/// whose whole design is a bounded memory footprint.
pub const max_queue_per_target = 64;

pub const Error = error{
    SecretTooShort,
    UnsupportedUrl,
    TargetExists,
    NoSuchTarget,
    TooManyTargets,
    DeliveryRefused,
    DeliveryFailed,
} || std.mem.Allocator.Error;

/// At most this many targets per realm.
///
/// Fixed so the registry is one allocation and a malformed `push.json` cannot
/// ask the process for an arbitrary amount of memory before it is validated.
pub const max_targets = 32;

// ---------------------------------------------------------------------------
// What happened
// ---------------------------------------------------------------------------

/// The op kinds a notification reports, as a set rather than a list.
///
/// A burst of forty ops on one document is one notification, and the useful
/// summary of it is *which kinds* were involved — a receiver that only cares
/// about deletions can filter without a second round trip. A bitset makes the
/// union free, which matters because coalescing performs it on every op.
pub const KindSet = packed struct(u8) {
    set: bool = false,
    del: bool = false,
    inc: bool = false,
    sadd: bool = false,
    srem: bool = false,
    docdel: bool = false,
    _pad: u2 = 0,

    pub fn with(self: KindSet, k: op_mod.Kind) KindSet {
        var out = self;
        switch (k) {
            .set => out.set = true,
            .del => out.del = true,
            .inc => out.inc = true,
            .sadd => out.sadd = true,
            .srem => out.srem = true,
            .docdel => out.docdel = true,
        }
        return out;
    }

    pub fn unionWith(self: KindSet, other: KindSet) KindSet {
        return .{
            .set = self.set or other.set,
            .del = self.del or other.del,
            .inc = self.inc or other.inc,
            .sadd = self.sadd or other.sadd,
            .srem = self.srem or other.srem,
            .docdel = self.docdel or other.docdel,
        };
    }

    pub fn isEmpty(self: KindSet) bool {
        return !(self.set or self.del or self.inc or self.sadd or self.srem or self.docdel);
    }
};

/// One notification's worth of change. Values are absent on purpose; see the
/// file header.
pub const Event = struct {
    /// Hex realm id, so a relay serving several realms can route.
    realm: u64,
    /// The scope the ops landed in. Empty is the realm-wide scope.
    scope: []const u8,
    /// Set only when every op in the event touched one collection, which is
    /// the common case and the one a receiver can act on.
    collection: ?[]const u8 = null,
    /// Set only when every op touched one document.
    doc: ?[]const u8 = null,
    /// Log sequence numbers, inclusive. A device that has pulled past
    /// `cursor_to` can ignore the event entirely.
    cursor_from: u64,
    cursor_to: u64,
    /// How many ops the event stands for. One notification, forty ops.
    ops: u32,
    kinds: KindSet,
    /// The device that wrote. A relay uses it to avoid waking the author.
    writer: DeviceId,

    /// The JSON body a webhook receives. Stable field names: a relay parses
    /// this, so renaming a key is a breaking change.
    pub fn appendJson(self: Event, allocator: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        try out.appendSlice(allocator, "{\"realm\":\"");
        try appendHex64(allocator, out, self.realm);
        try out.appendSlice(allocator, "\",\"scope\":");
        try appendJsonString(allocator, out, self.scope);
        if (self.collection) |c| {
            try out.appendSlice(allocator, ",\"collection\":");
            try appendJsonString(allocator, out, c);
        }
        if (self.doc) |d| {
            try out.appendSlice(allocator, ",\"doc\":");
            try appendJsonString(allocator, out, d);
        }
        try out.appendSlice(allocator, ",\"from\":");
        try appendU64(allocator, out, self.cursor_from);
        try out.appendSlice(allocator, ",\"to\":");
        try appendU64(allocator, out, self.cursor_to);
        try out.appendSlice(allocator, ",\"ops\":");
        try appendU64(allocator, out, self.ops);
        try out.appendSlice(allocator, ",\"kinds\":[");
        var first = true;
        inline for (.{
            .{ "set", self.kinds.set },
            .{ "del", self.kinds.del },
            .{ "inc", self.kinds.inc },
            .{ "sadd", self.kinds.sadd },
            .{ "srem", self.kinds.srem },
            .{ "docdel", self.kinds.docdel },
        }) |pair| {
            if (pair[1]) {
                if (!first) try out.append(allocator, ',');
                first = false;
                try out.append(allocator, '"');
                try out.appendSlice(allocator, pair[0]);
                try out.append(allocator, '"');
            }
        }
        try out.appendSlice(allocator, "],\"writer\":\"");
        // DeviceId formats itself; a second hex printer here would be a second
        // place for the 16-digit fixed width to drift.
        var dev_buf: [16]u8 = undefined;
        try out.appendSlice(allocator, self.writer.text(&dev_buf));
        try out.appendSlice(allocator, "\"}");
    }
};

// ---------------------------------------------------------------------------
// Signing
// ---------------------------------------------------------------------------

/// Header names. `X-Hkm-` rather than a bare name so a receiver behind a proxy
/// that rewrites unknown headers still sees them.
pub const sig_header = "X-Hkm-Signature";
pub const ts_header = "X-Hkm-Timestamp";

/// How far a receiver should let a timestamp drift before refusing it.
///
/// Published here rather than left to each receiver, because a webhook
/// signature without a replay window is not much of a signature: an attacker
/// who captures one delivery can send it again for ever, and "the realm
/// changed" replayed a thousand times is a denial of service against a push
/// quota.
pub const replay_window_ms: i64 = 5 * 60 * 1000;

/// `HMAC-SHA256(secret, "<timestamp>.<body>")`, lowercase hex.
///
/// The timestamp is inside the signed material, not merely sent alongside it.
/// Signing the body alone would let anyone move a valid delivery to a new
/// timestamp and defeat the replay window it was supposed to enforce.
pub fn sign(secret: []const u8, timestamp_ms: i64, body: []const u8, out: *[64]u8) void {
    var mac: HmacSha256 = .init(secret);
    var ts_buf: [24]u8 = undefined;
    const ts = std.fmt.bufPrint(&ts_buf, "{d}", .{timestamp_ms}) catch unreachable;
    mac.update(ts);
    mac.update(".");
    mac.update(body);
    var tag: [HmacSha256.mac_length]u8 = undefined;
    mac.final(&tag);
    _ = std.fmt.bufPrint(out, "{x}", .{&tag}) catch unreachable;
}

/// Constant-time check of a signature a receiver presents back to us.
///
/// Present so a relay written against this engine has one correct
/// implementation to copy rather than reaching for `mem.eql`, which leaks the
/// position of the first wrong byte and lets a forger find a tag one byte at
/// a time.
pub fn verify(secret: []const u8, timestamp_ms: i64, body: []const u8, presented: []const u8) bool {
    if (presented.len != 64) return false;
    var expect: [64]u8 = undefined;
    sign(secret, timestamp_ms, body, &expect);
    return std.crypto.timing_safe.eql([64]u8, expect, presented[0..64].*);
}

// ---------------------------------------------------------------------------
// Small JSON helpers — the engine does not link a JSON writer
// ---------------------------------------------------------------------------

fn appendU64(a: std.mem.Allocator, out: *std.ArrayList(u8), v: u64) !void {
    try out.print(a, "{d}", .{v});
}

fn appendHex64(a: std.mem.Allocator, out: *std.ArrayList(u8), v: u64) !void {
    try out.print(a, "{x:0>16}", .{v});
}

/// A JSON string literal, quotes and escapes included.
///
/// Delegated rather than written again: `value.zig` already owns this, every
/// side file in the realm goes through it, and a second escaper is a second
/// place for the control-character rule to drift. A document id and a scope
/// segment both reach this from the wire, so getting it wrong would mean a
/// body whose signature is valid over malformed JSON — the receiver rejects a
/// correctly signed delivery and has no way to see why.
fn appendJsonString(a: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try value_mod.appendJsonString(a, out, s);
}

test "an event renders the shape a relay parses, and no values" {
    const a = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    const ev: Event = .{
        .realm = 0x90016cd5a4742965,
        .scope = "acme.clinic",
        .collection = "patients",
        .doc = "p-001",
        .cursor_from = 40,
        .cursor_to = 91,
        .ops = 12,
        .kinds = (KindSet{}).with(.set).with(.inc),
        .writer = .{ .raw = 0x18eab3d291309a74 },
    };
    try ev.appendJson(a, &out);
    try std.testing.expectEqualStrings(
        "{\"realm\":\"90016cd5a4742965\",\"scope\":\"acme.clinic\",\"collection\":\"patients\"," ++
            "\"doc\":\"p-001\",\"from\":40,\"to\":91,\"ops\":12,\"kinds\":[\"set\",\"inc\"]," ++
            "\"writer\":\"18eab3d291309a74\"}",
        out.items,
    );
    // The property that matters: nothing in the body can be a document value.
    try std.testing.expect(std.mem.indexOf(u8, out.items, "value") == null);
}

test "a document id with a quote in it cannot break the JSON it is signed over" {
    const a = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    const ev: Event = .{
        .realm = 1,
        .scope = "",
        .collection = "c",
        .doc = "p\"-\n001",
        .cursor_from = 1,
        .cursor_to = 1,
        .ops = 1,
        .kinds = (KindSet{}).with(.del),
        .writer = .{ .raw = 2 },
    };
    try ev.appendJson(a, &out);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\"p\\\"-\\n001\"") != null);
    // And it still parses.
    const parsed = try std.json.parseFromSlice(std.json.Value, a, out.items, .{});
    defer parsed.deinit();
}

test "the signature covers the timestamp, so a delivery cannot be moved in time" {
    const secret = "0123456789abcdef";
    var at_1000: [64]u8 = undefined;
    var at_2000: [64]u8 = undefined;
    sign(secret, 1000, "{\"a\":1}", &at_1000);
    sign(secret, 2000, "{\"a\":1}", &at_2000);
    try std.testing.expect(!std.mem.eql(u8, &at_1000, &at_2000));
    try std.testing.expect(verify(secret, 1000, "{\"a\":1}", &at_1000));
    try std.testing.expect(!verify(secret, 2000, "{\"a\":1}", &at_1000));
}

test "a wrong secret, a wrong body and a short tag are all refused" {
    var tag: [64]u8 = undefined;
    sign("0123456789abcdef", 7, "body", &tag);
    try std.testing.expect(!verify("0123456789abcdeg", 7, "body", &tag));
    try std.testing.expect(!verify("0123456789abcdef", 7, "bodz", &tag));
    try std.testing.expect(!verify("0123456789abcdef", 7, "body", tag[0..63]));
}

test "kind sets union rather than accumulate duplicates" {
    const a = (KindSet{}).with(.set).with(.set).with(.inc);
    const b = (KindSet{}).with(.docdel);
    const u = a.unionWith(b);
    try std.testing.expect(u.set and u.inc and u.docdel);
    try std.testing.expect(!u.sadd);
    try std.testing.expect((KindSet{}).isEmpty());
    try std.testing.expect(!u.isEmpty());
}

// ---------------------------------------------------------------------------
// Where a notification goes
// ---------------------------------------------------------------------------

/// One webhook destination.
///
/// `device` and `scope` are filters, not addressing: a target with a device
/// set is told only about writes that device did not make (there is no point
/// waking the author), and one with a scope set hears only that subtree. Both
/// empty means every write in the realm, which is the right setting for the
/// single relay most deployments run.
pub const Target = struct {
    /// Operator-chosen name. The handle for `revoke`, so it appears in logs.
    id: []const u8,
    /// `http://`, `https://`, or a unix socket path for a relay on the same
    /// machine. Cleartext `http://` is accepted only for a loopback host; see
    /// `parseUrl`.
    url: []const u8,
    /// Shared secret for `sign`. At least `min_secret_len` bytes.
    secret: []const u8,
    /// Only writes NOT made by this device are reported. Null means all.
    device: ?DeviceId = null,
    /// Only writes in this scope subtree. Empty means the whole realm.
    scope: []const u8 = "",
    /// The coalescing window. A burst inside it becomes one delivery.
    debounce_ms: u32 = 1000,
    /// Set when delivery has failed enough times to stop trying; cleared by
    /// an operator. Kept rather than deleted so the failure is visible.
    disabled: bool = false,
    /// Diagnostics an operator reads when push "stopped working".
    delivered: u64 = 0,
    failed: u64 = 0,
    last_status: u16 = 0,
    last_attempt_ms: i64 = 0,

    pub fn wants(self: Target, ev: Event) bool {
        if (self.disabled) return false;
        if (self.device) |d| {
            if (d.raw == ev.writer.raw) return false;
        }
        // `covers` matches on segment boundaries, so a target scoped to
        // `acme` hears `acme.clinic` and never `acme-corp`.
        if (self.scope.len != 0 and !scope_mod.covers(self.scope, ev.scope)) return false;
        return true;
    }
};

/// Where a notification is sent, after parsing.
pub const Url = struct {
    tls: bool,
    host: []const u8,
    port: u16,
    path: []const u8,
    /// Set instead of host/port when the target is a unix socket.
    unix_path: ?[]const u8 = null,
};

/// Split a target URL into what the transport needs.
///
/// Cleartext `http://` is refused unless the host is loopback. A webhook body
/// carries no document values, but it does carry a valid HMAC over a known
/// structure, and handing that to anyone on the path is how a shared secret
/// becomes a guessing game. A relay on the same host is the ordinary case and
/// is still allowed.
pub fn parseUrl(url: []const u8) Error!Url {
    if (std.mem.startsWith(u8, url, "unix:")) {
        const p = url["unix:".len..];
        if (p.len == 0) return error.UnsupportedUrl;
        return .{ .tls = false, .host = "localhost", .port = 0, .path = "/", .unix_path = p };
    }
    const tls = std.mem.startsWith(u8, url, "https://");
    const cleartext = std.mem.startsWith(u8, url, "http://");
    if (!tls and !cleartext) return error.UnsupportedUrl;
    const rest = url[(if (tls) "https://".len else "http://".len)..];
    if (rest.len == 0) return error.UnsupportedUrl;

    const slash = std.mem.indexOfScalar(u8, rest, '/');
    const authority = if (slash) |i| rest[0..i] else rest;
    const path = if (slash) |i| rest[i..] else "/";
    if (authority.len == 0) return error.UnsupportedUrl;

    var host = authority;
    var port: u16 = if (tls) 443 else 80;
    if (std.mem.lastIndexOfScalar(u8, authority, ':')) |c| {
        // Only a colon after the last ']' is a port, so an IPv6 literal is not
        // split down the middle of its address.
        const bracket = std.mem.lastIndexOfScalar(u8, authority, ']');
        if (bracket == null or c > bracket.?) {
            host = authority[0..c];
            port = std.fmt.parseInt(u16, authority[c + 1 ..], 10) catch return error.UnsupportedUrl;
        }
    }
    if (host.len == 0) return error.UnsupportedUrl;

    if (cleartext and !isLoopbackHost(host)) return error.UnsupportedUrl;
    return .{ .tls = tls, .host = host, .port = port, .path = path };
}

fn isLoopbackHost(host: []const u8) bool {
    if (std.mem.eql(u8, host, "localhost")) return true;
    if (std.mem.eql(u8, host, "::1") or std.mem.eql(u8, host, "[::1]")) return true;
    // Every 127.0.0.0/8 address, not only 127.0.0.1 — 127.0.0.2 is just as
    // local, and a rule that says otherwise is a rule people work around.
    if (std.mem.startsWith(u8, host, "127.")) {
        _ = net.Ip4Address.parse(host, 0) catch return false;
        return true;
    }
    return false;
}

test "a cleartext webhook is refused unless the relay is on this machine" {
    try std.testing.expectError(error.UnsupportedUrl, parseUrl("http://relay.example.com/hook"));
    const local = try parseUrl("http://127.0.0.1:9000/hook");
    try std.testing.expect(!local.tls);
    try std.testing.expectEqual(@as(u16, 9000), local.port);
    try std.testing.expectEqualStrings("/hook", local.path);
    _ = try parseUrl("http://localhost/hook");
    _ = try parseUrl("http://127.0.0.2/hook");
}

test "a url splits into transport, host, port and path" {
    const u = try parseUrl("https://relay.example.com/push/realm");
    try std.testing.expect(u.tls);
    try std.testing.expectEqualStrings("relay.example.com", u.host);
    try std.testing.expectEqual(@as(u16, 443), u.port);
    try std.testing.expectEqualStrings("/push/realm", u.path);

    const bare = try parseUrl("https://relay.example.com");
    try std.testing.expectEqualStrings("/", bare.path);

    const sock = try parseUrl("unix:/run/hkm-push.sock");
    try std.testing.expectEqualStrings("/run/hkm-push.sock", sock.unix_path.?);
}

test "an ipv6 literal keeps its address and loses only the port" {
    const u = try parseUrl("https://[2001:db8::1]:8443/hook");
    try std.testing.expectEqualStrings("[2001:db8::1]", u.host);
    try std.testing.expectEqual(@as(u16, 8443), u.port);
    const noport = try parseUrl("https://[2001:db8::1]/hook");
    try std.testing.expectEqualStrings("[2001:db8::1]", noport.host);
    try std.testing.expectEqual(@as(u16, 443), noport.port);
}

test "a scheme we cannot speak is refused rather than guessed at" {
    try std.testing.expectError(error.UnsupportedUrl, parseUrl("ftp://relay/hook"));
    try std.testing.expectError(error.UnsupportedUrl, parseUrl("relay.example.com/hook"));
    try std.testing.expectError(error.UnsupportedUrl, parseUrl("https://"));
    try std.testing.expectError(error.UnsupportedUrl, parseUrl("unix:"));
}

test "a target filters by writer and by scope" {
    const t: Target = .{
        .id = "relay",
        .url = "https://r/h",
        .secret = "0123456789abcdef",
        .device = .{ .raw = 7 },
        .scope = "acme.clinic",
    };
    const base: Event = .{
        .realm = 1,
        .scope = "acme.clinic.triage",
        .cursor_from = 1,
        .cursor_to = 1,
        .ops = 1,
        .kinds = (KindSet{}).with(.set),
        .writer = .{ .raw = 9 },
    };
    try std.testing.expect(t.wants(base));

    // The author is not woken by their own write.
    var own = base;
    own.writer = .{ .raw = 7 };
    try std.testing.expect(!t.wants(own));

    // A sibling scope is not this target's business. `acme-corp` must not
    // match `acme` either — prefix matching is on segment boundaries.
    var other = base;
    other.scope = "acme.pharmacy";
    try std.testing.expect(!t.wants(other));
    var lookalike = base;
    lookalike.scope = "acme-corp.clinic";
    try std.testing.expect(!t.wants(lookalike));

    var off = t;
    off.disabled = true;
    try std.testing.expect(!off.wants(base));
}

// ---------------------------------------------------------------------------
// Coalescing
// ---------------------------------------------------------------------------

/// How many (target, scope) pairs may be waiting at once.
///
/// Bounded because this sits in the write path's shadow: a realm taking a
/// bulk import writes thousands of ops a second across many scopes, and an
/// unbounded pending table would turn a burst of writes into a burst of
/// memory. When it is full the oldest entry is released early, which sends a
/// notification sooner than its debounce asked for — the harmless direction.
pub const max_pending = 64;

const name_cap = scope_mod.max_len;

/// One notification being assembled.
///
/// Keyed by (target, scope) rather than by target alone, so a write in
/// `acme.clinic` and one in `acme.pharmacy` do not merge into an event whose
/// scope is a lie. Within one scope, a burst across several documents collapses
/// to an event with `collection` and `doc` cleared — which is exactly what
/// those optional fields are for, and why a receiver must treat them as a
/// hint rather than a promise.
const Pending = struct {
    active: bool = false,
    target: usize = 0,
    first_ms: i64 = 0,
    ops: u32 = 0,
    cursor_from: u64 = 0,
    cursor_to: u64 = 0,
    kinds: KindSet = .{},
    writer: DeviceId = DeviceId.zero,
    scope_buf: [name_cap]u8 = undefined,
    scope_len: usize = 0,
    coll_buf: [name_cap]u8 = undefined,
    coll_len: usize = 0,
    coll_mixed: bool = false,
    doc_buf: [name_cap]u8 = undefined,
    doc_len: usize = 0,
    doc_mixed: bool = false,

    fn scope(self: *const Pending) []const u8 {
        return self.scope_buf[0..self.scope_len];
    }

    fn event(self: *const Pending, realm: u64) Event {
        return .{
            .realm = realm,
            .scope = self.scope_buf[0..self.scope_len],
            .collection = if (self.coll_mixed or self.coll_len == 0)
                null
            else
                self.coll_buf[0..self.coll_len],
            .doc = if (self.doc_mixed or self.doc_len == 0)
                null
            else
                self.doc_buf[0..self.doc_len],
            .cursor_from = self.cursor_from,
            .cursor_to = self.cursor_to,
            .ops = self.ops,
            .kinds = self.kinds,
            .writer = self.writer,
        };
    }
};

fn setField(buf: *[name_cap]u8, len: *usize, mixed: *bool, v: []const u8) void {
    if (mixed.*) return;
    if (len.* == 0) {
        const n = @min(v.len, name_cap);
        @memcpy(buf[0..n], v[0..n]);
        len.* = n;
        return;
    }
    if (!std.mem.eql(u8, buf[0..len.*], v)) mixed.* = true;
}

/// Turns a stream of ops into at most one notification per target per window.
///
/// A device that writes forty fields to one patient record should produce one
/// wake-up, not forty. Without this, a bulk import becomes a denial of service
/// against the operator's own push quota, and on a phone it becomes forty
/// radio wake-ups and a flat battery — which is the failure users notice.
pub const Coalescer = struct {
    realm: u64,
    pending: [max_pending]Pending = @splat(.{}),

    /// Fold one op in, for one target.
    ///
    /// `cursor` is the op's own log sequence number, which is what lets a
    /// receiver decide the event is already covered by what it has pulled.
    pub fn note(
        self: *Coalescer,
        target: usize,
        now_ms: i64,
        scope: []const u8,
        collection: []const u8,
        doc: []const u8,
        kind: op_mod.Kind,
        writer: DeviceId,
        cursor: u64,
    ) void {
        if (self.find(target, scope)) |p| {
            p.ops +|= 1;
            p.cursor_from = @min(p.cursor_from, cursor);
            p.cursor_to = @max(p.cursor_to, cursor);
            p.kinds = p.kinds.with(kind);
            setField(&p.coll_buf, &p.coll_len, &p.coll_mixed, collection);
            setField(&p.doc_buf, &p.doc_len, &p.doc_mixed, doc);
            return;
        }
        const slot = self.freeSlot() orelse self.oldest();
        slot.* = .{
            .active = true,
            .target = target,
            .first_ms = now_ms,
            .ops = 1,
            .cursor_from = cursor,
            .cursor_to = cursor,
            .kinds = (KindSet{}).with(kind),
            .writer = writer,
        };
        const n = @min(scope.len, name_cap);
        @memcpy(slot.scope_buf[0..n], scope[0..n]);
        slot.scope_len = n;
        setField(&slot.coll_buf, &slot.coll_len, &slot.coll_mixed, collection);
        setField(&slot.doc_buf, &slot.doc_len, &slot.doc_mixed, doc);
    }

    /// Release every event whose window has closed. `out` is filled with at
    /// most `out.len` events; the count is returned.
    ///
    /// The caller delivers; this type never touches a socket, because the
    /// write path must not block on a relay that has stopped answering.
    pub fn drain(
        self: *Coalescer,
        now_ms: i64,
        debounce_ms: u32,
        out: []Event,
        out_targets: []usize,
    ) usize {
        var n: usize = 0;
        for (&self.pending) |*p| {
            if (n == out.len) break;
            if (!p.active) continue;
            if (now_ms - p.first_ms < debounce_ms) continue;
            out[n] = p.event(self.realm);
            out_targets[n] = p.target;
            n += 1;
        }
        return n;
    }

    /// Mark the drained entries free. Separate from `drain` because the events
    /// borrow the pending slots' buffers: clearing them before the caller has
    /// sent would hand it a scope string that has already been overwritten.
    pub fn release(self: *Coalescer, now_ms: i64, debounce_ms: u32, count: usize) void {
        var seen: usize = 0;
        for (&self.pending) |*p| {
            if (seen == count) break;
            if (!p.active) continue;
            if (now_ms - p.first_ms < debounce_ms) continue;
            p.active = false;
            p.coll_len = 0;
            p.coll_mixed = false;
            p.doc_len = 0;
            p.doc_mixed = false;
            seen += 1;
        }
    }

    fn find(self: *Coalescer, target: usize, scope: []const u8) ?*Pending {
        for (&self.pending) |*p| {
            if (p.active and p.target == target and std.mem.eql(u8, p.scope(), scope)) return p;
        }
        return null;
    }

    fn freeSlot(self: *Coalescer) ?*Pending {
        for (&self.pending) |*p| {
            if (!p.active) return p;
        }
        return null;
    }

    fn oldest(self: *Coalescer) *Pending {
        var best: *Pending = &self.pending[0];
        for (&self.pending) |*p| {
            if (p.first_ms < best.first_ms) best = p;
        }
        return best;
    }
};

test "forty ops on one document become one notification" {
    var c: Coalescer = .{ .realm = 5 };
    var i: u64 = 0;
    while (i < 40) : (i += 1) {
        c.note(0, 1000, "acme.clinic", "patients", "p-001", .set, .{ .raw = 3 }, 100 + i);
    }
    var evs: [8]Event = undefined;
    var tgts: [8]usize = undefined;
    const n = c.drain(2500, 1000, &evs, &tgts);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqual(@as(u32, 40), evs[0].ops);
    try std.testing.expectEqual(@as(u64, 100), evs[0].cursor_from);
    try std.testing.expectEqual(@as(u64, 139), evs[0].cursor_to);
    try std.testing.expectEqualStrings("patients", evs[0].collection.?);
    try std.testing.expectEqualStrings("p-001", evs[0].doc.?);
}

test "a burst across documents reports the collection and drops the doc" {
    var c: Coalescer = .{ .realm = 5 };
    c.note(0, 0, "s", "patients", "p-001", .set, .{ .raw = 1 }, 1);
    c.note(0, 0, "s", "patients", "p-002", .inc, .{ .raw = 1 }, 2);
    var evs: [4]Event = undefined;
    var tgts: [4]usize = undefined;
    try std.testing.expectEqual(@as(usize, 1), c.drain(5000, 1000, &evs, &tgts));
    try std.testing.expectEqualStrings("patients", evs[0].collection.?);
    try std.testing.expect(evs[0].doc == null);
    try std.testing.expect(evs[0].kinds.set and evs[0].kinds.inc);
}

test "two scopes never merge into one event that misreports where the write landed" {
    var c: Coalescer = .{ .realm = 5 };
    c.note(0, 0, "acme.clinic", "beds", "b1", .set, .{ .raw = 1 }, 1);
    c.note(0, 0, "acme.pharmacy", "beds", "b1", .set, .{ .raw = 1 }, 2);
    var evs: [4]Event = undefined;
    var tgts: [4]usize = undefined;
    try std.testing.expectEqual(@as(usize, 2), c.drain(5000, 1000, &evs, &tgts));
    try std.testing.expect(!std.mem.eql(u8, evs[0].scope, evs[1].scope));
}

test "a window still open is not drained, and a closed one is released once" {
    var c: Coalescer = .{ .realm = 5 };
    c.note(0, 1000, "s", "c", "d", .set, .{ .raw = 1 }, 1);
    var evs: [4]Event = undefined;
    var tgts: [4]usize = undefined;
    try std.testing.expectEqual(@as(usize, 0), c.drain(1500, 1000, &evs, &tgts));
    const n = c.drain(2000, 1000, &evs, &tgts);
    try std.testing.expectEqual(@as(usize, 1), n);
    c.release(2000, 1000, n);
    try std.testing.expectEqual(@as(usize, 0), c.drain(9000, 1000, &evs, &tgts));
}

test "a full pending table releases the oldest instead of growing" {
    var c: Coalescer = .{ .realm = 5 };
    var i: usize = 0;
    // One distinct scope per slot, then one more than fits.
    while (i < max_pending + 4) : (i += 1) {
        var buf: [16]u8 = undefined;
        const s = std.fmt.bufPrint(&buf, "s{d}", .{i}) catch unreachable;
        c.note(0, @intCast(1000 + i), s, "c", "d", .set, .{ .raw = 1 }, @intCast(i));
    }
    var active: usize = 0;
    for (c.pending) |p| {
        if (p.active) active += 1;
    }
    try std.testing.expectEqual(@as(usize, max_pending), active);
    // The survivors are the newest: scope "s0" was evicted first.
    try std.testing.expect(c.find(0, "s0") == null);
    try std.testing.expect(c.find(0, "s67") != null);
}

// ---------------------------------------------------------------------------
// Provider payloads — built here so a relay invents nothing
// ---------------------------------------------------------------------------

/// APNs and FCM bodies.
///
/// The engine cannot deliver either one itself — APNs is HTTP/2 only, and
/// FCM's HTTP v1 token is RS256, which std cannot sign — so these exist for
/// the relay at the other end of the webhook. They are here rather than in the
/// relay because the field names are the part that is easy to get wrong and
/// hard to notice: a silent push with `content-available` misspelled is
/// accepted by Apple with a 200 and simply never wakes the app.
pub const providers = struct {
    /// A silent, data-only APNs payload: wake, pull, go back to sleep.
    ///
    /// `content-available: 1` with no alert is what makes it silent, and it
    /// must be accompanied by the `apns-push-type: background` header and
    /// `apns-priority: 5` — stated here because Apple rejects the
    /// combination's absence rather than the payload, so a relay that sets
    /// only the body gets a 400 it cannot explain.
    pub fn apnsSilent(
        allocator: std.mem.Allocator,
        out: *std.ArrayList(u8),
        ev: Event,
    ) !void {
        try out.appendSlice(allocator, "{\"aps\":{\"content-available\":1},\"hkm\":");
        try ev.appendJson(allocator, out);
        try out.append(allocator, '}');
    }

    /// An FCM HTTP v1 message. `token` is the device's registration token.
    ///
    /// The event goes in `data`, not `notification`: a `notification` block
    /// makes Android display something on the user's behalf and does not wake
    /// the app's handler when it is backgrounded, which is the opposite of
    /// what a sync wake-up needs. `data` values must be strings, so the event
    /// is carried as one JSON-encoded string rather than a nested object.
    pub fn fcmData(
        allocator: std.mem.Allocator,
        out: *std.ArrayList(u8),
        token: []const u8,
        ev: Event,
    ) !void {
        var inner: std.ArrayList(u8) = .empty;
        defer inner.deinit(allocator);
        try ev.appendJson(allocator, &inner);

        try out.appendSlice(allocator, "{\"message\":{\"token\":");
        try appendJsonString(allocator, out, token);
        try out.appendSlice(allocator, ",\"data\":{\"hkm\":");
        try appendJsonString(allocator, out, inner.items);
        try out.appendSlice(allocator, "},\"android\":{\"priority\":\"high\"}");
        try out.appendSlice(allocator,
            ",\"apns\":{\"headers\":{\"apns-priority\":\"5\",\"apns-push-type\":\"background\"}," ++
                "\"payload\":{\"aps\":{\"content-available\":1}}}}}");
    }
};

test "a silent apns payload carries the event and nothing displayable" {
    const a = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    const ev: Event = .{
        .realm = 1,
        .scope = "s",
        .cursor_from = 1,
        .cursor_to = 2,
        .ops = 2,
        .kinds = (KindSet{}).with(.set),
        .writer = .{ .raw = 1 },
    };
    try providers.apnsSilent(a, &out, ev);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "\"content-available\":1") != null);
    // No alert, no badge, no sound: a sync wake-up must not surface to the user.
    try std.testing.expect(std.mem.indexOf(u8, out.items, "alert") == null);
    try std.testing.expect(std.mem.indexOf(u8, out.items, "sound") == null);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, out.items, .{});
    defer parsed.deinit();
}

test "an fcm message is data-only and survives a round trip through json" {
    const a = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    const ev: Event = .{
        .realm = 0xabc,
        .scope = "acme.clinic",
        .collection = "patients",
        .cursor_from = 7,
        .cursor_to = 9,
        .ops = 3,
        .kinds = (KindSet{}).with(.del),
        .writer = .{ .raw = 2 },
    };
    try providers.fcmData(a, &out, "tok-123", ev);
    const parsed = try std.json.parseFromSlice(std.json.Value, a, out.items, .{});
    defer parsed.deinit();
    const msg = parsed.value.object.get("message").?.object;
    try std.testing.expectEqualStrings("tok-123", msg.get("token").?.string);
    // `notification` would display something and not wake the handler.
    try std.testing.expect(msg.get("notification") == null);
    // The event is a JSON string inside data, and it parses back.
    const nested = msg.get("data").?.object.get("hkm").?.string;
    const inner = try std.json.parseFromSlice(std.json.Value, a, nested, .{});
    defer inner.deinit();
    try std.testing.expectEqualStrings("acme.clinic", inner.value.object.get("scope").?.string);
}

// ---------------------------------------------------------------------------
// Delivery
// ---------------------------------------------------------------------------

/// What the caller should do after an attempt.
pub const Outcome = enum {
    /// 2xx. Count it and move on.
    delivered,
    /// A transport failure, a 5xx, a 408 or a 429: the relay may yet recover.
    retry,
    /// A 4xx that will not change: a wrong path, a rejected signature, a relay
    /// that has never heard of this realm. Retrying it for ever is how a
    /// misconfiguration becomes a traffic source, so the target is disabled
    /// and an operator has to look at it.
    permanent,
};

pub fn classify(status: u16) Outcome {
    if (status >= 200 and status < 300) return .delivered;
    if (status == 408 or status == 429) return .retry;
    if (status >= 500) return .retry;
    return .permanent;
}

/// Backoff for attempt `n`, counted from 1, capped and jittered.
///
/// Jitter is not decoration: every device in a clinic wakes on the same event,
/// so a fixed schedule has them all retry in the same millisecond and the
/// relay is hit by the same thundering herd that just failed.
pub fn backoffMs(attempt: u32, jitter: u32) u32 {
    const base: u32 = 500;
    const capped = @min(attempt, 7); // 500ms .. 32s
    const delay = base * (@as(u32, 1) << @intCast(capped - 1));
    return delay + (jitter % (delay / 4 + 1));
}

test "backoff grows, caps and never returns the same value for every device" {
    try std.testing.expect(backoffMs(1, 0) == 500);
    try std.testing.expect(backoffMs(2, 0) == 1000);
    try std.testing.expect(backoffMs(8, 0) == backoffMs(7, 0)); // capped
    try std.testing.expect(backoffMs(3, 999) != backoffMs(3, 0));
    // Jitter only ever adds, and never more than a quarter.
    try std.testing.expect(backoffMs(3, 0xffff_ffff) <= 2000 + 500);
}

test "a 2xx is done, a 5xx is retried and a 404 stops the target" {
    try std.testing.expectEqual(Outcome.delivered, classify(200));
    try std.testing.expectEqual(Outcome.delivered, classify(204));
    try std.testing.expectEqual(Outcome.retry, classify(503));
    try std.testing.expectEqual(Outcome.retry, classify(429));
    try std.testing.expectEqual(Outcome.retry, classify(408));
    // A rejected signature is a configuration error, not a blip.
    try std.testing.expectEqual(Outcome.permanent, classify(401));
    try std.testing.expectEqual(Outcome.permanent, classify(404));
}

/// Build the HTTP/1.1 request a webhook receives.
///
/// Separate from sending so it can be asserted byte for byte in a test — the
/// signature is computed over the body, and a request whose Content-Length
/// disagrees with the bytes that follow it is the one bug in this file that
/// would look like "the relay sometimes rejects us".
pub fn buildRequest(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    url: Url,
    secret: []const u8,
    timestamp_ms: i64,
    body: []const u8,
) !void {
    var tag: [64]u8 = undefined;
    sign(secret, timestamp_ms, body, &tag);
    try out.print(allocator, "POST {s} HTTP/1.1\r\n", .{url.path});
    try out.print(allocator, "Host: {s}\r\n", .{url.host});
    try out.appendSlice(allocator, "User-Agent: hkm-sync\r\n");
    try out.appendSlice(allocator, "Content-Type: application/json\r\n");
    try out.print(allocator, "{s}: {d}\r\n", .{ ts_header, timestamp_ms });
    try out.print(allocator, "{s}: {s}\r\n", .{ sig_header, &tag });
    try out.print(allocator, "Content-Length: {d}\r\n", .{body.len});
    try out.appendSlice(allocator, "Connection: close\r\n\r\n");
    try out.appendSlice(allocator, body);
}

test "the request's length matches its body and its signature verifies" {
    const a = std.testing.allocator;
    var req: std.ArrayList(u8) = .empty;
    defer req.deinit(a);
    const body = "{\"realm\":\"1\"}";
    try buildRequest(a, &req, try parseUrl("https://relay.example.com/hook"), "0123456789abcdef", 1700, body);

    const head_end = std.mem.indexOf(u8, req.items, "\r\n\r\n").? + 4;
    const sent_body = req.items[head_end..];
    try std.testing.expectEqualStrings(body, sent_body);

    const head = req.items[0..head_end];
    const len_text = http.header(head, "Content-Length").?;
    try std.testing.expectEqual(body.len, try std.fmt.parseInt(usize, len_text, 10));
    try std.testing.expectEqualStrings("relay.example.com", http.header(head, "Host").?);

    const presented = http.header(head, sig_header).?;
    const ts = try std.fmt.parseInt(i64, http.header(head, ts_header).?, 10);
    try std.testing.expect(verify("0123456789abcdef", ts, sent_body, presented));
    // And the receiver's check fails if anything in the body moves.
    try std.testing.expect(!verify("0123456789abcdef", ts, "{\"realm\":\"2\"}", presented));
}

/// One delivery attempt. Returns the HTTP status, or an error if the request
/// never reached a server at all.
///
/// Synchronous and short-lived by design: the caller runs it off the write
/// path, because a relay that accepts a connection and then stops answering
/// would otherwise hold the realm's writer for as long as its own timeout.
/// Nothing here touches the log, the lock or any realm state.
pub fn send(
    allocator: std.mem.Allocator,
    io: Io,
    url: Url,
    secret: []const u8,
    timestamp_ms: i64,
    body: []const u8,
    tls_verify: tls_mod.Verify,
    ca_file: ?[]const u8,
) !u16 {
    var req: std.ArrayList(u8) = .empty;
    defer req.deinit(allocator);
    try buildRequest(allocator, &req, url, secret, timestamp_ms, body);

    const stream = blk: {
        if (url.unix_path) |p| {
            const ua = try net.UnixAddress.init(p);
            break :blk try ua.connect(io);
        }
        if (net.IpAddress.parse(url.host, url.port)) |addr| {
            break :blk try addr.connect(io, .{ .mode = .stream });
        } else |_| {}
        const host = try net.HostName.init(url.host);
        break :blk try host.connect(io, url.port, .{ .mode = .stream });
    };
    var closed = false;
    defer if (!closed) stream.close(io);

    var session: ?*tls_mod.Session = null;
    if (url.tls) {
        session = tls_mod.Session.start(allocator, io, stream, .{
            .host = url.host,
            .verify = tls_verify,
            .ca_file = ca_file,
        }) catch |e| {
            stream.close(io);
            closed = true;
            return e;
        };
    }
    defer if (session) |s| s.close();

    if (session) |s| {
        try s.write(req.items);
    } else {
        var wbuf: [4096]u8 = undefined;
        var w = stream.writer(io, &wbuf);
        try w.interface.writeAll(req.items);
        try w.interface.flush();
    }

    // Only the head is needed. A relay's body is for a human reading a log,
    // and reading it to the end would mean trusting a third party's
    // Content-Length with this process's memory.
    var head: std.ArrayList(u8) = .empty;
    defer head.deinit(allocator);
    while (head.items.len < http.max_head_bytes) {
        if (http.parseResponse(head.items) catch return error.DeliveryRefused) |r| {
            return r.status;
        }
        var chunk: [4096]u8 = undefined;
        const n = if (session) |s|
            s.read(&chunk) catch return error.DeliveryFailed
        else blk: {
            var data: [1][]u8 = .{&chunk};
            break :blk stream.read(io, &data) catch return error.DeliveryFailed;
        };
        if (n == 0) return error.DeliveryFailed;
        try head.appendSlice(allocator, chunk[0..n]);
    }
    return error.DeliveryRefused;
}

test "a webhook is delivered over loopback and its signature checks out at the receiver" {
    const a = std.testing.allocator;
    var threaded: Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const addr = try net.IpAddress.parse("127.0.0.1", 0);
    var listener = try addr.listen(io, .{ .reuse_address = true });
    defer listener.deinit(io);
    const port = listener.socket.address.getPort();

    // A receiver that does exactly what a relay must: read the head, read the
    // declared body, check the signature, answer.
    const Receiver = struct {
        fn run(l: *net.Server, rio: Io, ok: *bool, saw_scope: *bool) void {
            const conn = l.accept(rio) catch return;
            defer conn.close(rio);
            var buf: std.ArrayList(u8) = .empty;
            defer buf.deinit(std.testing.allocator);
            while (true) {
                var chunk: [2048]u8 = undefined;
                var data: [1][]u8 = .{&chunk};
                const n = conn.read(rio, &data) catch break;
                if (n == 0) break;
                buf.appendSlice(std.testing.allocator, chunk[0..n]) catch break;
                const r = (http.parseResponse(buf.items) catch null);
                _ = r;
                if (std.mem.indexOf(u8, buf.items, "\r\n\r\n")) |e| {
                    const head = buf.items[0 .. e + 4];
                    const want = std.fmt.parseInt(
                        usize,
                        http.header(head, "Content-Length") orelse "0",
                        10,
                    ) catch 0;
                    if (buf.items.len >= head.len + want) {
                        const body = buf.items[head.len..][0..want];
                        const ts = std.fmt.parseInt(
                            i64,
                            http.header(head, ts_header) orelse "0",
                            10,
                        ) catch 0;
                        const sig = http.header(head, sig_header) orelse "";
                        ok.* = verify("0123456789abcdef", ts, body, sig);
                        saw_scope.* = std.mem.indexOf(u8, body, "acme.clinic") != null;
                        break;
                    }
                }
            }
            var wbuf: [256]u8 = undefined;
            var w = conn.writer(rio, &wbuf);
            w.interface.writeAll("HTTP/1.1 204 No Content\r\nContent-Length: 0\r\n\r\n") catch {};
            w.interface.flush() catch {};
        }
    };

    var signature_ok = false;
    var carried_scope = false;
    const t = try std.Thread.spawn(.{}, Receiver.run, .{ &listener, io, &signature_ok, &carried_scope });

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(a);
    const ev: Event = .{
        .realm = 0x90016cd5a4742965,
        .scope = "acme.clinic",
        .collection = "patients",
        .doc = "p-001",
        .cursor_from = 1,
        .cursor_to = 4,
        .ops = 4,
        .kinds = (KindSet{}).with(.set).with(.inc),
        .writer = .{ .raw = 3 },
    };
    try ev.appendJson(a, &body);

    var url_buf: [64]u8 = undefined;
    const url_text = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/hook", .{port});
    const status = try send(a, io, try parseUrl(url_text), "0123456789abcdef", 1700, body.items, .system, null);
    t.join();

    try std.testing.expectEqual(@as(u16, 204), status);
    try std.testing.expect(signature_ok);
    try std.testing.expect(carried_scope);
}

// ---------------------------------------------------------------------------
// The target registry — server-local, like creds.json
// ---------------------------------------------------------------------------

/// Every push target for one realm, loaded from and saved to `push.json`.
///
/// Deliberately NOT a CRDT document in the oplog. A webhook secret is an
/// operational credential: replicating it would give every replica of the
/// realm — including a phone in someone's pocket — the power to notify every
/// device in it, and a revoked target would remain in the history for ever
/// with its secret intact. `creds.json` is excluded for the same reason, and
/// this file sits beside it.
pub const Registry = struct {
    allocator: std.mem.Allocator,
    io: Io,
    dir: []const u8,
    entries: std.ArrayList(Target) = .empty,
    /// Owns every string the entries point at, so one free releases all of it.
    arena: std.heap.ArenaAllocator,

    pub fn init(allocator: std.mem.Allocator, io: Io, dir: []const u8) Registry {
        return .{
            .allocator = allocator,
            .io = io,
            .dir = dir,
            .arena = std.heap.ArenaAllocator.init(allocator),
        };
    }

    pub fn deinit(self: *Registry) void {
        self.entries.deinit(self.allocator);
        self.arena.deinit();
    }

    pub fn find(self: *const Registry, id: []const u8) ?*Target {
        for (self.entries.items) |*t| {
            if (std.mem.eql(u8, t.id, id)) return t;
        }
        return null;
    }

    /// Register a target. The URL and secret are validated here rather than at
    /// delivery, because a secret that is too short is an operator's mistake
    /// and should be refused while they are still looking at the terminal.
    pub fn add(self: *Registry, t: Target) Error!void {
        if (t.secret.len < min_secret_len) return error.SecretTooShort;
        _ = try parseUrl(t.url);
        if (self.find(t.id) != null) return error.TargetExists;
        if (self.entries.items.len >= max_targets) return error.TooManyTargets;
        const a = self.arena.allocator();
        var copy = t;
        copy.id = try a.dupe(u8, t.id);
        copy.url = try a.dupe(u8, t.url);
        copy.secret = try a.dupe(u8, t.secret);
        copy.scope = try a.dupe(u8, t.scope);
        try self.entries.append(self.allocator, copy);
    }

    /// Stop delivering, and keep the row.
    ///
    /// Disabled rather than deleted: an operator who removed a target would
    /// lose the delivered/failed counts that explain why they removed it, and
    /// "push stopped working" is a question answered by that history.
    pub fn disable(self: *Registry, id: []const u8) Error!void {
        const t = self.find(id) orelse return error.NoSuchTarget;
        t.disabled = true;
    }

    pub fn load(self: *Registry) !void {
        const path = try std.fs.path.join(self.allocator, &.{ self.dir, targets_file });
        defer self.allocator.free(path);
        const raw = Dir.cwd().readFileAlloc(self.io, path, self.allocator, .limited(1 << 20)) catch {
            // No file is the normal state of a realm that pushes nothing.
            return;
        };
        defer self.allocator.free(raw);

        var parse_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer parse_arena.deinit();
        const parsed = std.json.parseFromSliceLeaky(
            std.json.Value,
            parse_arena.allocator(),
            raw,
            .{},
        ) catch return;
        const obj = switch (parsed) {
            .object => |o| o,
            else => return,
        };
        var it = obj.iterator();
        while (it.next()) |kv| {
            const row = switch (kv.value_ptr.*) {
                .object => |o| o,
                else => continue,
            };
            const url = jsonString(row, "url") orelse continue;
            const secret = jsonString(row, "secret") orelse continue;
            var t: Target = .{
                .id = kv.key_ptr.*,
                .url = url,
                .secret = secret,
                .scope = jsonString(row, "scope") orelse "",
                .disabled = jsonBoolField(row, "disabled", false),
                .debounce_ms = @intCast(jsonIntField(row, "debounce_ms", 1000)),
                .delivered = @intCast(jsonIntField(row, "delivered", 0)),
                .failed = @intCast(jsonIntField(row, "failed", 0)),
                .last_status = @intCast(jsonIntField(row, "last_status", 0)),
                .last_attempt_ms = jsonIntField(row, "last_attempt_ms", 0),
            };
            if (jsonString(row, "device")) |d| {
                t.device = DeviceId.parse(d) catch null;
            }
            // A row that fails validation is skipped, not fatal: a realm must
            // still serve when one target has been hand-edited into nonsense.
            self.add(t) catch continue;
        }
    }

    pub fn save(self: *Registry) !void {
        const a = self.allocator;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(a);

        try out.appendSlice(a, "{\n");
        for (self.entries.items, 0..) |t, i| {
            try out.appendSlice(a, "  ");
            try appendJsonString(a, &out, t.id);
            try out.appendSlice(a, ": {\"url\": ");
            try appendJsonString(a, &out, t.url);
            try out.appendSlice(a, ", \"secret\": ");
            try appendJsonString(a, &out, t.secret);
            try out.appendSlice(a, ", \"scope\": ");
            try appendJsonString(a, &out, t.scope);
            try out.appendSlice(a, ", \"device\": ");
            if (t.device) |d| {
                var hex: [16]u8 = undefined;
                try appendJsonString(a, &out, d.text(&hex));
            } else {
                try out.appendSlice(a, "null");
            }
            try out.print(a, ", \"debounce_ms\": {d}, \"disabled\": {s}", .{
                t.debounce_ms,
                if (t.disabled) "true" else "false",
            });
            try out.print(
                a,
                ", \"delivered\": {d}, \"failed\": {d}, \"last_status\": {d}, \"last_attempt_ms\": {d}}}",
                .{ t.delivered, t.failed, t.last_status, t.last_attempt_ms },
            );
            if (i + 1 < self.entries.items.len) try out.appendSlice(a, ",");
            try out.appendSlice(a, "\n");
        }
        try out.appendSlice(a, "}\n");
        try store_mod.writeFileAtomicIn(a, self.io, self.dir, targets_file, out.items);
    }
};

fn jsonString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

fn jsonBoolField(obj: std.json.ObjectMap, key: []const u8, dflt: bool) bool {
    const v = obj.get(key) orelse return dflt;
    return switch (v) {
        .bool => |b| b,
        else => dflt,
    };
}

fn jsonIntField(obj: std.json.ObjectMap, key: []const u8, dflt: i64) i64 {
    const v = obj.get(key) orelse return dflt;
    return switch (v) {
        .integer => |n| n,
        else => dflt,
    };
}

const TempDir = struct {
    io: Io,
    path: []const u8,
    allocator: std.mem.Allocator,

    fn create(allocator: std.mem.Allocator, io: Io, tag: []const u8) !TempDir {
        var seed: [8]u8 = undefined;
        io.random(&seed);
        const path = try std.fmt.allocPrint(allocator, "/tmp/hkm-notify-test-{s}-{x}", .{
            tag, std.mem.readInt(u64, &seed, .little),
        });
        try Dir.cwd().createDirPath(io, path);
        return .{ .io = io, .path = path, .allocator = allocator };
    }

    fn deinit(self: *TempDir) void {
        var d = Dir.cwd().openDir(self.io, self.path, .{ .iterate = true }) catch {
            self.allocator.free(self.path);
            return;
        };
        var it = d.iterate();
        while (it.next(self.io) catch null) |e| {
            d.deleteFile(self.io, e.name) catch {};
        }
        d.close(self.io);
        Dir.cwd().deleteDir(self.io, self.path) catch {};
        self.allocator.free(self.path);
    }
};

test "a target round-trips through push.json with its counters" {
    const a = std.testing.allocator;
    var threaded: Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = try TempDir.create(a, io, "registry");
    defer tmp.deinit();

    {
        var r = Registry.init(a, io, tmp.path);
        defer r.deinit();
        try r.add(.{
            .id = "relay",
            .url = "https://relay.example.com/hook",
            .secret = "0123456789abcdef",
            .scope = "acme.clinic",
            .device = .{ .raw = 0x18eab3d291309a74 },
            .debounce_ms = 2500,
        });
        r.find("relay").?.delivered = 9;
        r.find("relay").?.last_status = 204;
        try r.save();
    }

    var r = Registry.init(a, io, tmp.path);
    defer r.deinit();
    try r.load();
    const t = r.find("relay").?;
    try std.testing.expectEqualStrings("https://relay.example.com/hook", t.url);
    try std.testing.expectEqualStrings("acme.clinic", t.scope);
    try std.testing.expectEqual(@as(u64, 0x18eab3d291309a74), t.device.?.raw);
    try std.testing.expectEqual(@as(u32, 2500), t.debounce_ms);
    try std.testing.expectEqual(@as(u64, 9), t.delivered);
    try std.testing.expectEqual(@as(u16, 204), t.last_status);
}

test "a short secret and an unspeakable url are refused when the operator adds them" {
    const a = std.testing.allocator;
    var threaded: Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var r = Registry.init(a, io, "/nonexistent");
    defer r.deinit();

    try std.testing.expectError(error.SecretTooShort, r.add(.{
        .id = "a",
        .url = "https://r/h",
        .secret = "short",
    }));
    try std.testing.expectError(error.UnsupportedUrl, r.add(.{
        .id = "a",
        .url = "ftp://r/h",
        .secret = "0123456789abcdef",
    }));
    try r.add(.{ .id = "a", .url = "https://r/h", .secret = "0123456789abcdef" });
    try std.testing.expectError(error.TargetExists, r.add(.{
        .id = "a",
        .url = "https://r/h",
        .secret = "0123456789abcdef",
    }));
}

test "a revoked target keeps its history instead of vanishing" {
    const a = std.testing.allocator;
    var threaded: Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var r = Registry.init(a, io, "/nonexistent");
    defer r.deinit();
    try r.add(.{ .id = "a", .url = "https://r/h", .secret = "0123456789abcdef" });
    r.find("a").?.failed = 17;
    try r.disable("a");
    try std.testing.expect(r.find("a").?.disabled);
    try std.testing.expectEqual(@as(u64, 17), r.find("a").?.failed);
    try std.testing.expectError(error.NoSuchTarget, r.disable("b"));
}

test "a hand-edited push.json with one broken row still serves the others" {
    const a = std.testing.allocator;
    var threaded: Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var tmp = try TempDir.create(a, io, "broken");
    defer tmp.deinit();

    try store_mod.writeFileAtomicIn(a, io, tmp.path, targets_file,
        \\{
        \\  "good": {"url": "https://r/h", "secret": "0123456789abcdef"},
        \\  "nosecret": {"url": "https://r/h"},
        \\  "shortsecret": {"url": "https://r/h", "secret": "x"},
        \\  "badurl": {"url": "ftp://r/h", "secret": "0123456789abcdef"}
        \\}
    );
    var r = Registry.init(a, io, tmp.path);
    defer r.deinit();
    try r.load();
    try std.testing.expect(r.find("good") != null);
    try std.testing.expect(r.find("nosecret") == null);
    try std.testing.expect(r.find("shortsecret") == null);
    try std.testing.expect(r.find("badurl") == null);
}
