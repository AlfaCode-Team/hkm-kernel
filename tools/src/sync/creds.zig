//! Per-device credentials: revocable, scoped, and never replicated.
//!
//! WHAT PROBLEM THIS SOLVES
//!     Before this, a realm had shared secrets: one realm token, plus
//!     optional per-scope tokens. Every device in a scope held the same
//!     bytes. That makes three ordinary events unmanageable.
//!
//!       * A phone is lost. The only way to lock it out is to rotate the
//!         token — which locks out every other device in that scope at the
//!         same time, and needs a visit to each one.
//!       * A credential leaks. Nothing says which device leaked it, because
//!         they all present the same string.
//!       * A contractor's tablet should stop syncing on a date. There is no
//!         per-device anything to expire.
//!
//!     A credential here is one secret for one device, independently
//!     revocable, with its own scope, its own read-only flag and its own
//!     expiry date.
//!
//! WHY AN EXPIRY AS WELL AS A REVOCATION
//!     Revocation needs somebody to notice. The contractor's tablet, the
//!     laptop that was returned, the demo phone at a conference — nobody
//!     revokes those, because nothing happens to remind them to. An expiry is
//!     the one control that works when no one is paying attention, which is
//!     exactly when it is needed. It is enforced at the hello AND on every
//!     subsequent operation, because a long-lived WebSocket that said hello
//!     yesterday would otherwise outlive its own credential for as long as it
//!     cared to stay connected.
//!
//!     Expiry is an absolute wall-clock millisecond, so it is only as good as
//!     the server's clock. A server whose clock jumps backwards past an
//!     expiry will accept that credential again — worth knowing on a machine
//!     with no NTP, and the reason revocation exists as well.
//!
//! WHY NOT IN THE OPLOG
//!     The directory (`_group`, `_member`, …) lives in the log, because every
//!     replica needs it to agree on who belongs where. Credentials must NOT:
//!     the log replicates to every device, so putting verifiers in it would
//!     hand every phone the material for every other phone. `creds.json` is
//!     server-local, like `devices.json` and `consumers.json`, and it is the
//!     one file in a realm directory that never travels.
//!
//! WHAT IS STORED
//!     SHA-256 of the secret, not the secret. No salt and no KDF, and that is
//!     deliberate rather than lazy: a secret here is 32 bytes from the OS
//!     CSPRNG, so there is no dictionary to run and nothing for a slow hash
//!     to slow down. The reason to hash at all is that a leaked `creds.json`
//!     should not be a set of working credentials. (A password would need
//!     Argon2. This is not a password, and `issue` is the only way to make
//!     one, so it cannot become a password.)

const std = @import("std");
const ids = @import("ids.zig");
const scope_mod = @import("scope.zig");
const store_mod = @import("store.zig");
const value_mod = @import("value.zig");

const Io = std.Io;
const Dir = std.Io.Dir;
const DeviceId = ids.DeviceId;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const creds_file = "creds.json";

/// Bytes of randomness in an issued secret. 32 bytes is 256 bits; the hex
/// form is 64 characters, comfortably over `server.min_public_token_len`.
pub const secret_bytes = 32;
/// Hex characters in an issued secret.
pub const secret_hex_len = secret_bytes * 2;

/// A hard ceiling, so a realm directory cannot be grown without bound by
/// something that can call `issue`. Well above any plausible device count for
/// one realm; a deployment past this wants more than one realm anyway.
pub const max_credentials: usize = 4096;

pub const Error = error{
    /// `max_credentials` reached.
    TooManyCredentials,
    /// The id is already in use.
    DuplicateCredential,
    InvalidCredentialId,
    InvalidScope,
} || std.mem.Allocator.Error;

