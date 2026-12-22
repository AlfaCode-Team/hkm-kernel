//! The directory — groups, projects, rooms and who belongs to them.
//!
//! THE DIRECTORY IS DATA, NOT A SIDE TABLE
//! ---------------------------------------
//! Every row below is an ordinary CRDT document in the realm's own log. Not a
//! JSON file beside it, not a table in a database the engine would then have
//! to keep in step with the log — a document, written with `set`, merged with
//! the same rules and kept with the same guarantees as a patient record.
//!
//! That choice pays for itself four times over:
//!
//!   * A device can create a room with no network. The room is a write; writes
//!     work offline. It appears on the server when the device next reconciles.
//!   * Two administrators who each add a member while partitioned both keep
//!     their member, because membership is a set and sets union. A side table
//!     would have made that last-write-wins, and one of the two people would
//!     have silently lost their access.
//!   * The directory syncs to devices for free. A phone can render the room
//!     list it is allowed to see without a second endpoint.
//!   * `hkm sync log` shows who created a room and when, for ever, because the
//!     op is in the history like everything else.
//!
//! WHERE THE ROWS LIVE
//! -------------------
//! All of a group's directory documents live at the GROUP's scope — depth one
//! — so one subscription to `acme` carries the whole of that group's structure
//! and a token for `acme` can read it. The document id is the full scope path
//! of the thing being described, which makes a lookup a single `document`
//! call rather than a scan.
//!
//!     scope  acme   collection  _group     doc  acme
//!     scope  acme   collection  _project   doc  acme.clinic-ui
//!     scope  acme   collection  _room      doc  acme.clinic-ui.triage
//!     scope  acme   collection  _member    doc  acme.clinic-ui.triage:0a1b…
//!
//! MEMBERSHIP IS DEVICE-LEVEL, AND THAT IS A REAL LIMIT
//! ----------------------------------------------------
//! A member is a DEVICE id, because a device id is the only identity this
//! engine has. There are no users and no per-device credentials yet (see the
//! engineering notes' open backlog), so membership answers "may this handset
//! into this room" and not "may this person". A handset that is handed to
//! someone else carries its membership with it. Said here because a reader
//! coming from an app framework will assume otherwise.

const std = @import("std");
const store_mod = @import("store.zig");
const op_mod = @import("op.zig");
const value_mod = @import("value.zig");
const crdt = @import("crdt.zig");
const ids = @import("ids.zig");
const scope_mod = @import("scope.zig");

const Store = store_mod.Store;
const Value = value_mod.Value;
const DeviceId = ids.DeviceId;

/// The reserved collections. The leading underscore is not decoration: it is
/// what keeps a directory row from ever colliding with application data, and
/// `isReserved` is what stops a device writing its own.
pub const group_collection = "_group";
pub const project_collection = "_project";
pub const room_collection = "_room";
pub const member_collection = "_member";

pub const Kind = enum {
    group,
    project,
    room,

    pub fn collection(self: Kind) []const u8 {
        return switch (self) {
            .group => group_collection,
            .project => project_collection,
            .room => room_collection,
        };
    }

    /// How deep a scope of this kind is. The depth IS the kind — there is no
    /// separate type tag to disagree with the path.
    pub fn depth(self: Kind) usize {
        return switch (self) {
            .group => 1,
            .project => 2,
            .room => 3,
        };
    }

    pub fn label(self: Kind) []const u8 {
        return switch (self) {
            .group => "group",
            .project => "project",
            .room => "room",
        };
    }
};

pub const Role = enum {
    owner,
    editor,
    viewer,

    pub fn name(self: Role) []const u8 {
        return switch (self) {
            .owner => "owner",
            .editor => "editor",
            .viewer => "viewer",
        };
    }

    pub fn parse(text: []const u8) ?Role {
        if (std.mem.eql(u8, text, "owner")) return .owner;
        if (std.mem.eql(u8, text, "editor")) return .editor;
        if (std.mem.eql(u8, text, "viewer")) return .viewer;
        return null;
    }

    /// May a holder of this role write? A viewer may read a room and may not
    /// change it. Enforced by the server, not by the merge.
    pub fn mayWrite(self: Role) bool {
        return self != .viewer;
    }
};

