//! The wire protocol: one JSON object per line.
//!
//! WHY JSON AND NOT THE BINARY FORMAT
//! ----------------------------------
//! The log's format is binary because it is written a billion times and read
//! by one program. The protocol is JSON because it is read by every program
//! anyone will ever point at it — a PHP kernel plugin, a React Native app, a
//! browser over a WebSocket, `curl`, a developer with `nc` and a bad feeling
//! about a sync bug. A sync protocol nobody can read by eye is a sync protocol
//! nobody can debug at 2am, and the engine's whole claim is that its history
//! can be inspected.
//!
//! The framing is a newline, not a length prefix, for the same reason: a line
//! is something a human and a shell can both produce. Ops are capped
//! (`op.max_value_len`) and lines are capped (`max_line_len`), so an unbounded
//! line cannot be used to exhaust a server's memory.
//!
//! TYPED VALUES
//! ------------
//! Every value carries `vt`, its type tag, beside `value`. JSON cannot tell an
//! integer from a float that happens to be round, and a sync engine that
//! guesses turns `1.0` into `1` on the first round trip and then disagrees with
//! the device that wrote it. `bytes` travels as base64 under its own tag, so
//! binary is never mistaken for text.

const std = @import("std");
const op_mod = @import("op.zig");
const value_mod = @import("value.zig");
const ids = @import("ids.zig");

const Op = op_mod.Op;
const Value = value_mod.Value;
const DeviceId = ids.DeviceId;

pub const protocol_version: u32 = 1;

/// Longest line accepted or produced. One op with a maximum-size value plus
/// its envelope fits in well under 1.5 MiB; a push of many ops is split across
/// messages by the sender.
pub const max_line_len: usize = 8 << 20;

/// Most ops one `push` or `batch` may carry. A device with a long offline
/// history pushes in chunks, which also gives it a resumption point: a push
/// that fails is one chunk to retry, not a day of work.
pub const max_batch = 1000;

pub const ParseError = error{
    NotJson,
    NotAnObject,
    UnknownMessage,
    MissingField,
    BadField,
    BatchTooLarge,
} || std.mem.Allocator.Error || ids.DeviceId.ParseError;

// ─────────────────────────── values and ops ───────────────────────────

fn tagName(t: value_mod.Tag) []const u8 {
    return switch (t) {
        .null => "null",
        .bool => "bool",
        .int => "int",
        .float => "float",
        .string => "str",
        .bytes => "bytes",
        .json => "json",
    };
}

fn tagFromName(name: []const u8) ?value_mod.Tag {
    const pairs = .{
        .{ "null", value_mod.Tag.null },
        .{ "bool", value_mod.Tag.bool },
        .{ "int", value_mod.Tag.int },
        .{ "float", value_mod.Tag.float },
        .{ "str", value_mod.Tag.string },
        .{ "bytes", value_mod.Tag.bytes },
        .{ "json", value_mod.Tag.json },
    };
    inline for (pairs) |p| if (std.mem.eql(u8, name, p[0])) return p[1];
    return null;
}

/// A value as it travels on the wire.
///
/// Identical to the document rendering except for `bytes`, which goes out as a
/// bare base64 string rather than the `{"$b64":…}` wrapper. The wrapper exists
/// so a RENDERED document cannot pass binary off as text; here `vt` already
/// says `bytes`, so the wrapper would be a second, redundant type tag — and a
/// redundant tag is a tag that can disagree with the first one.
fn appendWireValue(a: std.mem.Allocator, out: *std.ArrayList(u8), v: Value) !void {
    switch (v) {
        .bytes => |b| {
            const enc = std.base64.standard.Encoder;
            const dest = try a.alloc(u8, enc.calcSize(b.len));
            defer a.free(dest);
            try value_mod.appendJsonString(a, out, enc.encode(dest, b));
        },
        else => try v.appendJson(a, out),
    }
}

pub fn appendOpJson(a: std.mem.Allocator, out: *std.ArrayList(u8), o: Op) !void {
    var hex: [16]u8 = undefined;
    try out.print(a, "{{\"device\":\"{s}\",\"seq\":{d},\"wall\":{d},\"ctr\":{d},\"kind\":\"{s}\",\"log\":{d}", .{
        o.device.text(&hex), o.dev_seq, o.hlc.wall, o.hlc.counter, o.kind.name(), o.seq,
    });
    try out.appendSlice(a, ",\"partition\":");
    try value_mod.appendJsonString(a, out, o.partition);
    try out.appendSlice(a, ",\"collection\":");
    try value_mod.appendJsonString(a, out, o.collection);
    try out.appendSlice(a, ",\"doc\":");
    try value_mod.appendJsonString(a, out, o.doc);
    try out.appendSlice(a, ",\"path\":");
    try value_mod.appendJsonString(a, out, o.path);
    try out.print(a, ",\"vt\":\"{s}\",\"value\":", .{tagName(o.value.tag())});
    try appendWireValue(a, out, o.value);
    try out.append(a, '}');
}