pub const Entry = struct {
    /// Operator-chosen, unique, and the handle used to revoke. Never secret.
    id: []const u8,
    /// SHA-256 of the secret.
    hash: [32]u8,
    /// Scope subtree this credential grants. Empty means the whole realm's
    /// data — but never realm AUTHORITY; see `grantsRealmAuthority`.
    scope: []const u8,
    /// Free text for the operator: "ada's phone", "ward tablet 3".
    label: []const u8,
    /// When set, the credential is only accepted from this device id. Stops a
    /// copied secret working from somewhere else, which is the difference
    /// between a leak that is contained and one that is not.
    device: ?DeviceId,
    /// Refuse every write made on this connection.
    read_only: bool,
    /// Allow this credential to push ops ATTRIBUTED TO OTHER DEVICES.
    ///
    /// Off by default, and that default is the point. An op carries the device
    /// that wrote it, and a relay legitimately forwards ops from devices it
    /// has never met — that is how a third replica's writes reach a server
    /// through a phone. But for an ordinary device credential the same
    /// freedom means a phone can write history in another phone's name, and
    /// worse: op identity is (device, dev_seq), so a phone can burn through
    /// another device's sequence numbers and have that device's real writes
    /// silently de-duplicated away as "already seen".
    ///
    /// So: a credential writes its own ops unless an operator says otherwise.
    /// The realm token is unaffected — it is the operator's own credential and
    /// has no device identity to confine it to, which is exactly why a
    /// server-to-server replica uses it.
    may_forward: bool,
    /// Revoked credentials are KEPT, not deleted. The id stays spoken for, so
    /// it cannot be reissued to a different device and quietly inherit the
    /// old one's place in an audit trail.
    revoked: bool,
    created_ms: u64,
    /// Last successful authentication, so an operator can find credentials
    /// that nothing uses any more.
    last_seen_ms: u64,
    /// Wall-clock millisecond at which this stops being accepted. Zero means
    /// never — which is a deliberate default for the realm's own devices, and
    /// the wrong default for anything else.
    expires_ms: u64 = 0,

    /// Past its expiry at `now_ms`.
    ///
    /// `now_ms` of zero — an uninitialised clock, a test that does not care —
    /// expires nothing. A credential must never stop working because a caller
    /// forgot to pass the time.
    pub fn isExpired(self: Entry, now_ms: u64) bool {
        if (self.expires_ms == 0 or now_ms == 0) return false;
        return now_ms >= self.expires_ms;
    }

    /// Milliseconds left, or null when it never expires. Zero once it has.
    pub fn msLeft(self: Entry, now_ms: u64) ?u64 {
        if (self.expires_ms == 0) return null;
        if (now_ms >= self.expires_ms) return 0;
        return self.expires_ms - now_ms;
    }

    /// Neither revoked nor expired.
    pub fn usable(self: Entry, now_ms: u64) bool {
        return !self.revoked and !self.isExpired(now_ms);
    }

    /// Always false. A credential grants data, never operator authority.
    ///
    /// The realm token bypasses the membership gate and is what a consumer
    /// group requires, because it is the operator's own credential. A device
    /// credential must not inherit that just because its scope is empty, or
    /// "give this phone the whole realm" would silently also mean "let this
    /// phone skip membership and retire consumer groups".
    pub fn grantsRealmAuthority(_: Entry) bool {
        return false;
    }
};

