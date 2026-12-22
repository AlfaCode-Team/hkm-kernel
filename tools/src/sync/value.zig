//! The leaf value type, its binary form, and its JSON form.
//!
//! A sync engine moves values it does not understand, so the type set is kept
//! small and explicit: null, bool, i64, f64, string, bytes, and `json` — a
//! verbatim JSON fragment for a nested object or array that the engine treats
//! as ONE opaque leaf.
//!
//! WHY `json` IS A LEAF, NOT A DOCUMENT
//! -----------------------------------
//! A value stored as `json` is merged last-write-wins as a whole. That is the
//! lossy option, and it is offered deliberately: sometimes a blob really is one
//! value (a signature, a rendered template). When losing a concurrent edit is
//! NOT acceptable, the caller writes to a field path instead — `vitals.bp`
//! rather than a `vitals` blob — and each field then merges on its own. The
//! engine cannot make that judgement for the caller, so it makes the cost
//! visible instead.
//!
//! WHY THE ESCAPER IS LOCAL
//! ------------------------
//! `lib/util.zig` has `appendJsonEscaped`, and it escapes `"` and `\` only.
//! That is correct for what it serves — registry paths and module names — but a
//! device can put a newline, a tab or a 0x01 in a string value, and emitting
//! those raw produces a JSON document no parser will accept. The escaper here
//! covers the full set the JSON grammar requires.

const std = @import("std");

pub const Tag = enum(u8) {
    null = 0,
    bool = 1,
    int = 2,
    float = 3,
    string = 4,
    bytes = 5,
    json = 6,

    pub fn fromByte(b: u8) DecodeError!Tag {
        return switch (b) {
            0...6 => @enumFromInt(b),
            // An unknown tag is a NEWER writer, not a corrupt one: the log
            // format is versioned so a device can refuse politely rather than
            // guess at a value it cannot represent.
            else => error.UnknownValueTag,
        };
    }
};

pub const DecodeError = error{
    UnknownValueTag,
    ValueLengthMismatch,
};