/// Decode one op. Strings are duplicated into `arena`; the op is NOT validated
/// here — the store validates on the way into the log, which is the only place
/// a rejection can be reported with the whole batch's context.
pub fn parseOp(arena: std.mem.Allocator, v: std.json.Value) ParseError!Op {
    const obj = switch (v) {
        .object => |o| o,
        else => return error.NotAnObject,
    };

    const device = try DeviceId.parse(try strField(obj, "device"));
    const kind = op_mod.Kind.parse(try strField(obj, "kind")) orelse return error.BadField;

    const vt = tagFromName(strField(obj, "vt") catch "null") orelse return error.BadField;
    const raw_value = obj.get("value") orelse std.json.Value{ .null = {} };
    const value: Value = switch (vt) {
        .null => .null,
        .bool => switch (raw_value) {
            .bool => |b| .{ .bool = b },
            else => return error.BadField,
        },
        .int => switch (raw_value) {
            .integer => |i| .{ .int = i },
            // A float that arrived under an int tag is a bug on the sender, and
            // silently truncating it would corrupt a counter.
            else => return error.BadField,
        },
        .float => switch (raw_value) {
            .float => |f| .{ .float = f },
            .integer => |i| .{ .float = @floatFromInt(i) },
            else => return error.BadField,
        },
        .string => switch (raw_value) {
            .string => |s| .{ .string = try arena.dupe(u8, s) },
            else => return error.BadField,
        },
        // Accepts the bare base64 string this protocol emits AND the
        // `{"$b64":…}` object a rendered document carries, so a value copied
        // out of `hkm sync get` can be pasted straight into a push.
        .bytes => blk: {
            const text = switch (raw_value) {
                .string => |s| s,
                .object => |o| switch (o.get("$b64") orelse return error.BadField) {
                    .string => |s| s,
                    else => return error.BadField,
                },
                else => return error.BadField,
            };
            const dec = std.base64.standard.Decoder;
            const n = dec.calcSizeForSlice(text) catch return error.BadField;
            const buf = try arena.alloc(u8, n);
            dec.decode(buf, text) catch return error.BadField;
            break :blk .{ .bytes = buf };
        },
        .json => blk: {
            // Re-canonicalised rather than taken verbatim: the stored bytes of
            // a json leaf are compared for equality, so two senders spelling
            // the same object differently must produce the same leaf.
            var buf: std.ArrayList(u8) = .empty;
            try value_mod.appendCanonical(arena, &buf, raw_value);
            break :blk .{ .json = try buf.toOwnedSlice(arena) };
        },
    };

    return .{
        .device = device,
        .dev_seq = try u64Field(obj, "seq"),
        .hlc = .{
            .wall = try u64Field(obj, "wall"),
            .counter = try u32Or(obj, "ctr", 0),
        },
        .kind = kind,
        .partition = try arena.dupe(u8, strOr(obj, "partition", "")),
        .collection = try arena.dupe(u8, try strField(obj, "collection")),
        .doc = try arena.dupe(u8, try strField(obj, "doc")),
        .path = try arena.dupe(u8, strOr(obj, "path", "")),
        .value = value,
        // The sender's own log position, carried through as INFORMATION — it
        // is what a puller advances its cursor to, so it cannot be discarded
        // here. It is not authority: `Store.applyRemote` zeroes it before the
        // op reaches the log, because a sequence number is local to the
        // replica that issued it and a device must not get to say where in our
        // history its op appears.
        .seq = try u64Or(obj, "log", 0),
    };
}

// ─────────────────────────── client messages ───────────────────────────

pub const Hello = struct {
    /// Realm id as 16 hex digits; empty to accept whatever the server serves.
    realm: []const u8 = "",
    device: DeviceId,
    name: []const u8 = "",
    token: []const u8 = "",
    proto: u32 = protocol_version,
};

pub const Push = struct { ops: []const Op };

pub const Pull = struct {
    since: u64 = 0,
    limit: usize = 500,
    partition: []const u8 = "",
    collection: []const u8 = "",
    /// Hold the request open for up to this long if there is nothing new.
    ///
    /// This is the live channel: a device keeps one pull outstanding and the
    /// server answers the moment a write lands, so a change reaches it in
    /// milliseconds without a second socket, a fan-out registry or a
    /// per-connection writer task. A long poll is also the only shape that
    /// survives every proxy between a phone in Kampala and a server.
    wait_ms: u64 = 0,
    /// Leave out the asking device's own ops — it already has them.
    exclude_self: bool = true,
    /// Match every scope BENEATH `partition` too.
    ///
    /// One subscription for a whole project, so a device does not have to
    /// enumerate rooms — and so a room created while it was offline arrives on
    /// its next pull instead of being invisible until someone notices.
    deep: bool = false,
};