pub const Set = struct {
    allocator: std.mem.Allocator,
    io: Io,
    /// Realm directory. Borrowed, not owned.
    dir: []const u8,
    entries: std.ArrayList(Entry) = .empty,
    /// Size and mtime of the file as last read, so a running server can notice
    /// `hkm sync device issue` without being restarted. See `reloadIfChanged`.
    seen_size: u64 = 0,
    seen_mtime: Io.Timestamp = .{ .nanoseconds = 0 },
    loaded: bool = false,

    pub fn init(allocator: std.mem.Allocator, io: Io, dir: []const u8) Set {
        return .{ .allocator = allocator, .io = io, .dir = dir };
    }

    pub fn deinit(self: *Set) void {
        self.clear();
        self.entries.deinit(self.allocator);
    }

    fn clear(self: *Set) void {
        for (self.entries.items) |e| {
            self.allocator.free(e.id);
            self.allocator.free(e.scope);
            self.allocator.free(e.label);
        }
        self.entries.clearRetainingCapacity();
    }

    pub fn count(self: *const Set) usize {
        return self.entries.items.len;
    }

    pub fn liveCount(self: *const Set) usize {
        var n: usize = 0;
        for (self.entries.items) |e| if (!e.revoked) {
            n += 1;
        };
        return n;
    }

    /// Not revoked, but past its expiry: the set an operator should clean up,
    /// and the set that explains a device that has quietly stopped syncing.
    pub fn expiredCount(self: *const Set, now_ms: u64) usize {
        var n: usize = 0;
        for (self.entries.items) |e| if (!e.revoked and e.isExpired(now_ms)) {
            n += 1;
        };
        return n;
    }

    /// Not revoked, not expired: what will actually authenticate right now.
    pub fn usableCount(self: *const Set, now_ms: u64) usize {
        var n: usize = 0;
        for (self.entries.items) |e| if (e.usable(now_ms)) {
            n += 1;
        };
        return n;
    }

    pub fn find(self: *Set, id: []const u8) ?*Entry {
        for (self.entries.items) |*e| {
            if (std.mem.eql(u8, e.id, id)) return e;
        }
        return null;
    }

    /// Mint a new secret for `id`. Returns the secret as hex; it is the only
    /// time it exists anywhere, because only its hash is kept.
    ///
    /// The caller owns the returned slice.
    pub fn issue(
        self: *Set,
        id: []const u8,
        opts: struct {
            scope: []const u8 = "",
            label: []const u8 = "",
            device: ?DeviceId = null,
            read_only: bool = false,
            may_forward: bool = false,
            now_ms: u64 = 0,
            /// Absolute wall-clock millisecond. Zero never expires.
            expires_ms: u64 = 0,
        },
    ) ![]u8 {
        ids.validateName(id) catch return error.InvalidCredentialId;
        if (opts.scope.len > 0) scope_mod.validate(opts.scope) catch return error.InvalidScope;
        if (self.entries.items.len >= max_credentials) return error.TooManyCredentials;
        if (self.find(id) != null) return error.DuplicateCredential;

        var raw: [secret_bytes]u8 = undefined;
        self.io.random(&raw);
        const secret = try self.allocator.alloc(u8, secret_hex_len);
        errdefer self.allocator.free(secret);
        _ = std.fmt.bufPrint(secret, "{x}", .{&raw}) catch unreachable;

        const id_copy = try self.allocator.dupe(u8, id);
        errdefer self.allocator.free(id_copy);
        const scope_copy = try self.allocator.dupe(u8, opts.scope);
        errdefer self.allocator.free(scope_copy);
        const label_copy = try self.allocator.dupe(u8, opts.label);
        errdefer self.allocator.free(label_copy);

        var hash: [32]u8 = undefined;
        Sha256.hash(secret, &hash, .{});

        try self.entries.append(self.allocator, .{
            .id = id_copy,
            .hash = hash,
            .scope = scope_copy,
            .label = label_copy,
            .device = opts.device,
            .read_only = opts.read_only,
            .may_forward = opts.may_forward,
            .revoked = false,
            .created_ms = opts.now_ms,
            .last_seen_ms = 0,
            .expires_ms = opts.expires_ms,
        });
        try self.save();
        return secret;
    }

    /// Returns false when there is no such credential, or it was already
    /// revoked — so a caller can tell "done" from "nothing to do".
    pub fn revoke(self: *Set, id: []const u8) !bool {
        const e = self.find(id) orelse return false;
        if (e.revoked) return false;
        e.revoked = true;
        try self.save();
        return true;
    }

    /// What a presented secret amounts to.
    ///
    /// `expired` is reported separately from `no_match` so a device can be
    /// told "your credential ran out" instead of "token rejected" — the
    /// difference between an operator who knows to issue a new one and an
    /// afternoon spent looking for a network fault. It reveals that the
    /// presented secret WAS once valid, which is information; the holder
    /// already has the 32 bytes, so it is information they are not short of,
    /// and nothing is said about scope, device or label.
    pub const Verdict = union(enum) {
        /// Nothing matched, or the match is revoked, or it is bound to another
        /// device. One answer for all three on purpose.
        no_match,
        expired: *Entry,
        ok: *Entry,
    };

    /// Match a presented secret as of `now_ms`.
    ///
    /// Every entry is compared in constant time and the loop does NOT break
    /// early on a match, so the time taken depends on how many credentials
    /// exist and not on which one matched or how far down the list it sits. An
    /// early return would leak the position of a valid credential.
    pub fn verify(self: *Set, secret: []const u8, device: DeviceId, now_ms: u64) Verdict {
        if (secret.len == 0) return .no_match;
        var presented: [32]u8 = undefined;
        Sha256.hash(secret, &presented, .{});

        var found: ?*Entry = null;
        var lapsed: ?*Entry = null;
        for (self.entries.items) |*e| {
            const same = std.crypto.timing_safe.eql([32]u8, e.hash, presented);
            if (same and !e.revoked) {
                if (e.device) |bound| {
                    if (bound.raw != device.raw) continue;
                }
                if (e.isExpired(now_ms)) {
                    if (lapsed == null) lapsed = e;
                } else if (found == null) found = e;
            }
        }
        // A usable match wins over a lapsed one, so re-issuing under the same
        // secret could never be shadowed by its own history.
        if (found) |e| return .{ .ok = e };
        if (lapsed) |e| return .{ .expired = e };
        return .no_match;
    }

    /// Push an expiry out, or remove it with `expires_ms` of zero.
    ///
    /// Works on a credential that has ALREADY lapsed — which is the common
    /// case, since the way an operator learns an expiry exists is that
    /// something stopped working. Revocation is permanent; expiry is not, and
    /// collapsing the two would mean every renewal needed a new secret
    /// distributed to the device.
    pub fn renew(self: *Set, id: []const u8, expires_ms: u64) !bool {
        const e = self.find(id) orelse return false;
        // A revoked credential is not renewed back into service. Revocation
        // means "this secret is out of circulation", usually because it left
        // the building, and reviving it with a date change would make
        // `revoke` a thing that can be undone by accident.
        if (e.revoked) return false;
        e.expires_ms = expires_ms;
        try self.save();
        return true;
    }

    /// Mint a NEW secret for an existing credential, keeping its id, scope,
    /// device binding and read-only flag.
    ///
    /// The id is the thing an audit trail and a `--device` pin are written
    /// against, so rotating a leaked secret must not force a new one.
    /// `revoke` + `issue` cannot do this: a revoked id stays spoken for,
    /// deliberately, so that it cannot be handed to a different device and
    /// inherit the old one's place in the trail.
    ///
    /// The caller owns the returned slice. The old secret stops working the
    /// moment this returns.
    pub fn rotate(self: *Set, id: []const u8, now_ms: u64) !?[]u8 {
        const e = self.find(id) orelse return null;
        if (e.revoked) return null;

        var raw: [secret_bytes]u8 = undefined;
        self.io.random(&raw);
        const secret = try self.allocator.alloc(u8, secret_hex_len);
        errdefer self.allocator.free(secret);
        _ = std.fmt.bufPrint(secret, "{x}", .{&raw}) catch unreachable;

        // The hash is replaced only once the new secret exists, so a failed
        // allocation leaves the credential working rather than locked out.
        Sha256.hash(secret, &e.hash, .{});
        e.last_seen_ms = 0;
        _ = now_ms;
        try self.save();
        return secret;
    }

    /// Record a successful authentication. Best effort: a realm on a
    /// read-only filesystem still authenticates, it just cannot keep the
    /// timestamp.
    pub fn touch(self: *Set, e: *Entry, now_ms: u64) void {
        if (e.isExpired(now_ms)) return;
        // Written at most once a minute per credential. A write per hello
        // would turn every reconnect into an fsync, and the field only exists
        // so an operator can spot a credential nothing uses.
        if (now_ms > e.last_seen_ms and now_ms - e.last_seen_ms < 60_000) return;
        e.last_seen_ms = now_ms;
        self.save() catch {};
    }

    // ── persistence ──────────────────────────────────────────────────────

    pub fn load(self: *Set) !void {
        self.loaded = true;
        const path = try std.fs.path.join(self.allocator, &.{ self.dir, creds_file });
        defer self.allocator.free(path);
        const raw = Dir.cwd().readFileAlloc(self.io, path, self.allocator, .limited(8 << 20)) catch {
            // No file is the normal state of a realm that uses only a realm
            // token. Not an error, and not a reason to refuse to serve.
            return;
        };
        defer self.allocator.free(raw);
        self.noteStat();

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const parsed = std.json.parseFromSliceLeaky(
            std.json.Value,
            arena.allocator(),
            raw,
            .{},
        ) catch return;
        const obj = switch (parsed) {
            .object => |o| o,
            else => return,
        };

        self.clear();
        var it = obj.iterator();
        while (it.next()) |kv| {
            const id = kv.key_ptr.*;
            ids.validateName(id) catch continue;
            const f = switch (kv.value_ptr.*) {
                .object => |o| o,
                else => continue,
            };
            // A row with no usable hash is skipped rather than defaulted: a
            // credential that cannot be verified must never become one that
            // matches something.
            const hash_hex = switch (f.get("hash") orelse continue) {
                .string => |t| t,
                else => continue,
            };
            if (hash_hex.len != 64) continue;
            var hash: [32]u8 = undefined;
            _ = std.fmt.hexToBytes(&hash, hash_hex) catch continue;

            const scope_text = if (f.get("scope")) |v| switch (v) {
                .string => |t| t,
                else => "",
            } else "";
            if (scope_text.len > 0) scope_mod.validate(scope_text) catch continue;
            const label = if (f.get("label")) |v| switch (v) {
                .string => |t| t,
                else => "",
            } else "";
            var device: ?DeviceId = null;
            if (f.get("device")) |v| switch (v) {
                .string => |t| device = DeviceId.parse(t) catch null,
                else => {},
            };

            const id_copy = try self.allocator.dupe(u8, id);
            const scope_copy = try self.allocator.dupe(u8, scope_text);
            const label_copy = try self.allocator.dupe(u8, label);
            try self.entries.append(self.allocator, .{
                .id = id_copy,
                .hash = hash,
                .scope = scope_copy,
                .label = label_copy,
                .device = device,
                .read_only = jsonBool(f, "read_only", false),
                .may_forward = jsonBool(f, "may_forward", false),
                .revoked = jsonBool(f, "revoked", false),
                .created_ms = jsonU64(f, "created_ms"),
                .last_seen_ms = jsonU64(f, "last_seen_ms"),
                .expires_ms = jsonU64(f, "expires_ms"),
            });
        }
    }

    /// Re-read the file if it has changed on disk since the last read.
    ///
    /// This is what makes `hkm sync device issue` and `… revoke` take effect
    /// on a RUNNING server. Without it an operator revoking a lost phone
    /// would have to restart the realm — exactly the moment when a restart is
    /// least welcome — and would have no way to know that was required.
    ///
    /// Called on the hello path, which happens once per connection, so the
    /// cost is one stat per connection.
    pub fn reloadIfChanged(self: *Set) void {
        if (!self.loaded) {
            self.load() catch {};
            return;
        }
        const path = std.fs.path.join(self.allocator, &.{ self.dir, creds_file }) catch return;
        defer self.allocator.free(path);
        const st = Dir.cwd().statFile(self.io, path, .{}) catch {
            // The file was removed. Every credential is gone with it, which is
            // a blunt but legitimate way to revoke the lot.
            if (self.entries.items.len > 0) {
                self.clear();
                self.seen_size = 0;
                self.seen_mtime = .{ .nanoseconds = 0 };
            }
            return;
        };
        if (st.size == self.seen_size and
            st.mtime.nanoseconds == self.seen_mtime.nanoseconds) return;
        self.load() catch {};
    }

    fn noteStat(self: *Set) void {
        const path = std.fs.path.join(self.allocator, &.{ self.dir, creds_file }) catch return;
        defer self.allocator.free(path);
        const st = Dir.cwd().statFile(self.io, path, .{}) catch return;
        self.seen_size = st.size;
        self.seen_mtime = st.mtime;
    }

    pub fn save(self: *Set) !void {
        const a = self.allocator;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(a);

        try out.appendSlice(a, "{\n");
        for (self.entries.items, 0..) |e, i| {
            try out.appendSlice(a, "  ");
            try value_mod.appendJsonString(a, &out, e.id);
            try out.appendSlice(a, ": {\"hash\": \"");
            try out.print(a, "{x}", .{&e.hash});
            try out.appendSlice(a, "\", \"scope\": ");
            try value_mod.appendJsonString(a, &out, e.scope);
            try out.appendSlice(a, ", \"label\": ");
            try value_mod.appendJsonString(a, &out, e.label);
            try out.appendSlice(a, ", \"device\": ");
            if (e.device) |d| {
                var hex: [16]u8 = undefined;
                try value_mod.appendJsonString(a, &out, d.text(&hex));
            } else {
                try out.appendSlice(a, "null");
            }
            try out.print(a, ", \"read_only\": {s}, \"may_forward\": {s}, \"revoked\": {s}", .{
                if (e.read_only) "true" else "false",
                if (e.may_forward) "true" else "false",
                if (e.revoked) "true" else "false",
            });
            try out.print(
                a,
                ", \"created_ms\": {d}, \"last_seen_ms\": {d}, \"expires_ms\": {d}}}",
                .{ e.created_ms, e.last_seen_ms, e.expires_ms },
            );
            if (i + 1 < self.entries.items.len) try out.appendSlice(a, ",");
            try out.appendSlice(a, "\n");
        }
        try out.appendSlice(a, "}\n");
        try store_mod.writeFileAtomicIn(a, self.io, self.dir, creds_file, out.items);
        self.noteStat();
    }
};

