//! Scopes — the hierarchy a device subscribes to.
//!
//! A scope is a dotted path, at most four segments deep:
//!
//!     ""                           the realm's default scope
//!     acme                         a GROUP      — one organisation, one tenant
//!     acme.clinic-ui               a PROJECT    — one body of work in that group
//!     acme.clinic-ui.triage        a ROOM       — one live collaboration space
//!     acme.clinic-ui.triage.bay-3  a SUB-ROOM   — as deep as it goes
//!
//! It travels in the op's `partition` field, which is why rooms cost no change
//! to the record format: a room has always been expressible, there was simply
//! no grammar that said so and nothing that could subscribe to a parent.
//!
//! WHY A PATH AND NOT A SECOND FIELD
//! ---------------------------------
//! A document's identity is `(scope, collection, doc)`. Making "room" a
//! separate field would have added a fourth component to that identity and a
//! fifth to every index key, and every one of those places is somewhere a
//! missing room check becomes two tenants' documents folding into each other —
//! the bug that `partition` itself was added to fix. A path keeps the identity
//! a triple and puts the hierarchy inside one component, where exactly one
//! function has to be right about it: `covers`.
//!
//! WHAT THE HIERARCHY BUYS
//! -----------------------
//!   * ONE SUBSCRIPTION, MANY ROOMS. `pull acme.clinic-ui --deep` is every
//!     room in the project. A phone subscribes to the project it has open, not
//!     to a list of rooms it has to keep in step with the server.
//!   * ONE TOKEN, A WHOLE SUBTREE. A token granting `acme` grants every
//!     project and room beneath it and nothing beside it, so a tenant's
//!     credential does not have to be reissued when they add a room.
//!   * A CHEAP ANSWER TO "WHAT IS IN HERE". Listing the rooms of a project is
//!     a prefix walk of the document index, not a scan of the log.
//!
//! WHAT IT DOES NOT BUY
//! --------------------
//! Nothing about a scope is private. A device asks for the scope it wants, so
//! the hierarchy is a routing and filtering structure, not an access control.
//! The boundary is the token (`server.PartitionToken`, prefix-matched through
//! `covers`) and, when the operator turns it on, room membership from the
//! directory. Said once here because it is the thing most easily assumed.

const std = @import("std");
const ids = @import("ids.zig");

/// Deepest a scope may nest. Four is group / project / room / sub-room, which
/// is one more level than any of this engine's own callers use. The ceiling
/// exists because a scope is a prefix key: an unbounded depth makes every
/// `covers` call unbounded work, and this one is on the push path.
pub const max_depth: usize = 4;

/// Longest a whole scope path may be, separators included. The same ceiling as
/// any other name — a scope IS a name on the wire.
pub const max_len: usize = ids.max_name_len;

pub const Error = error{
    ScopeTooDeep,
    EmptyScopeSegment,
    ScopeTooLong,
    InvalidScopeChar,
};

/// Validate a scope path. The empty scope is legal and means the realm's
/// default — the same meaning an empty `partition` has always had.
///
/// Stricter than `ids.validateName` on purpose, and only for this field: `.`
/// is an ordinary character in a collection or document name, but in a scope
/// it is the separator, so `a..b` and `a.` have to be refused HERE rather than
/// become a scope with a segment no device can ever name.
pub fn validate(text: []const u8) Error!void {
    if (text.len == 0) return;
    if (text.len > max_len) return error.ScopeTooLong;

    var seen: usize = 0;
    var it = std.mem.splitScalar(u8, text, '.');
    while (it.next()) |seg| {
        seen += 1;
        if (seen > max_depth) return error.ScopeTooDeep;
        if (seg.len == 0) return error.EmptyScopeSegment;
        for (seg) |c| switch (c) {
            'A'...'Z', 'a'...'z', '0'...'9', '_', '-', ':' => {},
            else => return error.InvalidScopeChar,
        };
    }
}

/// How many segments a scope has. Zero for the default scope.
pub fn depth(text: []const u8) usize {
    if (text.len == 0) return 0;
    var n: usize = 1;
    for (text) |c| {
        if (c == '.') n += 1;
    }
    return n;
}

/// Does `prefix` cover `scope`?
///
/// The empty prefix covers everything — that is what makes an unscoped pull
/// the whole realm and an unscoped token the whole realm. Otherwise the match
/// is on SEGMENT boundaries, which is the part worth being careful about:
/// `acme-corp` must not be covered by a token for `acme`, and a plain
/// `startsWith` would say it was.
pub fn covers(prefix: []const u8, scope: []const u8) bool {
    if (prefix.len == 0) return true;
    if (!std.mem.startsWith(u8, scope, prefix)) return false;
    if (scope.len == prefix.len) return true;
    return scope[prefix.len] == '.';
}

/// The segment at `index`, or null past the end. 0 is the group.
pub fn segment(text: []const u8, index: usize) ?[]const u8 {
    var it = std.mem.splitScalar(u8, text, '.');
    var i: usize = 0;
    while (it.next()) |seg| {
        if (i == index) return seg;
        i += 1;
    }
    return null;
}