pub const Error = error{
    /// The scope's depth does not match the kind — `acme.x` is not a group.
    WrongDepthForKind,
    /// The parent group or project has not been created.
    ParentMissing,
    AlreadyExists,
    NotFound,
    /// A device tried to write one of the reserved collections directly.
    ReservedCollection,
} || scope_mod.Error;

/// Is this collection one of the directory's own?
///
/// A device must not write `_room` by hand: it would be declaring itself into
/// rooms it was never given, and the server's membership check reads exactly
/// these documents. Writes go through this module, on a connection the server
/// has already decided may make them.
pub fn isReserved(collection: []const u8) bool {
    return std.mem.eql(u8, collection, group_collection) or
        std.mem.eql(u8, collection, project_collection) or
        std.mem.eql(u8, collection, room_collection) or
        std.mem.eql(u8, collection, member_collection);
}

pub const Entry = struct {
    /// The full scope path — `acme`, `acme.clinic-ui`, `acme.clinic-ui.triage`.
    scope: []const u8,
    /// Human label. Falls back to the scope's leaf when none was set.
    name: []const u8,
    created_ms: u64 = 0,
    created_by: DeviceId = .zero,
};

pub const Member = struct {
    scope: []const u8,
    device: DeviceId,
    role: Role,
    name: []const u8 = "",
    added_ms: u64 = 0,
};

/// The scope the directory rows for `path` are stored at: its group.
fn home(path: []const u8) []const u8 {
    return scope_mod.group(path);
}

fn fieldString(state: *const crdt.DocState, path: []const u8) []const u8 {
    const f = state.get(path) orelse return "";
    return switch (f) {
        .register => |v| switch (v) {
            .string => |s| s,
            else => "",
        },
        else => "",
    };
}

fn fieldInt(state: *const crdt.DocState, path: []const u8) u64 {
    const f = state.get(path) orelse return 0;
    return switch (f) {
        .register => |v| switch (v) {
            .int => |i| if (i < 0) 0 else @intCast(i),
            else => 0,
        },
        .counter => |n| switch (n) {
            .int => |i| if (i < 0) 0 else @intCast(i),
            .float => 0,
        },
        else => 0,
    };
}

// ── creating ─────────────────────────────────────────────────────────────

/// Declare a group, project or room.
///
/// Refuses when the parent does not exist, so the directory cannot grow a
/// room under a project nobody created — the state that makes a room list
/// look complete while a whole project is missing from it. The creating
/// device becomes an `owner` member in the same call: without that, a realm
/// with membership enforced on would have a room nobody could enter,
/// including the person who had just made it.
pub fn create(
    store: *Store,
    kind: Kind,
    path: []const u8,
    display: []const u8,
    wall_ms: u64,
) !void {
    try scope_mod.validate(path);
    if (scope_mod.depth(path) != kind.depth()) return error.WrongDepthForKind;

    if (kind != .group) {
        const parent = scope_mod.parent(path);
        const parent_kind: Kind = if (kind == .room) .project else .group;
        if (!exists(store, parent_kind, parent)) return error.ParentMissing;
    }
    if (exists(store, kind, path)) return error.AlreadyExists;

    const at = home(path);
    const label = if (display.len > 0) display else scope_mod.leaf(path);

    _ = try store.write(.set, at, kind.collection(), path, "name", .{ .string = label }, wall_ms);
    _ = try store.write(.set, at, kind.collection(), path, "scope", .{ .string = path }, wall_ms);
    _ = try store.write(.set, at, kind.collection(), path, "created_ms", .{ .int = @intCast(wall_ms) }, wall_ms);
    var hex: [16]u8 = undefined;
    _ = try store.write(.set, at, kind.collection(), path, "created_by", .{ .string = store.meta.device.text(&hex) }, wall_ms);

    try addMember(store, path, store.meta.device, .owner, "", wall_ms);
}

/// Does this scope exist in the directory?
pub fn exists(store: *Store, kind: Kind, path: []const u8) bool {
    if (path.len == 0) return false;
    var arena = std.heap.ArenaAllocator.init(store.allocator);
    defer arena.deinit();
    const state = store.document(arena.allocator(), home(path), kind.collection(), path) catch return false;
    return state != null;
}