fn jsonBool(obj: std.json.ObjectMap, key: []const u8, dflt: bool) bool {
    const v = obj.get(key) orelse return dflt;
    return switch (v) {
        .bool => |b| b,
        else => dflt,
    };
}

fn jsonU64(obj: std.json.ObjectMap, key: []const u8) u64 {
    const v = obj.get(key) orelse return 0;
    return switch (v) {
        .integer => |i| if (i < 0) 0 else @intCast(i),
        else => 0,
    };
}

// ───────────────────────────── tests ─────────────────────────────

const testing = std.testing;

const Harness = struct {
    allocator: std.mem.Allocator,
    threaded: *Io.Threaded,
    io: Io,
    dir: []const u8,

    fn create(allocator: std.mem.Allocator, tag: []const u8) !Harness {
        const threaded = try allocator.create(Io.Threaded);
        threaded.* = .init(allocator, .{});
        const io = threaded.io();
        const dir = try std.fmt.allocPrint(allocator, ".zig-cache/creds-test-{s}", .{tag});
        Dir.cwd().deleteTree(io, dir) catch {};
        try Dir.cwd().createDirPath(io, dir);
        return .{ .allocator = allocator, .threaded = threaded, .io = io, .dir = dir };
    }

    fn deinit(self: *Harness) void {
        Dir.cwd().deleteTree(self.io, self.dir) catch {};
        self.allocator.free(self.dir);
        self.threaded.deinit();
        self.allocator.destroy(self.threaded);
    }
};