pub const Value = union(Tag) {
    null: void,
    bool: bool,
    int: i64,
    float: f64,
    string: []const u8,
    bytes: []const u8,
    /// Verbatim JSON text. Not re-validated on decode — it was validated when
    /// it entered the system, and the log is immutable.
    json: []const u8,

    pub fn tag(self: Value) Tag {
        return std.meta.activeTag(self);
    }

    /// Bytes this value contributes to an op payload (the tag byte is written
    /// by the op codec, which also carries the length).
    pub fn encodedLen(self: Value) usize {
        return switch (self) {
            .null => 0,
            .bool => 1,
            .int, .float => 8,
            .string, .bytes, .json => |s| s.len,
        };
    }

    pub fn encodeInto(self: Value, allocator: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        switch (self) {
            .null => {},
            .bool => |b| try out.append(allocator, if (b) 1 else 0),
            .int => |i| {
                var buf: [8]u8 = undefined;
                // Two's complement little-endian: the same 8 bytes a device
                // reads back as an i64 on any supported platform.
                std.mem.writeInt(u64, &buf, @bitCast(i), .little);
                try out.appendSlice(allocator, &buf);
            },
            .float => |f| {
                var buf: [8]u8 = undefined;
                // IEEE-754 bit pattern, not a decimal rendering: a float that
                // round-trips through text is a float that has been changed.
                std.mem.writeInt(u64, &buf, @bitCast(f), .little);
                try out.appendSlice(allocator, &buf);
            },
            .string, .bytes, .json => |s| try out.appendSlice(allocator, s),
        }
    }

    /// Decode a value from its tag and payload. The returned string/bytes/json
    /// variants BORROW `payload` — they point into the caller's buffer, so a
    /// log reader can walk a mapped segment without allocating per op.
    pub fn decode(t: Tag, payload: []const u8) DecodeError!Value {
        switch (t) {
            .null => {
                if (payload.len != 0) return error.ValueLengthMismatch;
                return .null;
            },
            .bool => {
                if (payload.len != 1) return error.ValueLengthMismatch;
                return .{ .bool = payload[0] != 0 };
            },
            .int => {
                if (payload.len != 8) return error.ValueLengthMismatch;
                return .{ .int = @bitCast(std.mem.readInt(u64, payload[0..8], .little)) };
            },
            .float => {
                if (payload.len != 8) return error.ValueLengthMismatch;
                return .{ .float = @bitCast(std.mem.readInt(u64, payload[0..8], .little)) };
            },
            .string => return .{ .string = payload },
            .bytes => return .{ .bytes = payload },
            .json => return .{ .json = payload },
        }
    }

    pub fn dupe(self: Value, allocator: std.mem.Allocator) !Value {
        return switch (self) {
            .null, .bool, .int, .float => self,
            .string => |s| .{ .string = try allocator.dupe(u8, s) },
            .bytes => |s| .{ .bytes = try allocator.dupe(u8, s) },
            .json => |s| .{ .json = try allocator.dupe(u8, s) },
        };
    }

    pub fn eql(a: Value, b: Value) bool {
        if (a.tag() != b.tag()) return false;
        return switch (a) {
            .null => true,
            .bool => a.bool == b.bool,
            .int => a.int == b.int,
            // Bit equality, not numeric: this answers "is this the same stored
            // value", which is what deduplication needs. NaN == NaN here, and
            // that is the wanted answer for a byte-for-byte replay check.
            .float => @as(u64, @bitCast(a.float)) == @as(u64, @bitCast(b.float)),
            .string => std.mem.eql(u8, a.string, b.string),
            .bytes => std.mem.eql(u8, a.bytes, b.bytes),
            .json => std.mem.eql(u8, a.json, b.json),
        };
    }

    /// Render as JSON. `bytes` becomes `{"$b64":"…"}` — a tagged object rather
    /// than a bare string, so a round trip through JSON cannot silently turn
    /// binary into text.
    pub fn appendJson(self: Value, allocator: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        switch (self) {
            .null => try out.appendSlice(allocator, "null"),
            .bool => |b| try out.appendSlice(allocator, if (b) "true" else "false"),
            .int => |i| {
                // i64 min is "-9223372036854775808": 20 bytes. 24 is slack.
                var buf: [24]u8 = undefined;
                const text = std.fmt.bufPrint(&buf, "{d}", .{i}) catch
                    return error.ValueTooLongToRender;
                try out.appendSlice(allocator, text);
            },
            .float => |f| {
                // JSON has no infinity or NaN. Emitting them produces a
                // document that fails to parse on the device, so they are
                // written as null — the same choice every JSON library makes,
                // stated here so it is not a surprise.
                if (std.math.isNan(f) or std.math.isInf(f)) {
                    try out.appendSlice(allocator, "null");
                } else {
                    // 326 BYTES, NOT 64.
                    //
                    // `{d}` prints a float in plain decimal with no exponent,
                    // so the length is driven by the EXPONENT, not by the
                    // significant digits: 1e300 is 301 bytes and the smallest
                    // denormal (5e-324) is "0." followed by 323 zeros and a
                    // digit. This buffer was 64 with `catch unreachable`
                    // behind it, which made an ordinary large or tiny float a
                    // PANIC rather than a value — and because a float arrives
                    // in a pushed op and `validate` does not bound it, any
                    // peer could crash every reader of a realm by writing
                    // 1e300 once. Found by the JavaScript SDK's differential
                    // tests; the 326 is measured, by formatting every f64
                    // exponent with five mantissas each and taking the
                    // longest.
                    //
                    // `catch` still returns an error rather than trusting the
                    // arithmetic above: a buffer sized by a comment is one
                    // edit away from being wrong, and this one is reachable
                    // from the network.
                    var buf: [384]u8 = undefined;
                    const text = std.fmt.bufPrint(&buf, "{d}", .{f}) catch
                        return error.ValueTooLongToRender;
                    try out.appendSlice(allocator, text);

                    // A WHOLE float needs a decimal point to survive the trip.
                    //
                    // `{d}` prints 1e19 as "10000000000000000000" — no point,
                    // no exponent. The wire carries the tag separately, but
                    // the DECODER reads the number with std.json first, and a
                    // bare integer literal above i64's range comes back as
                    // `.number_string`, which `vt:"float"` has no arm for: the
                    // op is refused with `BadField`. So the engine could write
                    // a value it could not read back, above 2^63. Below it the
                    // value survived but arrived as `.integer` and was
                    // converted, which worked by luck rather than by contract.
                    //
                    // Appending ".0" costs two bytes and makes every float
                    // render as a JSON float. It also makes the rendered
                    // document show `1.0` where it used to show `1`, which is
                    // the more faithful answer: the value IS a float, and the
                    // JavaScript SDK already wrote it that way, so this moves
                    // the engine onto the SDK's behaviour rather than away.
                    var whole = true;
                    for (text) |ch| switch (ch) {
                        '.', 'e', 'E', 'n', 'i' => { // nan/inf cannot reach here
                            whole = false;
                            break;
                        },
                        else => {},
                    };
                    if (whole) try out.appendSlice(allocator, ".0");
                }
            },
            .string => |s| try appendJsonString(allocator, out, s),
            .bytes => |b| {
                try out.appendSlice(allocator, "{\"$b64\":\"");
                const enc = std.base64.standard.Encoder;
                const dest = try allocator.alloc(u8, enc.calcSize(b.len));
                defer allocator.free(dest);
                try out.appendSlice(allocator, enc.encode(dest, b));
                try out.appendSlice(allocator, "\"}");
            },
            .json => |j| try out.appendSlice(allocator, j),
        }
    }
};