/// The group a scope belongs to: its first segment, or "" for the default.
pub fn group(text: []const u8) []const u8 {
    return segment(text, 0) orelse "";
}

/// The project a scope belongs to — the first TWO segments — or "" when the
/// scope is not that deep.
pub fn project(text: []const u8) []const u8 {
    if (depth(text) < 2) return "";
    return ancestor(text, 2);
}

/// The room: the first THREE segments, or "" when the scope is shallower.
pub fn room(text: []const u8) []const u8 {
    if (depth(text) < 3) return "";
    return ancestor(text, 3);
}

/// The scope `levels` segments down from the root, as a slice of `text`.
/// `ancestor(s, 0)` is the empty scope; asking for more levels than there are
/// returns the whole thing.
pub fn ancestor(text: []const u8, levels: usize) []const u8 {
    if (levels == 0) return "";
    var seen: usize = 0;
    for (text, 0..) |c, i| {
        if (c != '.') continue;
        seen += 1;
        if (seen == levels) return text[0..i];
    }
    return text;
}

/// The last segment — the leaf's own name.
pub fn leaf(text: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, text, '.')) |i| return text[i + 1 ..];
    return text;
}

/// The scope one level up, or "" at the top.
pub fn parent(text: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, text, '.')) |i| return text[0..i];
    return "";
}

/// Join a parent scope and a child segment. Validates the result, so a caller
/// cannot build a scope the grammar would later refuse at the edge.
pub fn join(allocator: std.mem.Allocator, base: []const u8, child: []const u8) ![]u8 {
    const out = if (base.len == 0)
        try allocator.dupe(u8, child)
    else
        try std.fmt.allocPrint(allocator, "{s}.{s}", .{ base, child });
    errdefer allocator.free(out);
    try validate(out);
    return out;
}

// ───────────────────────────── tests ─────────────────────────────

const testing = std.testing;

test "a scope is a dotted path, four deep at most" {
    try validate("");
    try validate("acme");
    try validate("acme.clinic-ui");
    try validate("acme.clinic-ui.triage");
    try validate("acme.clinic-ui.triage.bay-3");
    try validate("tenant:42.proj:7.room:3");

    try testing.expectError(error.ScopeTooDeep, validate("a.b.c.d.e"));
    try testing.expectError(error.EmptyScopeSegment, validate("a..b"));
    try testing.expectError(error.EmptyScopeSegment, validate(".a"));
    try testing.expectError(error.EmptyScopeSegment, validate("a."));
    try testing.expectError(error.InvalidScopeChar, validate("a/b"));
    try testing.expectError(error.InvalidScopeChar, validate("has space"));
    const over: [max_len + 1]u8 = @splat('x');
    try testing.expectError(error.ScopeTooLong, validate(&over));
}

test "covers matches on segment boundaries, not on bytes" {
    // The whole point. A token for `acme` must not reach `acme-corp`.
    try testing.expect(covers("acme", "acme"));
    try testing.expect(covers("acme", "acme.clinic-ui"));
    try testing.expect(covers("acme", "acme.clinic-ui.triage"));
    try testing.expect(!covers("acme", "acme-corp"));
    try testing.expect(!covers("acme", "acme-corp.clinic-ui"));
    try testing.expect(!covers("acme.clinic-ui", "acme.clinic-x"));
    try testing.expect(!covers("acme.clinic-ui.triage", "acme.clinic-ui"));

    // The empty prefix is the whole realm, which is what an unscoped token and
    // an unscoped pull both mean.
    try testing.expect(covers("", "acme.clinic-ui.triage"));
    try testing.expect(covers("", ""));
    try testing.expect(!covers("acme", ""));
}

test "a scope reports its own levels" {
    const s = "acme.clinic-ui.triage.bay-3";
    try testing.expectEqual(@as(usize, 4), depth(s));
    try testing.expectEqualStrings("acme", group(s));
    try testing.expectEqualStrings("acme.clinic-ui", project(s));
    try testing.expectEqualStrings("acme.clinic-ui.triage", room(s));
    try testing.expectEqualStrings("bay-3", leaf(s));
    try testing.expectEqualStrings("acme.clinic-ui.triage", parent(s));

    try testing.expectEqualStrings("", project("acme"));
    try testing.expectEqualStrings("", room("acme.clinic-ui"));
    try testing.expectEqualStrings("acme", leaf("acme"));
    try testing.expectEqualStrings("", parent("acme"));
    try testing.expectEqual(@as(usize, 0), depth(""));
}

test "join builds a scope and refuses one the edge would reject" {
    const a = testing.allocator;
    const one = try join(a, "", "acme");
    defer a.free(one);
    try testing.expectEqualStrings("acme", one);

    const two = try join(a, "acme.clinic-ui", "triage");
    defer a.free(two);
    try testing.expectEqualStrings("acme.clinic-ui.triage", two);

    try testing.expectError(error.ScopeTooDeep, join(a, "a.b.c.d", "e"));
    try testing.expectError(error.InvalidScopeChar, join(a, "acme", "no spaces"));
}