/// Declare which rooms this connection is live in.
///
/// Purely a statement about presence and interest: it does not widen what the
/// connection may reach (the token and the directory decide that) and it does
/// not replace `pull`, which is still how records move. It is what makes
/// `who` answerable, and it is how a client learns whether a room is busy
/// enough to be worth holding a WebSocket open for.
pub const Join = struct {
    rooms: []const []const u8,
};

/// Who else is here.
pub const Who = struct {
    scope: []const u8 = "",
    deep: bool = true,
};

/// Read the log as a durable stream, at a named group's own pace.
///
/// `consume` differs from `pull` in who owns the position. A pull is a
/// replica catching up and the position belongs to the device. A consume is a
/// pipeline reading the realm and the position belongs to the GROUP, is stored
/// in the realm, and holds compaction back until the group commits past it.
pub const Consume = struct {
    group: []const u8,
    /// Start here instead of the group's committed offset. Negative is not
    /// expressible; zero means "from the group's own position".
    from: u64 = 0,
    /// Read from the group's committed offset rather than `from`.
    resume_committed: bool = true,
    limit: usize = 500,
    wait_ms: u64 = 0,
    partition: []const u8 = "",
    deep: bool = true,
    collection: []const u8 = "",
};

pub const Commit = struct {
    group: []const u8,
    offset: u64,
};

pub const Ack = struct { cursor: u64 };

/// A request for one materialised document.
///
/// `partition` is part of the document's IDENTITY, not a filter on the answer.
/// Without it, `doc` read across every partition at once: a device scoped to
/// one tenant could name another tenant's document and get it, and two
/// partitions holding the same `collection/doc` were folded into each other,
/// so the value returned was a mixture of both. Empty means the realm's
/// default partition — the same meaning it has on an op.
pub const DocReq = struct {
    partition: []const u8 = "",
    collection: []const u8,
    doc: []const u8,
};

pub const ClientMessage = union(enum) {
    hello: Hello,
    push: Push,
    pull: Pull,
    ack: Ack,
    doc: DocReq,
    join: Join,
    who: Who,
    consume: Consume,
    commit: Commit,
    ping: void,
};

/// Rooms one connection may declare at once. A join list is held per
/// connection and walked on every presence answer, so it is bounded for the
/// same reason every other list in this protocol is.
pub const max_rooms: usize = 32;

pub fn parseClient(arena: std.mem.Allocator, line: []const u8) ParseError!ClientMessage {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch
        return error.NotJson;
    const obj = switch (parsed) {
        .object => |o| o,
        else => return error.NotAnObject,
    };
    const t = try strField(obj, "t");

    if (std.mem.eql(u8, t, "hello")) {
        return .{ .hello = .{
            .realm = try arena.dupe(u8, strOr(obj, "realm", "")),
            .device = try DeviceId.parse(try strField(obj, "device")),
            .name = try arena.dupe(u8, strOr(obj, "name", "")),
            .token = try arena.dupe(u8, strOr(obj, "token", "")),
            .proto = try u32Or(obj, "proto", protocol_version),
        } };
    }
    if (std.mem.eql(u8, t, "push")) {
        const arr = switch (obj.get("ops") orelse return error.MissingField) {
            .array => |x| x,
            else => return error.BadField,
        };
        if (arr.items.len > max_batch) return error.BatchTooLarge;
        const ops = try arena.alloc(Op, arr.items.len);
        for (arr.items, 0..) |item, i| ops[i] = try parseOp(arena, item);
        return .{ .push = .{ .ops = ops } };
    }
    if (std.mem.eql(u8, t, "pull")) {
        const limit = intOr(obj, "limit", 500);
        return .{ .pull = .{
            .since = try u64Or(obj, "since", 0),
            // Clamped rather than rejected: a client asking for a million ops
            // gets a page and a cursor, which is what it needed anyway.
            .limit = @intCast(std.math.clamp(limit, 1, max_batch)),
            .partition = try arena.dupe(u8, strOr(obj, "partition", "")),
            .collection = try arena.dupe(u8, strOr(obj, "collection", "")),
            .wait_ms = try u64Or(obj, "wait_ms", 0),
            .exclude_self = boolOr(obj, "exclude_self", true),
            .deep = boolOr(obj, "deep", false),
        } };
    }
    if (std.mem.eql(u8, t, "join")) {
        const arr = switch (obj.get("rooms") orelse return error.MissingField) {
            .array => |x| x,
            else => return error.BadField,
        };
        if (arr.items.len > max_rooms) return error.BatchTooLarge;
        const rooms = try arena.alloc([]const u8, arr.items.len);
        for (arr.items, 0..) |item, i| rooms[i] = switch (item) {
            .string => |x| try arena.dupe(u8, x),
            else => return error.BadField,
        };
        return .{ .join = .{ .rooms = rooms } };
    }
    if (std.mem.eql(u8, t, "who")) {
        return .{ .who = .{
            .scope = try arena.dupe(u8, strOr(obj, "scope", "")),
            .deep = boolOr(obj, "deep", true),
        } };
    }
    if (std.mem.eql(u8, t, "consume")) {
        const limit = intOr(obj, "limit", 500);
        const has_from = obj.get("from") != null;
        return .{ .consume = .{
            .group = try arena.dupe(u8, try strField(obj, "group")),
            .from = try u64Or(obj, "from", 0),
            // An explicit `from` is an explicit replay request; without one
            // the group resumes where it committed, which is what a restarted
            // worker needs by default.
            .resume_committed = boolOr(obj, "resume_committed", !has_from),
            .limit = @intCast(std.math.clamp(limit, 1, max_batch)),
            .wait_ms = try u64Or(obj, "wait_ms", 0),
            .partition = try arena.dupe(u8, strOr(obj, "partition", "")),
            .deep = boolOr(obj, "deep", true),
            .collection = try arena.dupe(u8, strOr(obj, "collection", "")),
        } };
    }
    if (std.mem.eql(u8, t, "commit")) {
        return .{ .commit = .{
            .group = try arena.dupe(u8, try strField(obj, "group")),
            .offset = try u64Field(obj, "offset"),
        } };
    }
    if (std.mem.eql(u8, t, "ack")) {
        return .{ .ack = .{ .cursor = try u64Field(obj, "cursor") } };
    }
    if (std.mem.eql(u8, t, "doc")) {
        return .{ .doc = .{
            .partition = try arena.dupe(u8, strOr(obj, "partition", "")),
            .collection = try arena.dupe(u8, try strField(obj, "collection")),
            .doc = try arena.dupe(u8, try strField(obj, "doc")),
        } };
    }
    if (std.mem.eql(u8, t, "ping")) return .{ .ping = {} };

    return error.UnknownMessage;
}

