//! Identifiers and the name grammar of the wire protocol.
//!
//! Everything in here is validated at the EDGE — the moment an op arrives from
//! a device, before it is appended to the log — because the log is append-only
//! and permanent. A collection name with a newline in it, or a path of
//! unbounded depth, is not something to discover while replaying a two-year-old
//! log on a phone; the only safe place to reject it is on the way in.
//!
//! The charsets are deliberately narrower than "valid UTF-8": these names end
//! up in log dumps, JSON keys, file names during compaction and in operator
//! commands, and each of those has its own escaping rules. A name that is safe
//! in all of them is worth more than a name that can carry an emoji.

const std = @import("std");

/// A replica identifier: one phone, one browser profile, one server process.
///
/// 64 random bits, not a sequence. Device ids are minted offline — a phone that
/// has never reached the server still has to be able to write — so there is no
/// coordinator to hand out numbers, and a collision has to be improbable rather
/// than prevented. At 64 bits, a fleet of a million devices has a collision
/// chance around 3e-8; the id also doubles as the final tiebreak in the merge
/// order, so it must be comparable, which is why it is an integer and not a
/// free-text name. The human-readable name lives beside it in `devices.json`.
pub const DeviceId = struct {
    raw: u64,

    pub const zero: DeviceId = .{ .raw = 0 };

    pub const ParseError = error{ InvalidDeviceId, DeviceIdTooLong, DeviceIdTooShort };

    /// Exactly 16 lowercase hex digits. Fixed width, because a variable-width
    /// id sorts differently as text than as a number and the two orders then
    /// disagree about who won a conflict.
    pub fn parse(hex_text: []const u8) ParseError!DeviceId {
        if (hex_text.len > 16) return error.DeviceIdTooLong;
        if (hex_text.len < 16) return error.DeviceIdTooShort;
        var out: u64 = 0;
        for (hex_text) |c| {
            const d: u64 = switch (c) {
                '0'...'9' => c - '0',
                'a'...'f' => c - 'a' + 10,
                // Uppercase is rejected rather than folded: accepting both
                // spellings would make two ids that compare equal as numbers
                // print differently in the log, and every grep for one of them
                // would miss half the rows.
                else => return error.InvalidDeviceId,
            };
            out = (out << 4) | d;
        }
        return .{ .raw = out };
    }

    pub fn fromBytes(b: [8]u8) DeviceId {
        return .{ .raw = std.mem.readInt(u64, &b, .little) };
    }

    pub fn text(self: DeviceId, buf: *[16]u8) []const u8 {
        const hex = "0123456789abcdef";
        var i: usize = 16;
        var v = self.raw;
        while (i > 0) {
            i -= 1;
            buf[i] = hex[@intCast(v & 0xf)];
            v >>= 4;
        }
        return buf[0..];
    }

    pub fn format(self: DeviceId, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var buf: [16]u8 = undefined;
        try w.writeAll(self.text(&buf));
    }

    pub fn eql(a: DeviceId, b: DeviceId) bool {
        return a.raw == b.raw;
    }

    pub fn order(a: DeviceId, b: DeviceId) std.math.Order {
        if (a.raw == b.raw) return .eq;
        return if (a.raw < b.raw) .lt else .gt;
    }
};

pub const NameError = error{
    EmptyName,
    NameTooLong,
    InvalidNameChar,
    PathTooDeep,
    EmptyPathSegment,
};

/// Longest accepted collection / document / partition name.
pub const max_name_len = 128;
/// Longest accepted field path, including separators.
pub const max_path_len = 256;
/// Deepest accepted field path. A document is a document, not a filesystem:
/// eight levels is more than any schema needs and bounds the merge state's
/// key size.
pub const max_path_depth = 8;

/// Collection, document and partition names: `[A-Za-z0-9._:-]`, 1..128 bytes.
///
/// `:` is in the set because partition names in practice are compound —
/// `tenant:42`, `user:7f3a` — and splitting that into two fields would just
/// move the delimiter problem somewhere else. `/` is NOT, so a name can never
/// be mistaken for a path during compaction.
pub fn validateName(name: []const u8) NameError!void {
    if (name.len == 0) return error.EmptyName;
    if (name.len > max_name_len) return error.NameTooLong;
    for (name) |c| switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '.', '_', '-', ':' => {},
        else => return error.InvalidNameChar,
    };
}

/// Field paths: dotted segments of `[A-Za-z0-9_-]`, e.g. `vitals.bp.systolic`.
///
/// An EMPTY path is legal and means "the document itself" — that is what a
/// document tombstone and a whole-document replace address. Callers that
/// require a field (`set`, `inc`, set members) check for it themselves, so the
/// grammar stays one function.
pub fn validatePath(path: []const u8) NameError!void {
    if (path.len == 0) return;
    if (path.len > max_path_len) return error.NameTooLong;

    var depth: usize = 0;
    var it = std.mem.splitScalar(u8, path, '.');
    while (it.next()) |seg| {
        depth += 1;
        if (depth > max_path_depth) return error.PathTooDeep;
        if (seg.len == 0) return error.EmptyPathSegment;
        for (seg) |c| switch (c) {
            'A'...'Z', 'a'...'z', '0'...'9', '_', '-' => {},
            else => return error.InvalidNameChar,
        };
    }
}

test "device id round-trips through hex" {
    const id: DeviceId = .{ .raw = 0x0123456789abcdef };
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("0123456789abcdef", id.text(&buf));
    try std.testing.expectEqual(id.raw, (try DeviceId.parse("0123456789abcdef")).raw);
}

test "device id keeps leading zeroes" {
    const id: DeviceId = .{ .raw = 1 };
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("0000000000000001", id.text(&buf));
}

test "device id rejects the near misses" {
    try std.testing.expectError(error.DeviceIdTooShort, DeviceId.parse("abc"));
    try std.testing.expectError(error.DeviceIdTooLong, DeviceId.parse("0123456789abcdef0"));
    try std.testing.expectError(error.InvalidDeviceId, DeviceId.parse("0123456789ABCDEF"));
    try std.testing.expectError(error.InvalidDeviceId, DeviceId.parse("0123456789abcde "));
}

test "names accept what the protocol promises" {
    try validateName("patients");
    try validateName("tenant:42");
    try validateName("av_site.config-v2");
}

test "names reject what would corrupt a log line" {
    try std.testing.expectError(error.EmptyName, validateName(""));
    try std.testing.expectError(error.InvalidNameChar, validateName("has space"));
    try std.testing.expectError(error.InvalidNameChar, validateName("line\nbreak"));
    try std.testing.expectError(error.InvalidNameChar, validateName("a/b"));
    const over: [max_name_len + 1]u8 = @splat('x');
    try std.testing.expectError(error.NameTooLong, validateName(&over));
}

test "paths are dotted segments, empty means the document" {
    try validatePath("");
    try validatePath("name");
    try validatePath("vitals.bp.systolic");
    try std.testing.expectError(error.EmptyPathSegment, validatePath("a..b"));
    try std.testing.expectError(error.EmptyPathSegment, validatePath(".a"));
    try std.testing.expectError(error.EmptyPathSegment, validatePath("a."));
    try std.testing.expectError(error.PathTooDeep, validatePath("a.b.c.d.e.f.g.h.i"));
    try std.testing.expectError(error.InvalidNameChar, validatePath("a:b"));
}