/// The member document's id: `<scope>:<device hex>`.
///
/// Split from the RIGHT, by fixed width: a scope may legitimately contain `:`
/// (`tenant:42.proj:7`) and a device id never does, so the last 16 bytes are
/// the device and the byte before them is the separator. Splitting on the
/// first colon would have cut a tenant name in half.
fn memberDoc(a: std.mem.Allocator, path: []const u8, device: DeviceId) ![]u8 {
    var hex: [16]u8 = undefined;
    return std.fmt.allocPrint(a, "{s}:{s}", .{ path, device.text(&hex) });
}

/// The scope a `_member` document describes, for a caller checking whether a
/// device may write it. Null when the id is not a member id at all.
pub fn memberDocScope(doc: []const u8) ?[]const u8 {
    const parts = splitMemberDoc(doc) orelse return null;
    return parts.scope;
}

fn splitMemberDoc(doc: []const u8) ?struct { scope: []const u8, device: DeviceId } {
    if (doc.len < 18) return null;
    const cut = doc.len - 17;
    if (doc[cut] != ':') return null;
    const device = DeviceId.parse(doc[cut + 1 ..]) catch return null;
    return .{ .scope = doc[0..cut], .device = device };
}

pub fn addMember(
    store: *Store,
    path: []const u8,
    device: DeviceId,
    role: Role,
    display: []const u8,
    wall_ms: u64,
) !void {
    try scope_mod.validate(path);
    const at = home(path);
    const doc = try memberDoc(store.allocator, path, device);
    defer store.allocator.free(doc);

    var hex: [16]u8 = undefined;
    _ = try store.write(.set, at, member_collection, doc, "scope", .{ .string = path }, wall_ms);
    _ = try store.write(.set, at, member_collection, doc, "device", .{ .string = device.text(&hex) }, wall_ms);
    _ = try store.write(.set, at, member_collection, doc, "role", .{ .string = role.name() }, wall_ms);
    _ = try store.write(.set, at, member_collection, doc, "added_ms", .{ .int = @intCast(wall_ms) }, wall_ms);
    if (display.len > 0) {
        _ = try store.write(.set, at, member_collection, doc, "name", .{ .string = display }, wall_ms);
    }
}

/// Revoke a membership.
///
/// A document tombstone, not an erasure: the ops that granted the membership
/// stay in the log, so "when was this device given access, and by whom" is
/// still answerable after the access is gone. That is the whole point of an
/// append-only history and it is exactly the question an audit asks.
pub fn removeMember(store: *Store, path: []const u8, device: DeviceId, wall_ms: u64) !bool {
    const at = home(path);
    const doc = try memberDoc(store.allocator, path, device);
    defer store.allocator.free(doc);

    var arena = std.heap.ArenaAllocator.init(store.allocator);
    defer arena.deinit();
    if ((try store.document(arena.allocator(), at, member_collection, doc)) == null) return false;

    _ = try store.write(.docdel, at, member_collection, doc, "", .null, wall_ms);
    return true;
}

// ── reading ──────────────────────────────────────────────────────────────

/// Every group, project or room under `prefix`, in scope order.
///
/// An empty prefix lists everything of that kind in the realm. A prefix lists
/// the subtree — `list(.room, "acme.clinic-ui")` is that project's rooms.
pub fn list(
    store: *Store,
    arena: std.mem.Allocator,
    kind: Kind,
    prefix: []const u8,
) ![]Entry {
    var out: std.ArrayList(Entry) = .empty;

    // Directory rows live at their group's scope, so the search space is
    // either one group (when the prefix names one) or every group in the
    // realm.
    const groups = if (prefix.len > 0)
        try arena.dupe([]const u8, &[_][]const u8{scope_mod.group(prefix)})
    else
        try store.partitions(arena);

    for (groups) |g| {
        const docs = store.documentIds(arena, g, kind.collection()) catch continue;
        for (docs) |doc| {
            if (!scope_mod.covers(prefix, doc)) continue;
            if (scope_mod.depth(doc) != kind.depth()) continue;
            var scratch = std.heap.ArenaAllocator.init(store.allocator);
            defer scratch.deinit();
            const state = (store.document(scratch.allocator(), g, kind.collection(), doc) catch continue) orelse continue;
            const name = fieldString(&state, "name");
            try out.append(arena, .{
                .scope = try arena.dupe(u8, doc),
                .name = try arena.dupe(u8, if (name.len > 0) name else scope_mod.leaf(doc)),
                .created_ms = fieldInt(&state, "created_ms"),
                .created_by = DeviceId.parse(fieldString(&state, "created_by")) catch .zero,
            });
        }
    }
    std.mem.sort(Entry, out.items, {}, lessThanEntry);
    return out.toOwnedSlice(arena);
}