// ─────────────────────────── server messages ───────────────────────────

pub fn writeHello(a: std.mem.Allocator, out: *std.ArrayList(u8), h: Hello) !void {
    var hex: [16]u8 = undefined;
    try out.print(a, "{{\"t\":\"hello\",\"proto\":{d},\"device\":\"{s}\",\"realm\":", .{
        h.proto, h.device.text(&hex),
    });
    try value_mod.appendJsonString(a, out, h.realm);
    try out.appendSlice(a, ",\"name\":");
    try value_mod.appendJsonString(a, out, h.name);
    try out.appendSlice(a, ",\"token\":");
    try value_mod.appendJsonString(a, out, h.token);
    try out.appendSlice(a, "}\n");
}

/// What the server tells a client it can do.
///
/// A client that has just reconnected has a decision to make — reconcile over
/// HTTP, or hold a WebSocket open — and it should not have to make it by
/// probing. `transports` says which doors exist, `online` says how many
/// devices are currently connected, and `features` names the optional halves
/// of the protocol this build serves. A client that understands none of them
/// ignores all of them and behaves exactly as before.
pub const Capabilities = struct {
    /// Comma-free list: "line", "ws", "http".
    transports: []const []const u8 = &.{"line"},
    /// Devices connected right now, across the whole realm.
    online: usize = 0,
    /// Names from `feature_*` below.
    features: []const []const u8 = &.{},
};

pub const feature_rooms = "rooms";
pub const feature_presence = "presence";
pub const feature_consumer_groups = "consumer-groups";
pub const feature_deep_subscriptions = "deep-subscriptions";
pub const feature_membership = "membership";

pub fn writeWelcome(
    a: std.mem.Allocator,
    out: *std.ArrayList(u8),
    realm_id: u64,
    realm_name: []const u8,
    server_device: DeviceId,
    cursor: u64,
    your_cursor: u64,
    caps: Capabilities,
) !void {
    var hex: [16]u8 = undefined;
    try out.print(a, "{{\"t\":\"welcome\",\"proto\":{d},\"realm\":\"{x:0>16}\",\"server_device\":\"{s}\",\"cursor\":{d},\"your_cursor\":{d},\"online\":{d},\"realm_name\":", .{
        protocol_version, realm_id, server_device.text(&hex), cursor, your_cursor, caps.online,
    });
    try value_mod.appendJsonString(a, out, realm_name);
    try out.appendSlice(a, ",\"transports\":");
    try appendStringArray(a, out, caps.transports);
    try out.appendSlice(a, ",\"features\":");
    try appendStringArray(a, out, caps.features);
    try out.appendSlice(a, "}\n");
}

fn appendStringArray(a: std.mem.Allocator, out: *std.ArrayList(u8), items: []const []const u8) !void {
    try out.append(a, '[');
    for (items, 0..) |item, i| {
        if (i != 0) try out.append(a, ',');
        try value_mod.appendJsonString(a, out, item);
    }
    try out.append(a, ']');
}