/// Append a JSON string literal, escaping everything the grammar requires.
pub fn appendJsonString(allocator: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(allocator, '"');
    for (s) |c| switch (c) {
        '"' => try out.appendSlice(allocator, "\\\""),
        '\\' => try out.appendSlice(allocator, "\\\\"),
        '\n' => try out.appendSlice(allocator, "\\n"),
        '\r' => try out.appendSlice(allocator, "\\r"),
        '\t' => try out.appendSlice(allocator, "\\t"),
        0x08 => try out.appendSlice(allocator, "\\b"),
        0x0c => try out.appendSlice(allocator, "\\f"),
        0x00...0x07, 0x0b, 0x0e...0x1f => {
            var buf: [6]u8 = undefined;
            try out.appendSlice(allocator, std.fmt.bufPrint(&buf, "\\u{x:0>4}", .{c}) catch unreachable);
        },
        else => try out.append(allocator, c),
    };
    try out.append(allocator, '"');
}

/// Canonical JSON for a parsed `std.json.Value`: object keys sorted, no
/// insignificant whitespace.
///
/// Canonical, not merely valid, because this text becomes the stored bytes of a
/// `json` leaf and those bytes are compared for equality during deduplication
/// and replay verification. Two devices that send the same object with keys in
/// a different order must produce the same leaf, or every replay would look
/// like a new write.
pub fn appendCanonical(allocator: std.mem.Allocator, out: *std.ArrayList(u8), v: std.json.Value) !void {
    switch (v) {
        .null => try out.appendSlice(allocator, "null"),
        .bool => |b| try out.appendSlice(allocator, if (b) "true" else "false"),
        .integer => |i| {
            var buf: [24]u8 = undefined;
            try out.appendSlice(allocator, std.fmt.bufPrint(&buf, "{d}", .{i}) catch unreachable);
        },
        .float => |f| {
            if (std.math.isNan(f) or std.math.isInf(f)) {
                try out.appendSlice(allocator, "null");
            } else {
                var buf: [64]u8 = undefined;
                try out.appendSlice(allocator, std.fmt.bufPrint(&buf, "{d}", .{f}) catch unreachable);
            }
        },
        // A number too large for i64/f64 arrives as its original digits.
        .number_string => |s| try out.appendSlice(allocator, s),
        .string => |s| try appendJsonString(allocator, out, s),
        .array => |arr| {
            try out.append(allocator, '[');
            for (arr.items, 0..) |item, i| {
                if (i != 0) try out.append(allocator, ',');
                try appendCanonical(allocator, out, item);
            }
            try out.append(allocator, ']');
        },
        .object => |obj| {
            var keys: std.ArrayList([]const u8) = .empty;
            defer keys.deinit(allocator);
            var it = obj.iterator();
            while (it.next()) |e| try keys.append(allocator, e.key_ptr.*);
            std.mem.sort([]const u8, keys.items, {}, lessThanString);

            try out.append(allocator, '{');
            for (keys.items, 0..) |k, i| {
                if (i != 0) try out.append(allocator, ',');
                try appendJsonString(allocator, out, k);
                try out.append(allocator, ':');
                try appendCanonical(allocator, out, obj.get(k).?);
            }
            try out.append(allocator, '}');
        },
    }
}