test "the secret is not recoverable from what is stored" {
    const a = testing.allocator;
    var h = try Harness.create(a, "hash");
    defer h.deinit();

    var set = Set.init(a, h.io, h.dir);
    defer set.deinit();
    const secret = try set.issue("phone", .{});
    defer a.free(secret);

    // The whole point: the file on disk must not contain the credential.
    const path = try std.fs.path.join(a, &.{ h.dir, creds_file });
    defer a.free(path);
    const raw = try Dir.cwd().readFileAlloc(h.io, path, a, .limited(1 << 20));
    defer a.free(raw);
    try testing.expect(std.mem.indexOf(u8, raw, secret) == null);
    // And the hash IS there, so the absence above is not just an empty file.
    try testing.expect(std.mem.indexOf(u8, raw, "hash") != null);
}

test "a credential survives a reload, and a revoked one stays revoked" {
    const a = testing.allocator;
    var h = try Harness.create(a, "reload");
    defer h.deinit();

    var secret: []u8 = undefined;
    {
        var set = Set.init(a, h.io, h.dir);
        defer set.deinit();
        secret = try set.issue("tablet", .{
            .scope = "acme.clinic",
            .label = "ward 3",
            .read_only = true,
            .device = .{ .raw = 0xabc },
        });
        // Freed rather than discarded: `issue` hands the caller the only copy
        // of the secret, so dropping it on the floor is a leak.
        const doomed = try set.issue("gone", .{});
        a.free(doomed);
        try testing.expect(try set.revoke("gone"));
    }
    defer a.free(secret);

    var reread = Set.init(a, h.io, h.dir);
    defer reread.deinit();
    try reread.load();
    try testing.expectEqual(@as(usize, 2), reread.count());
    try testing.expectEqual(@as(usize, 1), reread.liveCount());

    const e = switch (reread.verify(secret, .{ .raw = 0xabc }, 1000)) {
        .ok => |p| p,
        else => return error.TestUnexpectedResult,
    };
    try testing.expectEqualStrings("acme.clinic", e.scope);
    try testing.expectEqualStrings("ward 3", e.label);
    try testing.expect(e.read_only);
    try testing.expect(!e.grantsRealmAuthority());

    // The revoked one is still listed — ids are never freed for reuse — but
    // it authenticates nothing.
    const dead = reread.find("gone") orelse return error.TestUnexpectedResult;
    try testing.expect(dead.revoked);
    try testing.expectError(error.DuplicateCredential, reread.issue("gone", .{}));
}