pub fn writeJoined(
    a: std.mem.Allocator,
    out: *std.ArrayList(u8),
    rooms: []const []const u8,
    online: usize,
) !void {
    try out.appendSlice(a, "{\"t\":\"joined\",\"rooms\":");
    try appendStringArray(a, out, rooms);
    try out.print(a, ",\"online\":{d}}}\n", .{online});
}

/// One connected device, as `who` reports it.
pub const PresenceEntry = struct {
    device: DeviceId,
    name: []const u8 = "",
    /// The rooms it declared with `join`. Empty means it joined none and is
    /// simply connected.
    rooms: []const []const u8 = &.{},
    /// "line", "ws" or "http" — which door it came in through. An operator
    /// chasing "why is this device slow" wants this before anything else.
    transport: []const u8 = "line",
    /// Milliseconds since the connection was authenticated.
    connected_ms: u64 = 0,
};

pub fn writeWho(
    a: std.mem.Allocator,
    out: *std.ArrayList(u8),
    entries: []const PresenceEntry,
) !void {
    try out.print(a, "{{\"t\":\"who\",\"online\":{d},\"devices\":[", .{entries.len});
    for (entries, 0..) |e, i| {
        if (i != 0) try out.append(a, ',');
        var hex: [16]u8 = undefined;
        try out.print(a, "{{\"device\":\"{s}\",\"transport\":", .{e.device.text(&hex)});
        try value_mod.appendJsonString(a, out, e.transport);
        try out.appendSlice(a, ",\"name\":");
        try value_mod.appendJsonString(a, out, e.name);
        try out.print(a, ",\"connected_ms\":{d},\"rooms\":", .{e.connected_ms});
        try appendStringArray(a, out, e.rooms);
        try out.append(a, '}');
    }
    try out.appendSlice(a, "]}\n");
}

/// A page of the durable stream for one consumer group.
///
/// `committed` is what the server has STORED for the group, not what this page
/// contains: a reader that crashes before committing comes back to the same
/// records, which is at-least-once delivery, and the op id makes applying them
/// twice harmless.
pub fn writeRecords(
    a: std.mem.Allocator,
    out: *std.ArrayList(u8),
    group: []const u8,
    ops: []const Op,
    next_offset: u64,
    committed: u64,
    lag: u64,
    more: bool,
) !void {
    try out.appendSlice(a, "{\"t\":\"records\",\"group\":");
    try value_mod.appendJsonString(a, out, group);
    try out.print(a, ",\"next_offset\":{d},\"committed\":{d},\"lag\":{d},\"more\":{s},\"ops\":[", .{
        next_offset, committed, lag, if (more) "true" else "false",
    });
    for (ops, 0..) |o, i| {
        if (i != 0) try out.append(a, ',');
        try appendOpJson(a, out, o);
    }
    try out.appendSlice(a, "]}\n");
}

pub fn writeCommitted(
    a: std.mem.Allocator,
    out: *std.ArrayList(u8),
    group: []const u8,
    offset: u64,
    lag: u64,
) !void {
    try out.appendSlice(a, "{\"t\":\"committed\",\"group\":");
    try value_mod.appendJsonString(a, out, group);
    try out.print(a, ",\"offset\":{d},\"lag\":{d}}}\n", .{ offset, lag });
}

pub fn writePushed(
    a: std.mem.Allocator,
    out: *std.ArrayList(u8),
    accepted: usize,
    duplicates: usize,
    rejected: usize,
    cursor: u64,
    first_error: ?[]const u8,
) !void {
    try out.print(a, "{{\"t\":\"pushed\",\"accepted\":{d},\"duplicates\":{d},\"rejected\":{d},\"cursor\":{d},\"error\":", .{
        accepted, duplicates, rejected, cursor,
    });
    if (first_error) |e| {
        try value_mod.appendJsonString(a, out, e);
    } else {
        try out.appendSlice(a, "null");
    }
    try out.appendSlice(a, "}\n");
}

pub fn writeBatch(
    a: std.mem.Allocator,
    out: *std.ArrayList(u8),
    ops: []const Op,
    cursor: u64,
    more: bool,
) !void {
    try out.print(a, "{{\"t\":\"batch\",\"cursor\":{d},\"more\":{s},\"ops\":[", .{
        cursor, if (more) "true" else "false",
    });
    for (ops, 0..) |o, i| {
        if (i != 0) try out.append(a, ',');
        try appendOpJson(a, out, o);
    }
    try out.appendSlice(a, "]}\n");
}

pub fn writeAcked(a: std.mem.Allocator, out: *std.ArrayList(u8), cursor: u64) !void {
    try out.print(a, "{{\"t\":\"acked\",\"cursor\":{d}}}\n", .{cursor});
}