fn lessThanString(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

pub const ParseError = error{NotJson} || std.mem.Allocator.Error;

/// Turn JSON text into a `Value`.
///
/// Scalars become typed leaves; objects and arrays become one canonical `json`
/// leaf. Anything that is not JSON at all is taken as a plain string, so
/// `hkm sync set patients p1 name Ada` does what it reads like — the CLI is for
/// humans, and quoting a bare word as JSON is not a lesson worth teaching at
/// the prompt. The protocol path never relies on that fallback: it sends typed
/// values.
pub fn fromJsonText(allocator: std.mem.Allocator, text: []const u8) ParseError!Value {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return .{ .string = "" };

    const parsed = std.json.parseFromSlice(std.json.Value, allocator, trimmed, .{}) catch {
        return .{ .string = text };
    };
    defer parsed.deinit();

    return switch (parsed.value) {
        .null => .null,
        .bool => |b| .{ .bool = b },
        .integer => |i| .{ .int = i },
        .float => |f| .{ .float = f },
        .number_string => |s| .{ .string = try allocator.dupe(u8, s) },
        .string => |s| .{ .string = try allocator.dupe(u8, s) },
        .array, .object => blk: {
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(allocator);
            try appendCanonical(allocator, &out, parsed.value);
            break :blk .{ .json = try out.toOwnedSlice(allocator) };
        },
    };
}

test "scalars round-trip through the binary form" {
    const a = std.testing.allocator;
    const cases = [_]Value{
        .null,
        .{ .bool = true },
        .{ .bool = false },
        .{ .int = -9223372036854775808 },
        .{ .int = 42 },
        .{ .float = 3.5 },
        .{ .string = "Ada Lovelace" },
        .{ .bytes = &[_]u8{ 0, 1, 2, 255 } },
        .{ .json = "{\"a\":1}" },
    };
    for (cases) |v| {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(a);
        try v.encodeInto(a, &buf);
        try std.testing.expectEqual(v.encodedLen(), buf.items.len);
        const back = try Value.decode(v.tag(), buf.items);
        try std.testing.expect(v.eql(back));
    }
}

test "decode rejects a payload of the wrong width" {
    try std.testing.expectError(error.ValueLengthMismatch, Value.decode(.int, &[_]u8{ 1, 2, 3 }));
    try std.testing.expectError(error.ValueLengthMismatch, Value.decode(.bool, &[_]u8{}));
    try std.testing.expectError(error.ValueLengthMismatch, Value.decode(.null, &[_]u8{0}));
}

test "unknown tag is reported, not guessed" {
    try std.testing.expectError(error.UnknownValueTag, Tag.fromByte(99));
}

test "json rendering escapes control characters" {
    const a = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    const v: Value = .{ .string = "line\nbreak\ttab\x01ctl\"q\\s" };
    try v.appendJson(a, &out);
    try std.testing.expectEqualStrings(
        "\"line\\nbreak\\ttab\\u0001ctl\\\"q\\\\s\"",
        out.items,
    );
    // The point of the escaping: the result parses back to the same bytes.
    const parsed = try std.json.parseFromSlice(std.json.Value, a, out.items, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("line\nbreak\ttab\x01ctl\"q\\s", parsed.value.string);
}

test "bytes render as a tagged base64 object" {
    const a = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    const v: Value = .{ .bytes = &[_]u8{ 0xde, 0xad, 0xbe, 0xef } };
    try v.appendJson(a, &out);
    try std.testing.expectEqualStrings("{\"$b64\":\"3q2+7w==\"}", out.items);
}

test "non-finite floats become null rather than invalid json" {
    const a = std.testing.allocator;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try (Value{ .float = std.math.nan(f64) }).appendJson(a, &out);
    try std.testing.expectEqualStrings("null", out.items);
}

test "canonical json sorts object keys" {
    const a = std.testing.allocator;
    const parsed = try std.json.parseFromSlice(std.json.Value, a, "{\"b\":1,\"a\":{\"z\":[1,2],\"y\":null}}", .{});
    defer parsed.deinit();
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try appendCanonical(a, &out, parsed.value);
    try std.testing.expectEqualStrings("{\"a\":{\"y\":null,\"z\":[1,2]},\"b\":1}", out.items);
}

test "text parsing types the scalars and canonicalises the rest" {
    const a = std.testing.allocator;
    try std.testing.expectEqual(Tag.int, (try fromJsonText(a, "42")).tag());
    try std.testing.expectEqual(Tag.float, (try fromJsonText(a, "4.25")).tag());
    try std.testing.expectEqual(Tag.bool, (try fromJsonText(a, "true")).tag());
    try std.testing.expectEqual(Tag.null, (try fromJsonText(a, "null")).tag());

    const s = try fromJsonText(a, "\"hello\"");
    defer a.free(s.string);
    try std.testing.expectEqualStrings("hello", s.string);

    const j = try fromJsonText(a, "{\"b\":1,\"a\":2}");
    defer a.free(j.json);
    try std.testing.expectEqualStrings("{\"a\":2,\"b\":1}", j.json);

    // A bare word is not JSON; the CLI takes it as the string it looks like.
    const bare = try fromJsonText(a, "Ada");
    try std.testing.expectEqualStrings("Ada", bare.string);
}

test "a float with a large exponent renders instead of crashing the reader" {
    // THE REGRESSION THIS GUARDS
    //
    // The float buffer was 64 bytes with `catch unreachable` behind it, while
    // `{d}` renders a float in plain decimal — so 1e300 needs 301 bytes and
    // the smallest denormal needs 326. Rendering either one PANICKED. A float
    // reaches this path from a pushed op and `Op.validate` does not bound its
    // magnitude, so one remote write of 1e300 crashed every reader of the
    // realm, repeatedly, on every open that materialised the document. It was
    // an availability bug reachable by any peer, not a formatting nit.
    const a = std.testing.allocator;
    const cases = [_]f64{
        1e300,
        -1e300,
        std.math.floatMax(f64),
        std.math.floatMin(f64),
        std.math.floatTrueMin(f64), // 5e-324, the longest of all: 326 bytes
        1e-300,
        0.0,
        -0.0,
        1.5,
    };
    for (cases) |f| {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        defer out.deinit(a);
        const v: Value = .{ .float = f };
        try v.appendJson(a, &out);

        // It rendered, it is not empty, and it parses back as a number — the
        // point being that the reader survives AND gets a usable document.
        try std.testing.expect(out.items.len > 0);
        const parsed = try std.json.parseFromSlice(std.json.Value, a, out.items, .{});
        defer parsed.deinit();
        try std.testing.expect(parsed.value == .float or parsed.value == .integer or
            parsed.value == .number_string);
    }
}