test "verify refuses the wrong secret, a revoked one, and the wrong device" {
    const a = testing.allocator;
    var h = try Harness.create(a, "verify");
    defer h.deinit();

    var set = Set.init(a, h.io, h.dir);
    defer set.deinit();
    const free_secret = try set.issue("roaming", .{});
    defer a.free(free_secret);
    const pinned = try set.issue("pinned", .{ .device = .{ .raw = 5 } });
    defer a.free(pinned);

    const now: u64 = 1_000_000;
    try testing.expect(set.verify(free_secret, .{ .raw = 1 }, now) == .ok);
    try testing.expect(set.verify(free_secret, .{ .raw = 2 }, now) == .ok);

    try testing.expect(set.verify(pinned, .{ .raw = 5 }, now) == .ok);
    try testing.expect(set.verify(pinned, .{ .raw = 6 }, now) == .no_match);

    try testing.expect(set.verify("", .{ .raw = 1 }, now) == .no_match);
    try testing.expect(set.verify("not-a-secret", .{ .raw = 1 }, now) == .no_match);
    // A near miss: the right length and alphabet, one character different.
    const near = try a.dupe(u8, free_secret);
    defer a.free(near);
    near[0] = if (near[0] == 'a') 'b' else 'a';
    try testing.expect(set.verify(near, .{ .raw = 1 }, now) == .no_match);

    try testing.expect(try set.revoke("roaming"));
    // A revoked credential reads as no match, NOT as expired: an attacker
    // holding a withdrawn secret learns nothing about why it stopped.
    try testing.expect(set.verify(free_secret, .{ .raw = 1 }, now) == .no_match);
}