pub fn writeDoc(
    a: std.mem.Allocator,
    out: *std.ArrayList(u8),
    partition: []const u8,
    collection: []const u8,
    doc: []const u8,
    json: ?[]const u8,
) !void {
    try out.appendSlice(a, "{\"t\":\"docval\",\"partition\":");
    try value_mod.appendJsonString(a, out, partition);
    try out.appendSlice(a, ",\"collection\":");
    try value_mod.appendJsonString(a, out, collection);
    try out.appendSlice(a, ",\"doc\":");
    try value_mod.appendJsonString(a, out, doc);
    try out.appendSlice(a, ",\"value\":");
    try out.appendSlice(a, json orelse "null");
    try out.appendSlice(a, "}\n");
}

pub fn writePong(a: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
    try out.appendSlice(a, "{\"t\":\"pong\"}\n");
}

/// An error the peer can act on: a short stable `code` and a human `message`.
pub fn writeError(
    a: std.mem.Allocator,
    out: *std.ArrayList(u8),
    code: []const u8,
    message: []const u8,
) !void {
    try out.appendSlice(a, "{\"t\":\"error\",\"code\":");
    try value_mod.appendJsonString(a, out, code);
    try out.appendSlice(a, ",\"message\":");
    try value_mod.appendJsonString(a, out, message);
    try out.appendSlice(a, "}\n");
}

// ─────────────────────────── field helpers ───────────────────────────

fn strField(obj: std.json.ObjectMap, key: []const u8) ParseError![]const u8 {
    return switch (obj.get(key) orelse return error.MissingField) {
        .string => |s| s,
        else => error.BadField,
    };
}

fn strOr(obj: std.json.ObjectMap, key: []const u8, dflt: []const u8) []const u8 {
    return switch (obj.get(key) orelse return dflt) {
        .string => |s| s,
        else => dflt,
    };
}

fn intOr(obj: std.json.ObjectMap, key: []const u8, dflt: i64) i64 {
    return switch (obj.get(key) orelse return dflt) {
        .integer => |i| i,
        else => dflt,
    };
}

fn boolOr(obj: std.json.ObjectMap, key: []const u8, dflt: bool) bool {
    return switch (obj.get(key) orelse return dflt) {
        .bool => |b| b,
        else => dflt,
    };
}

/// A u32 field, RANGE-CHECKED.
///
/// `@intCast` of a JSON integer is a panic when the value does not fit, and a
/// panic in a message parser is a remote kill switch: `{"ctr":-1}` — or any
/// value above 2^32-1 — ended the whole server process, before the connection
/// had even authenticated. Every u32 read off the wire goes through here.
fn u32Or(obj: std.json.ObjectMap, key: []const u8, dflt: u32) ParseError!u32 {
    const v = switch (obj.get(key) orelse return dflt) {
        .integer => |i| i,
        else => return error.BadField,
    };
    if (v < 0 or v > std.math.maxInt(u32)) return error.BadField;
    return @intCast(v);
}

fn u64Field(obj: std.json.ObjectMap, key: []const u8) ParseError!u64 {
    const v = switch (obj.get(key) orelse return error.MissingField) {
        .integer => |i| i,
        else => return error.BadField,
    };
    if (v < 0) return error.BadField;
    return @intCast(v);
}

fn u64Or(obj: std.json.ObjectMap, key: []const u8, dflt: u64) ParseError!u64 {
    if (obj.get(key) == null) return dflt;
    return u64Field(obj, key);
}

// ───────────────────────────── tests ─────────────────────────────

const testing = std.testing;

fn roundTrip(a: std.mem.Allocator, o: Op) !Op {
    var out: std.ArrayList(u8) = .empty;
    try appendOpJson(a, &out, o);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, out.items, .{});
    return parseOp(a, parsed);
}

test "every value type survives the JSON round trip with its type intact" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const values = [_]Value{
        .null,
        .{ .bool = true },
        .{ .int = -42 },
        // The case a tagless protocol gets wrong: a float that looks integral.
        .{ .float = 1.0 },
        .{ .float = 0.125 },
        .{ .string = "Ada \"the\" Lovelace\n" },
        .{ .bytes = &[_]u8{ 0, 1, 2, 0xff } },
        .{ .json = "{\"a\":[1,2]}" },
    };

    for (values) |v| {
        const o: Op = .{
            .device = .{ .raw = 0xfeedface12345678 },
            .dev_seq = 9,
            .hlc = .{ .wall = 1764950400000, .counter = 2 },
            .kind = if (v == .null) .del else .set,
            .partition = "tenant:1",
            .collection = "c",
            .doc = "d",
            .path = "a.b",
            .value = v,
        };
        const back = try roundTrip(a, o);
        try testing.expect(o.sameOp(back));
        try testing.expectEqual(o.kind, back.kind);
        try testing.expect(o.hlc.eql(back.hlc));
        try testing.expectEqualStrings(o.partition, back.partition);
        try testing.expectEqualStrings(o.path, back.path);
        try testing.expectEqual(v.tag(), back.value.tag());
        try testing.expect(v.eql(back.value));
    }
}