fn lessThanEntry(_: void, a: Entry, b: Entry) bool {
    return std.mem.order(u8, a.scope, b.scope) == .lt;
}

fn lessThanMember(_: void, a: Member, b: Member) bool {
    const by_scope = std.mem.order(u8, a.scope, b.scope);
    if (by_scope != .eq) return by_scope == .lt;
    return a.device.raw < b.device.raw;
}

/// Members declared AT `path` exactly, or — with `inherited` — at `path` and
/// every scope above it, which is who may actually reach it.
pub fn members(
    store: *Store,
    arena: std.mem.Allocator,
    path: []const u8,
    inherited: bool,
) ![]Member {
    var out: std.ArrayList(Member) = .empty;
    const at = home(path);
    const docs = store.documentIds(arena, at, member_collection) catch return out.toOwnedSlice(arena);

    for (docs) |doc| {
        const parts = splitMemberDoc(doc) orelse continue;
        const match = if (inherited)
            scope_mod.covers(parts.scope, path)
        else
            std.mem.eql(u8, parts.scope, path);
        if (!match) continue;

        var scratch = std.heap.ArenaAllocator.init(store.allocator);
        defer scratch.deinit();
        const state = (store.document(scratch.allocator(), at, member_collection, doc) catch continue) orelse continue;
        try out.append(arena, .{
            .scope = try arena.dupe(u8, parts.scope),
            .device = parts.device,
            .role = Role.parse(fieldString(&state, "role")) orelse .viewer,
            .name = try arena.dupe(u8, fieldString(&state, "name")),
            .added_ms = fieldInt(&state, "added_ms"),
        });
    }
    std.mem.sort(Member, out.items, {}, lessThanMember);
    return out.toOwnedSlice(arena);
}

/// The role a device holds over `path`, or null when it holds none.
///
/// MEMBERSHIP IS INHERITED DOWNWARD. A member of `acme` is a member of every
/// project and room in it; a member of one room is a member of that room
/// alone. The strongest role found on the way up wins, so promoting a device
/// at the group level cannot be undercut by a stale viewer row on one room.
pub fn roleOf(store: *Store, path: []const u8, device: DeviceId) ?Role {
    var arena = std.heap.ArenaAllocator.init(store.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const all = members(store, a, path, true) catch return null;
    var best: ?Role = null;
    for (all) |m| {
        if (!m.device.eql(device)) continue;
        if (best == null or @intFromEnum(m.role) < @intFromEnum(best.?)) best = m.role;
    }
    return best;
}

pub fn isMember(store: *Store, path: []const u8, device: DeviceId) bool {
    return roleOf(store, path, device) != null;
}

// ───────────────────────────── tests ─────────────────────────────

const testing = std.testing;

test "a member document id splits back into scope and device" {
    const a = testing.allocator;
    const dev: DeviceId = .{ .raw = 0x0a1b2c3d4e5f6071 };
    // A scope containing a colon is the case a naive split gets wrong.
    const doc = try memberDoc(a, "tenant:42.proj:7.room:3", dev);
    defer a.free(doc);
    const parts = splitMemberDoc(doc) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("tenant:42.proj:7.room:3", parts.scope);
    try testing.expectEqual(dev.raw, parts.device.raw);

    try testing.expect(splitMemberDoc("short") == null);
    try testing.expect(splitMemberDoc("acme-0a1b2c3d4e5f6071") == null);
}

test "the reserved collections are the directory's own" {
    try testing.expect(isReserved("_room"));
    try testing.expect(isReserved("_member"));
    try testing.expect(isReserved("_group"));
    try testing.expect(isReserved("_project"));
    try testing.expect(!isReserved("rooms"));
    try testing.expect(!isReserved("patients"));
}