test "an expired credential is refused, and says so" {
    const a = testing.allocator;
    var h = try Harness.create(a, "expiry");
    defer h.deinit();

    var set = Set.init(a, h.io, h.dir);
    defer set.deinit();

    const day: u64 = 24 * 60 * 60 * 1000;
    const issued_at: u64 = 1_000_000;
    const contractor = try set.issue("contractor-tablet", .{
        .now_ms = issued_at,
        .expires_ms = issued_at + 7 * day,
    });
    defer a.free(contractor);
    const permanent = try set.issue("ward-station", .{ .now_ms = issued_at });
    defer a.free(permanent);

    const dev: DeviceId = .{ .raw = 9 };

    // Inside the window, both work.
    try testing.expect(set.verify(contractor, dev, issued_at + day) == .ok);
    try testing.expect(set.verify(permanent, dev, issued_at + day) == .ok);

    // One millisecond before, and exactly on, the expiry.
    try testing.expect(set.verify(contractor, dev, issued_at + 7 * day - 1) == .ok);
    try testing.expect(set.verify(contractor, dev, issued_at + 7 * day) == .expired);
    try testing.expect(set.verify(contractor, dev, issued_at + 30 * day) == .expired);

    // The one with no expiry is untouched by any amount of time passing.
    try testing.expect(set.verify(permanent, dev, issued_at + 3650 * day) == .ok);

    // And the counts separate the three states an operator cares about.
    const later = issued_at + 10 * day;
    try testing.expectEqual(@as(usize, 2), set.count());
    try testing.expectEqual(@as(usize, 2), set.liveCount());
    try testing.expectEqual(@as(usize, 1), set.expiredCount(later));
    try testing.expectEqual(@as(usize, 1), set.usableCount(later));

    // A caller with no clock expires nothing. A credential must not stop
    // working because the time was not passed in.
    try testing.expect(set.verify(contractor, dev, 0) == .ok);
}

test "an expiry survives a reload, and renew moves it" {
    const a = testing.allocator;
    var h = try Harness.create(a, "renew");
    defer h.deinit();

    const day: u64 = 24 * 60 * 60 * 1000;
    const t0: u64 = 5_000_000;
    var secret: []u8 = undefined;
    {
        var set = Set.init(a, h.io, h.dir);
        defer set.deinit();
        secret = try set.issue("tablet", .{ .now_ms = t0, .expires_ms = t0 + day });
    }
    defer a.free(secret);

    var set = Set.init(a, h.io, h.dir);
    defer set.deinit();
    try set.load();
    const e = set.find("tablet") orelse return error.TestUnexpectedResult;
    try testing.expectEqual(t0 + day, e.expires_ms);
    try testing.expectEqual(@as(?u64, day), e.msLeft(t0));
    try testing.expectEqual(@as(?u64, 0), e.msLeft(t0 + 2 * day));

    // Lapsed, then renewed — on the SAME secret. The device is not visited,
    // because the only thing that was wrong was the date.
    try testing.expect(set.verify(secret, .{ .raw = 1 }, t0 + 2 * day) == .expired);
    try testing.expect(try set.renew("tablet", t0 + 30 * day));
    try testing.expect(set.verify(secret, .{ .raw = 1 }, t0 + 2 * day) == .ok);

    // Renewing to zero removes the expiry altogether.
    try testing.expect(try set.renew("tablet", 0));
    try testing.expectEqual(@as(?u64, null), set.find("tablet").?.msLeft(t0));

    // It reached the disk, not just the list.
    var reread = Set.init(a, h.io, h.dir);
    defer reread.deinit();
    try reread.load();
    try testing.expectEqual(@as(u64, 0), reread.find("tablet").?.expires_ms);

    // A revoked credential is not renewed back into service.
    try testing.expect(try set.revoke("tablet"));
    try testing.expect(!try set.renew("tablet", t0 + 90 * day));
    try testing.expect(!try set.renew("no-such-thing", t0 + 90 * day));
}