test "a remote log position survives the parse (the store is what ignores it)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var o: Op = .{
        .device = .{ .raw = 1 },
        .dev_seq = 1,
        .hlc = .{ .wall = 1, .counter = 0 },
        .kind = .set,
        .collection = "c",
        .doc = "d",
        .path = "f",
        .value = .{ .int = 1 },
        .seq = 999,
    };
    const back = try roundTrip(a, o);
    // Carried, because a puller needs it to advance its cursor...
    try testing.expectEqual(@as(u64, 999), back.seq);
    o.seq = 0;
    // ...and absent, it is simply zero rather than a parse failure.
    const without = try roundTrip(a, o);
    try testing.expectEqual(@as(u64, 0), without.seq);
}

test "json leaves are canonicalised on the way in" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const line =
        "{\"device\":\"0000000000000001\",\"seq\":1,\"wall\":1,\"ctr\":0,\"kind\":\"set\"," ++
        "\"collection\":\"c\",\"doc\":\"d\",\"path\":\"f\",\"vt\":\"json\",\"value\":{\"b\":1,\"a\":2}}";
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{});
    const o = try parseOp(a, parsed);
    try testing.expectEqualStrings("{\"a\":2,\"b\":1}", o.value.json);
}

test "a float under an int tag is refused rather than truncated" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const line =
        "{\"device\":\"0000000000000001\",\"seq\":1,\"wall\":1,\"kind\":\"inc\"," ++
        "\"collection\":\"c\",\"doc\":\"d\",\"path\":\"f\",\"vt\":\"int\",\"value\":1.5}";
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{});
    try testing.expectError(error.BadField, parseOp(a, parsed));
}

test "client messages parse" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const hello = try parseClient(a, "{\"t\":\"hello\",\"device\":\"00000000000000ff\",\"name\":\"pixel\",\"token\":\"s3cret\"}");
    try testing.expectEqual(@as(u64, 0xff), hello.hello.device.raw);
    try testing.expectEqualStrings("pixel", hello.hello.name);
    try testing.expectEqualStrings("s3cret", hello.hello.token);

    const pull = try parseClient(a, "{\"t\":\"pull\",\"since\":12,\"limit\":99999,\"wait_ms\":25000,\"partition\":\"p\"}");
    try testing.expectEqual(@as(u64, 12), pull.pull.since);
    // Clamped to the page size, not rejected.
    try testing.expectEqual(max_batch, pull.pull.limit);
    try testing.expectEqual(@as(u64, 25000), pull.pull.wait_ms);
    try testing.expectEqualStrings("p", pull.pull.partition);

    const ack = try parseClient(a, "{\"t\":\"ack\",\"cursor\":7}");
    try testing.expectEqual(@as(u64, 7), ack.ack.cursor);

    const doc = try parseClient(a, "{\"t\":\"doc\",\"collection\":\"c\",\"doc\":\"d\"}");
    try testing.expectEqualStrings("c", doc.doc.collection);

    try testing.expect((try parseClient(a, "{\"t\":\"ping\"}")) == .ping);
}

test "malformed messages are reported, never guessed at" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectError(error.NotJson, parseClient(a, "not json at all"));
    try testing.expectError(error.NotAnObject, parseClient(a, "[1,2,3]"));
    try testing.expectError(error.MissingField, parseClient(a, "{\"x\":1}"));
    try testing.expectError(error.UnknownMessage, parseClient(a, "{\"t\":\"whatever\"}"));
    try testing.expectError(error.DeviceIdTooShort, parseClient(a, "{\"t\":\"hello\",\"device\":\"abc\"}"));
    try testing.expectError(error.MissingField, parseClient(a, "{\"t\":\"ack\"}"));
}

test "a push larger than the batch ceiling is refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var line: std.ArrayList(u8) = .empty;
    try line.appendSlice(a, "{\"t\":\"push\",\"ops\":[");
    for (0..max_batch + 1) |i| {
        if (i != 0) try line.append(a, ',');
        try line.appendSlice(a, "{\"device\":\"0000000000000001\",\"seq\":1,\"wall\":1,\"kind\":\"set\",\"collection\":\"c\",\"doc\":\"d\",\"path\":\"f\",\"vt\":\"int\",\"value\":1}");
    }
    try line.appendSlice(a, "]}");
    try testing.expectError(error.BatchTooLarge, parseClient(a, line.items));
}