test "rotate replaces the secret and keeps everything else" {
    const a = testing.allocator;
    var h = try Harness.create(a, "rotate");
    defer h.deinit();

    var set = Set.init(a, h.io, h.dir);
    defer set.deinit();

    const bound: DeviceId = .{ .raw = 0x1234 };
    const old = try set.issue("ward-tablet", .{
        .scope = "acme.clinic.ward3",
        .label = "ward 3 tablet",
        .device = bound,
        .read_only = true,
        .now_ms = 1000,
        .expires_ms = 90_000,
    });
    defer a.free(old);

    const new = (try set.rotate("ward-tablet", 2000)) orelse return error.TestUnexpectedResult;
    defer a.free(new);
    try testing.expect(!std.mem.eql(u8, old, new));
    try testing.expectEqual(@as(usize, secret_hex_len), new.len);

    // The leaked secret is dead the moment the new one exists.
    try testing.expect(set.verify(old, bound, 2000) == .no_match);
    try testing.expect(set.verify(new, bound, 2000) == .ok);

    // The id, and everything written against it, is untouched: the scope, the
    // device pin, the read-only flag and the expiry.
    const e = set.find("ward-tablet") orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("acme.clinic.ward3", e.scope);
    try testing.expectEqualStrings("ward 3 tablet", e.label);
    try testing.expectEqual(bound.raw, e.device.?.raw);
    try testing.expect(e.read_only);
    try testing.expectEqual(@as(u64, 90_000), e.expires_ms);
    try testing.expectEqual(@as(usize, 1), set.count());
    // Still pinned, so the new secret is no more portable than the old.
    try testing.expect(set.verify(new, .{ .raw = 0x9999 }, 2000) == .no_match);

    // It reached the disk.
    var reread = Set.init(a, h.io, h.dir);
    defer reread.deinit();
    try reread.load();
    try testing.expect(reread.verify(new, bound, 2000) == .ok);
    try testing.expect(reread.verify(old, bound, 2000) == .no_match);

    // Nothing to rotate, and nothing revoked gets rotated back to life.
    try testing.expect((try set.rotate("absent", 2000)) == null);
    try testing.expect(try set.revoke("ward-tablet"));
    try testing.expect((try set.rotate("ward-tablet", 2000)) == null);
}

test "issue validates its inputs" {
    const a = testing.allocator;
    var h = try Harness.create(a, "validate");
    defer h.deinit();

    var set = Set.init(a, h.io, h.dir);
    defer set.deinit();

    try testing.expectError(error.InvalidCredentialId, set.issue("", .{}));
    try testing.expectError(error.InvalidCredentialId, set.issue("has space", .{}));
    try testing.expectError(error.InvalidScope, set.issue("ok", .{ .scope = "a..b" }));
    try testing.expectEqual(@as(usize, 0), set.count());

    const s = try set.issue("ok", .{});
    defer a.free(s);
    try testing.expectEqual(secret_hex_len, s.len);
    // Hex only, so it survives every shell, env file and JSON body it will be
    // pasted into.
    for (s) |c| try testing.expect(std.ascii.isHex(c));
}

test "a corrupt row is skipped rather than trusted" {
    const a = testing.allocator;
    var h = try Harness.create(a, "corrupt");
    defer h.deinit();

    // A row with no hash, a row with a short hash, and one good row. The bad
    // two must not become credentials that match something: a verifier that
    // cannot be read has to authenticate nothing at all.
    const body =
        \\{
        \\  "nohash": {"scope": "", "revoked": false},
        \\  "shorthash": {"hash": "abcd", "revoked": false},
        \\  "good": {"hash": "0000000000000000000000000000000000000000000000000000000000000000"}
        \\}
    ;
    try store_mod.writeFileAtomicIn(a, h.io, h.dir, creds_file, body);

    var set = Set.init(a, h.io, h.dir);
    defer set.deinit();
    try set.load();
    try testing.expectEqual(@as(usize, 1), set.count());
    try testing.expect(set.find("good") != null);
    try testing.expect(set.find("nohash") == null);
    try testing.expect(set.find("shorthash") == null);
}