test "server messages are one line each and parse as JSON" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var out: std.ArrayList(u8) = .empty;
    try writeWelcome(a, &out, 0xabc, "clinic \"north\"", .{ .raw = 7 }, 42, 12, .{
        .transports = &.{ "line", "ws", "http" },
        .online = 3,
        .features = &.{ feature_rooms, feature_presence },
    });
    try writeJoined(a, &out, &.{ "acme.clinic-ui.triage", "acme.clinic-ui.waiting" }, 4);
    try writeWho(a, &out, &.{
        .{ .device = .{ .raw = 9 }, .name = "bay \"3\"", .rooms = &.{"acme.clinic-ui.triage"}, .transport = "ws", .connected_ms = 1200 },
        .{ .device = .{ .raw = 10 } },
    });
    try writeRecords(a, &out, "billing", &.{}, 46, 40, 6, true);
    try writeCommitted(a, &out, "billing", 46, 0);
    try writePushed(a, &out, 3, 1, 0, 46, null);
    try writePushed(a, &out, 0, 0, 2, 46, "ClockDriftTooLarge");
    try writeBatch(a, &out, &.{}, 46, false);
    try writeAcked(a, &out, 46);
    try writeDoc(a, &out, "", "c", "d", "{\"a\":1}");
    try writeDoc(a, &out, "", "c", "missing", null);
    try writePong(a, &out);
    try writeError(a, &out, "unauthorised", "token rejected");

    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out.items, "\n"), '\n');
    var seen: usize = 0;
    while (lines.next()) |line| {
        seen += 1;
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{});
        try testing.expect(parsed.object.get("t") != null);
    }
    try testing.expectEqual(@as(usize, 13), seen);

    // And the welcome's quoted realm name did not break the line.
    const first = std.mem.sliceTo(out.items, '\n');
    const w = try std.json.parseFromSliceLeaky(std.json.Value, a, first, .{});
    try testing.expectEqualStrings("clinic \"north\"", w.object.get("realm_name").?.string);
    try testing.expectEqualStrings("000000000000007", w.object.get("server_device").?.string[1..]);
}

test "a counter outside u32 is a bad field, not a crash" {
    const a = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    // Each of these ended the server process with `panic: integer does not fit
    // in destination type` — in the message PARSER, which runs before the
    // connection has authenticated. One line, no token, no server.
    const crashers = [_][]const u8{
        "{\"t\":\"push\",\"ops\":[{\"device\":\"00000000000000ff\",\"seq\":1,\"wall\":1,\"ctr\":-1,\"kind\":\"set\",\"collection\":\"c\",\"doc\":\"d\",\"path\":\"f\",\"vt\":\"int\",\"value\":1}]}",
        "{\"t\":\"push\",\"ops\":[{\"device\":\"00000000000000ff\",\"seq\":1,\"wall\":1,\"ctr\":99999999999,\"kind\":\"set\",\"collection\":\"c\",\"doc\":\"d\",\"path\":\"f\",\"vt\":\"int\",\"value\":1}]}",
        "{\"t\":\"hello\",\"device\":\"00000000000000ff\",\"proto\":-1}",
        "{\"t\":\"hello\",\"device\":\"00000000000000ff\",\"proto\":4294967296}",
    };
    for (crashers) |line| {
        try testing.expectError(error.BadField, parseClient(ar, line));
    }

    // The legitimate edge still parses.
    const ok = try parseClient(ar, "{\"t\":\"hello\",\"device\":\"00000000000000ff\",\"proto\":1}");
    try testing.expectEqual(@as(u32, 1), ok.hello.proto);
}


test "a whole float survives the wire, including above 2^63" {
    // THE REGRESSION THIS GUARDS
    //
    // `{d}` printed 1e19 as "10000000000000000000" with no decimal point. The
    // tag said `float`, but the decoder reads the number with std.json first,
    // and a bare integer literal beyond i64's range comes back as
    // `.number_string` — for which the `float` arm of `parseOp` has no case.
    // So the engine WROTE AN OP IT COULD NOT READ BACK: a push of 1e19 was
    // refused by the receiver as `BadField`, for ever, with the sender
    // convinced the value was fine. Below 2^63 it survived only because the
    // `float` arm also accepts `.integer` and converted it.
    const a = std.testing.allocator;
    const cases = [_]f64{
        1e19, // just above i64 max (~9.22e18) — the one that was refused
        1e30,
        1.0, // a whole float small enough to have "worked" by accident
        -2.0,
        0.5, // already had a point; must be untouched
        1e300,
    };
    for (cases) |f| {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(a);
        const o: Op = .{
            .device = .{ .raw = 0x1122334455667788 },
            .dev_seq = 1,
            .seq = 1,
            .hlc = .{ .wall = 1000, .counter = 0 },
            .kind = .set,
            .partition = "",
            .collection = "c",
            .doc = "d",
            .path = "f",
            .value = .{ .float = f },
        };
        try appendOpJson(a, &out, o);

        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const parsed = try std.json.parseFromSlice(std.json.Value, a, out.items, .{});
        defer parsed.deinit();

        const back = try parseOp(arena.allocator(), parsed.value);
        try std.testing.expect(back.value == .float);
        try std.testing.expectEqual(f, back.value.float);
    }
}
