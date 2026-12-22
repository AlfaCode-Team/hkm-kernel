//! cloud.zig — the managed-cloud control plane for hkmsync.
//!
//! One host, many realms. The engine serves ONE realm per `Store` and per
//! `Server`. This file owns a set of them on one machine and gives an operator
//! the verbs a hosted product has: provision, suspend, resume, archive, a
//! two-step delete, device credentials, and usage.
//!
//! WHAT IS ON DISK, AND WHO OWNS IT
//!     <root>/registry.json      the realm table — owned by the control plane,
//!                               never inside a realm
//!     <root>/host.key          32 random bytes; derives each realm's internal
//!                               sync token (see `realmToken`)
//!     <root>/realms/<slug>/    one ordinary realm directory per realm
//!
//! THE SYNC PORT OF A REALM
//!     Each realm owns one loopback TCP port, recorded in the registry on its
//!     first open and kept for life. The port is stable across eviction, so a
//!     front proxy can map a hostname to it once. When the realm is not being
//!     served, the port is held by a REFUSER instead of a `Server`: a small
//!     listener that answers the first line with a named reason
//!     (`realm_suspended`, `realm_archived`, `realm_loading`) rather than the
//!     kernel's bare connection refusal. A refuser for an active realm that was
//!     evicted loads it on the first connection, and the client retries.
//!
//! RESIDENT MEMORY — THE ARITHMETIC
//!     The engine reads a realm's whole oplog into memory at open (`Log.bytes`)
//!     and indexes it (`Log.entries`, `Log.index`, `Store.doc_index`). Measured
//!     on this machine (release build, smp_allocator): a 500k-op log is ~47 MB
//!     on disk and ~93 MiB resident, which is 2.1x the file size. That factor
//!     is `resident_permille` below. The host's ceiling is therefore a sum over
//!     OPEN realms of 2.1 * oplog bytes:
//!         default ceiling 1 GiB  ->  1 GiB / 2.1  ~=  488 MiB of oplog, total
//!         one 512 MiB quota realm open  ->  512 MiB * 2.1  ~=  1.05 GiB resident
//!     A realm whose own estimate exceeds the ceiling cannot be opened at all
//!     and is refused with `RealmTooLarge`. The admission check uses the file
//!     size at the moment of opening; a realm that grows while open is only
//!     re-accounted at the next admission (see `admit`).
//!
//! EVICTION
//!     Open realms are kept in least-recently-used order. Admitting a realm
//!     evicts the coldest open realm that has NO live sync connection, until
//!     the sum fits. A realm with a connection is never evicted, because the
//!     connection task holds pointers into its store. If nothing can be
//!     evicted the caller gets `HostFull` and is told so.
//!
//! TWO TOKENS, NEVER INTERCHANGEABLE
//!     The OPERATOR token authenticates the operator API and nothing else. It
//!     is held as a SHA-256 digest. A realm's sync credentials live in that
//!     realm's `creds.json` as SHA-256 digests too. The two sets are never
//!     consulted by each other's listener, so neither is accepted on the other
//!     surface; the tests prove both directions.
//!
//! WHAT THIS FILE IS NOT
//!     Not a process supervisor, not a router by hostname, not TLS. The
//!     operator listener and every sync port bind loopback only; a terminator
//!     in front is the deployment shape, and INTEGRATION.md says so.

const std = @import("std");
const ids = @import("ids.zig");
const store_mod = @import("store.zig");
const server_mod = @import("server.zig");
const creds_mod = @import("creds.zig");
const http = @import("http.zig");
const proto = @import("proto.zig");
const value_mod = @import("value.zig");
const log_mod = @import("log.zig");
const client_mod = @import("client.zig");

const Io = std.Io;
const net = std.Io.net;
const Dir = std.Io.Dir;
const Store = store_mod.Store;
const Server = server_mod.Server;
const DeviceId = ids.DeviceId;
const Sha256 = std.crypto.hash.sha2.Sha256;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;

pub const registry_file = "registry.json";
pub const host_key_file = "host.key";
pub const realms_subdir = "realms";
pub const lock_file_name = "lock";
pub const registry_format: i64 = 1;

/// Measured resident bytes per on-disk byte of an open realm, in permille.
/// 2.1x. See the arithmetic at the top of this file.
pub const resident_permille: u64 = 2100;
pub const default_resident_ceiling: u64 = 1 << 30;
pub const default_max_log_bytes: u64 = 64 << 20;
pub const default_max_devices: u32 = 1000;
/// Time a marked realm is kept before `purge` will remove it: seven days.
pub const default_retention_ms: u64 = 7 * 24 * 60 * 60 * 1000;
pub const max_name_len: usize = 128;

/// Bytes of resident memory an open realm costs, for a log of `disk_bytes`.
pub fn residentBytes(disk_bytes: u64) u64 {
    return disk_bytes * resident_permille / 1000;
}

pub const State = enum { active, suspended, archived };

pub const Quota = struct {
    /// Ceiling on the oplog FILE. Enforced by the engine: an append past it
    /// is refused with `LogFull`, which is what the operator sees as a
    /// rejected write. Also the number that bounds resident memory.
    max_log_bytes: u64 = default_max_log_bytes,
    /// Ceiling on live device credentials. Enforced at `issueCredential`.
    /// NOT enforced against devices that register anonymously at `hello`;
    /// the engine has no per-store device cap. See INTEGRATION.md.
    max_devices: u32 = default_max_devices,
};

/// One realm as the registry holds it. Every string is owned by the registry
/// (or, in a `view`, by the arena the view was copied into).
pub const Realm = struct {
    /// The realm id every replica presents. Also the registry key.
    id: u64,
    name: []const u8,
    /// Directory, relative to the host root, e.g. `realms/0a1b...`.
    dir: []const u8,
    owner: []const u8,
    created_ms: u64,
    state: State,
    quota: Quota,
    /// Loopback sync port. Zero until the realm is first opened.
    port: u16 = 0,
    /// Nonzero once marked for deletion: the earliest millisecond `purge`
    /// will act. Zero means not marked.
    purge_at_ms: u64 = 0,
};

pub const CreateOptions = struct {
    name: []const u8,
    owner: []const u8 = "",
    quota: ?Quota = null,
};

pub const Usage = struct {
    id: u64,
    state: State,
    /// "server" when a sync listener is serving, "refuser" when the port is
    /// held by a named refusal, "none" when no port has been assigned.
    listener: []const u8,
    ops: usize,
    /// Oplog file bytes on disk. What the quota bounds.
    bytes: u64,
    /// `residentBytes(bytes)`, the figure the host ceiling sums.
    resident_bytes: u64,
    resident_ceiling: u64,
    devices: usize,
    /// Newest HLC wall time the engine has seen, or a device's last sighting.
    last_activity_ms: u64,
    /// Live sync connections on this realm's server.
    connections: u32,
    credentials_live: usize,
};

/// A credential as an operator may see it: never the secret, never the hash.
pub const CredView = struct {
    id: []const u8,
    label: []const u8,
    scope: []const u8,
    device: ?DeviceId,
    read_only: bool,
    may_forward: bool,
    revoked: bool,
    created_ms: u64,
    last_seen_ms: u64,
    expires_ms: u64,
};

pub const IssueOptions = struct {
    id: []const u8,
    label: []const u8 = "",
    scope: []const u8 = "",
    device: ?DeviceId = null,
    read_only: bool = false,
    may_forward: bool = false,
    /// Absolute wall-clock millisecond. Zero never expires.
    expires_ms: u64 = 0,
};

pub const Options = struct {
    /// The operator's token. At least `server_mod.min_public_token_len` bytes.
    /// Only its SHA-256 is kept.
    operator_token: []const u8,
    resident_ceiling: u64 = default_resident_ceiling,
    default_quota: Quota = .{},
    delete_retention_ms: u64 = default_retention_ms,
    /// fsync policy for every realm's oplog. `.always` in production.
    sync: log_mod.SyncMode = .always,
    log: ?server_mod.LogFn = null,
};

/// Why a port is held by a refuser instead of a server.
const Reason = enum { suspended, archived, not_loaded };

/// One realm held open in memory: its store, and a server when it is serving.
/// Heap-allocated and never moved, because the server and the group hold
/// pointers into it.
const Loaded = struct {
    id: u64,
    store: *Store,
    server: ?*Server = null,
    group: Io.Group = .init,
    last_used: u64 = 0,
    /// The internal sync token the server checks. Lives here so the slice the
    /// server keeps in its options stays valid for the server's lifetime.
    token_buf: [64]u8 = @splat(0),
};

/// Holds a realm's port while the realm is not served.
const Refuser = struct {
    host: *Host,
    allocator: std.mem.Allocator,
    io: Io,
    id: u64,
    reason: Reason,
    listener: net.Server,
    closed: bool = false,
    stopping: bool = false,
    /// The accept loop ALONE. Separate from `work_group` because `stop()` has
    /// to await it while the host lock is held, and that is only safe for a
    /// task that never asks for the lock.
    accept_group: Io.Group = .init,
    /// The per-connection handlers. Awaited at `Host.close`, with the lock
    /// released, because a handler sits in `promote` waiting for it.
    work_group: Io.Group = .init,

    const Verdict = struct { code: []const u8, message: []const u8 };

    /// Give the port back. When this returns, nothing is inside `accept()` and
    /// the socket is closed, so the caller may rebind the port immediately.
    ///
    /// That guarantee is the whole point. Closing the listener out from under a
    /// blocked `accept()` is not enough: the fd number is freed while a task is
    /// still parked on it, the next socket on this port takes that number, and
    /// the loop wakes to accept connections meant for the server it was
    /// replaced by — answering a live realm's clients with `realm_loading`.
    /// Closing and then WAITING is what `stopServer` already does; this path
    /// was the one place that closed and walked away.
    ///
    /// Handlers are deliberately NOT awaited here. `handle` calls `promote`,
    /// which takes the host lock, and `stop()` runs with that lock held — most
    /// often from `startServer`, called by `promote` on this refuser's own
    /// handler task. Awaiting the handlers would deadlock against the caller,
    /// or against the task calling it.
    fn stop(self: *Refuser) void {
        if (self.stopping) return;
        self.stopping = true;
        // Close, then cancel, then wait — the order `stopServer` and
        // `Api.shutdown` already use. Closing alone is what wakes the parked
        // `accept()` on most backends; `cancel` is the second lever for the
        // ones where it does not, and only `await` makes the exit a fact.
        if (!self.closed) {
            self.closed = true;
            self.listener.deinit(self.io);
        }
        self.accept_group.cancel(self.io);
        self.accept_group.await(self.io) catch {};
    }

    fn acceptLoop(self: *Refuser) void {
        while (!self.stopping) {
            const stream = self.listener.accept(self.io) catch return;
            // `may_load = false` on the fallback: it runs on THIS task, and a
            // task the accept loop owns must never reach for the host lock.
            self.work_group.concurrent(self.io, handle, .{ self, stream, true }) catch {
                self.handle(stream, false);
            };
        }
    }

    fn handle(self: *Refuser, stream: net.Stream, may_load: bool) void {
        defer stream.close(self.io);
        var buf: [4096]u8 = undefined;
        var data: [1][]u8 = .{&buf};
        const n = stream.read(self.io, &data) catch return;
        if (n == 0) return;
        const http_style = std.mem.startsWith(u8, buf[0..n], "GET ") or
            std.mem.startsWith(u8, buf[0..n], "POST ");

        // Decided BEFORE the reply is written. For a not-loaded realm that
        // means the realm is already loading, so the retry that follows lands
        // on the server rather than back on this refuser.
        const v = self.verdict(may_load);

        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(self.allocator);
        proto.writeError(self.allocator, &line, v.code, v.message) catch return;

        var wire: std.ArrayList(u8) = .empty;
        defer wire.deinit(self.allocator);
        if (http_style) {
            http.writeResponse(self.allocator, &wire, .{
                .status = 503,
                .reason = "Service Unavailable",
                .body = line.items,
                .keep_alive = false,
            }) catch return;
        } else {
            wire.appendSlice(self.allocator, line.items) catch return;
        }

        var wbuf: [1024]u8 = undefined;
        var w = stream.writer(self.io, &wbuf);
        w.interface.writeAll(wire.items) catch return;
        w.interface.flush() catch {};
    }

    /// `may_load` is false only on the accept loop's inline fallback, which
    /// may not take the host lock. The realm then stays unloaded and the
    /// client is told to retry — which the reply already says to do.
    fn verdict(self: *Refuser, may_load: bool) Verdict {
        switch (self.reason) {
            .suspended => return .{
                .code = "realm_suspended",
                .message = "this realm is suspended by its operator",
            },
            .archived => return .{
                .code = "realm_archived",
                .message = "this realm is archived and no longer serves sync",
            },
            .not_loaded => {
                if (!may_load) return .{
                    .code = "realm_loading",
                    .message = "realm was not loaded and is loading now; retry in a moment",
                };
                self.host.promote(self.id) catch |e| return switch (e) {
                    error.HostFull => .{
                        .code = "host_full",
                        .message = "host is at its resident-memory ceiling; retry later",
                    },
                    error.RealmTooLarge => .{
                        .code = "realm_too_large",
                        .message = "realm does not fit in the host's resident-memory ceiling",
                    },
                    else => .{
                        .code = "realm_unavailable",
                        .message = "realm could not be loaded; retry later",
                    },
                };
                return .{
                    .code = "realm_loading",
                    .message = "realm was not loaded and is loading now; retry in a moment",
                };
            },
        }
    }
};

const Registry = struct {
    allocator: std.mem.Allocator,
    rows: std.ArrayList(*Realm) = .empty,

    fn find(self: *Registry, id: u64) ?*Realm {
        for (self.rows.items) |r| if (r.id == id) return r;
        return null;
    }

    fn remove(self: *Registry, row: *Realm) void {
        for (self.rows.items, 0..) |r, i| {
            if (r == row) {
                _ = self.rows.swapRemove(i);
                break;
            }
        }
        freeRealm(self.allocator, row);
    }

    fn deinit(self: *Registry) void {
        for (self.rows.items) |r| freeRealm(self.allocator, r);
        self.rows.deinit(self.allocator);
    }
};

fn freeRealm(a: std.mem.Allocator, r: *Realm) void {
    a.free(r.name);
    a.free(r.dir);
    a.free(r.owner);
    a.destroy(r);
}

/// The control plane. Heap-allocated by `open`: refusers hold a pointer to it.
pub const Host = struct {
    allocator: std.mem.Allocator,
    io: Io,
    root: []u8,
    options: Options,
    operator_hash: [32]u8,
    realm_key: [32]u8,
    registry: Registry,
    loaded: std.ArrayList(*Loaded) = .empty,
    refusers: std.ArrayList(*Refuser) = .empty,
    /// Guards every field above. Server tasks never take it, so holding it
    /// while stopping a server cannot deadlock against a connection.
    mutex: Io.Mutex = .init,
    tick: u64 = 0,
    closing: bool = false,
    /// Holds `<root>/lock` for the life of the host.
    lock_file: ?Io.File = null,
    /// Test hook. When set, the control plane's clock reads this instead of
    /// the wall clock, so retention can be crossed without sleeping. The
    /// engine's own clocks are not affected.
    clock_ms: ?u64 = null,

    pub fn open(allocator: std.mem.Allocator, io: Io, root: []const u8, options: Options) !*Host {
        if (options.operator_token.len < server_mod.min_public_token_len) return error.WeakOperatorToken;
        try Dir.cwd().createDirPath(io, root);
        const realms_path = try std.fs.path.join(allocator, &.{ root, realms_subdir });
        defer allocator.free(realms_path);
        try Dir.cwd().createDirPath(io, realms_path);

        // One control plane per root. Two of them would each rewrite the
        // registry from their own copy, and the second write would drop the
        // first's realms. The lock is the engine's own mechanism, in the same
        // form the realm lock takes.
        const lock_path = try std.fs.path.join(allocator, &.{ root, lock_file_name });
        defer allocator.free(lock_path);
        const realm_key = try loadOrCreateKey(allocator, io, root);
        const self = try allocator.create(Host);
        errdefer allocator.destroy(self);
        const root_copy = try allocator.dupe(u8, root);
        errdefer allocator.free(root_copy);
        const lock_file = Dir.cwd().createFile(io, lock_path, .{
            .truncate = false,
            .lock = .exclusive,
            .lock_nonblocking = true,
        }) catch |e| switch (e) {
            error.WouldBlock => return error.HostBusy,
            else => |other| return other,
        };

        var opts = options;
        opts.operator_token = "";
        self.* = .{
            .allocator = allocator,
            .io = io,
            .root = root_copy,
            .options = opts,
            .operator_hash = undefined,
            .realm_key = realm_key,
            .registry = .{ .allocator = allocator },
            .lock_file = lock_file,
        };
        Sha256.hash(options.operator_token, &self.operator_hash, .{});
        errdefer self.discard();

        try self.loadRegistry();

        // Every realm gets its listener at start, so each port answers from
        // the first moment. None of them is loaded: that waits for a connection
        // or an operator call, so a host with many realms starts with no
        // resident cost.
        for (self.registry.rows.items) |row| {
            self.reconcile(row) catch |e| self.note(.warn, "realm {s}: listener not installed: {t}", .{ row.name, e });
        }
        return self;
    }

    /// Stop everything, flush nothing further (each store is already durable
    /// per its sync mode), and free the host.
    pub fn close(self: *Host) void {
        self.lock();
        self.closing = true;
        for (self.refusers.items) |r| r.stop();
        for (self.loaded.items) |l| self.stopServer(l);
        for (self.loaded.items) |l| {
            l.store.close();
            self.allocator.destroy(l.store);
            self.allocator.destroy(l);
        }
        self.loaded.clearRetainingCapacity();
        self.unlock();

        // Awaited after the lock is released: a refuser handler may be
        // waiting for the lock in `promote`, and must be able to finish.
        // `stop()` has already awaited each accept loop, under the lock.
        for (self.refusers.items) |r| {
            r.work_group.cancel(self.io);
            r.work_group.await(self.io) catch {};
            self.allocator.destroy(r);
        }
        self.discard();
        self.allocator.free(self.root);
        self.allocator.destroy(self);
    }

    /// Frees everything `open` allocated. Safe on a partly built host.
    fn discard(self: *Host) void {
        self.loaded.deinit(self.allocator);
        self.refusers.deinit(self.allocator);
        self.registry.deinit();
        if (self.lock_file) |f| f.close(self.io);
        self.lock_file = null;
    }

    // ── public operations ────────────────────────────────────────────────

    /// Provision a realm. It is created, open, and listening when this returns.
    pub fn createRealm(self: *Host, opts: CreateOptions) !u64 {
        if (opts.name.len == 0 or opts.name.len > max_name_len) return error.InvalidName;
        if (opts.owner.len > max_name_len) return error.InvalidName;
        const quota = opts.quota orelse self.options.default_quota;
        if (quota.max_log_bytes == 0 or quota.max_devices == 0) return error.InvalidQuota;
        const max_bytes = std.math.cast(usize, quota.max_log_bytes) orelse return error.InvalidQuota;

        self.lock();
        defer self.unlock();
        try self.checkOpen();

        // Room for an empty realm first, so the new realm cannot push the host
        // over its ceiling before it is counted.
        try self.admit(residentBytes(log_mod.file_header_len), 0);

        var slug_raw: [8]u8 = undefined;
        self.io.random(&slug_raw);
        var slug_buf: [16]u8 = undefined;
        const slug = std.fmt.bufPrint(&slug_buf, "{x}", .{&slug_raw}) catch unreachable;
        const rel = try std.fmt.allocPrint(self.allocator, "{s}/{s}", .{ realms_subdir, slug });
        defer self.allocator.free(rel);
        const abs = try self.absPath(rel);
        defer self.allocator.free(abs);
        // The directory is random, so it is ours. If anything below fails it
        // is removed, and nothing is left behind that the registry does not know.
        errdefer Dir.cwd().deleteTree(self.io, abs) catch {};

        const store = try self.allocator.create(Store);
        errdefer self.allocator.destroy(store);
        store.* = try Store.create(self.allocator, self.io, abs, opts.name, self.now(), .{
            .sync = self.options.sync,
            .max_bytes = max_bytes,
        });
        errdefer store.close();

        const id = store.meta.realm_id;
        const l = try self.allocator.create(Loaded);
        errdefer self.allocator.destroy(l);
        l.* = .{ .id = id, .store = store, .last_used = self.nextTick() };

        // Ownership moves to the registry and the loaded list. Each errdefer
        // is placed right after the step it undoes, so the unwind is the
        // reverse of the build.
        const row = try self.newRow(id, opts, rel, quota);
        errdefer freeRealm(self.allocator, row);
        try self.loaded.append(self.allocator, l);
        errdefer _ = self.loaded.pop();
        try self.registry.rows.append(self.allocator, row);
        errdefer _ = self.registry.rows.pop();
        try self.saveRegistry();

        // The port is bound here. If that fails the realm exists, is
        // registered, and is reported; `resume` or a connection retries it.
        self.startServer(l, row) catch |e| self.note(.warn, "realm {s}: created, but not listening: {t}", .{ row.name, e });
        return id;
    }

    fn newRow(self: *Host, id: u64, opts: CreateOptions, rel: []const u8, quota: Quota) !*Realm {
        const row = try self.allocator.create(Realm);
        errdefer self.allocator.destroy(row);
        const name = try self.allocator.dupe(u8, opts.name);
        errdefer self.allocator.free(name);
        const dir = try self.allocator.dupe(u8, rel);
        errdefer self.allocator.free(dir);
        const owner = try self.allocator.dupe(u8, opts.owner);
        row.* = .{
            .id = id,
            .name = name,
            .dir = dir,
            .owner = owner,
            .created_ms = self.now(),
            .state = .active,
            .quota = quota,
        };
        return row;
    }

    pub fn suspendRealm(self: *Host, id: u64) !void {
        try self.transition(id, .active, .suspended);
    }

    /// Resume a suspended realm, loading it now so the first client does not
    /// have to retry.
    pub fn resumeRealm(self: *Host, id: u64) !void {
        self.lock();
        defer self.unlock();
        const row = self.registry.find(id) orelse return error.NoSuchRealm;
        if (row.state != .suspended) return error.InvalidTransition;
        try self.setState(row, .active);
        const l = try self.ensureLoaded(row);
        try self.startServer(l, row);
    }

    /// Archive: the realm stops serving sync and keeps its data. The only way
    /// out of archived is the two-step delete.
    pub fn archive(self: *Host, id: u64) !void {
        self.lock();
        defer self.unlock();
        const row = self.registry.find(id) orelse return error.NoSuchRealm;
        if (row.state == .archived) return error.InvalidTransition;
        try self.setState(row, .archived);
    }

    /// Step one of delete: mark the realm, archive it, and start the retention
    /// clock. The data stays readable (`documentJson`, `usage`) and nothing is
    /// removed. Returns the earliest millisecond `purge` will act.
    pub fn markDelete(self: *Host, id: u64) !u64 {
        self.lock();
        defer self.unlock();
        const row = self.registry.find(id) orelse return error.NoSuchRealm;
        if (row.purge_at_ms != 0) return error.AlreadyMarked;
        if (row.state != .archived) try self.setState(row, .archived);
        row.purge_at_ms = self.now() + self.options.delete_retention_ms;
        try self.saveRegistry();
        return row.purge_at_ms;
    }

    /// Step two of delete: remove the realm's directory and its registry row.
    /// Refused until the mark is at least `delete_retention_ms` old.
    pub fn purge(self: *Host, id: u64) !void {
        self.lock();
        defer self.unlock();
        const row = self.registry.find(id) orelse return error.NoSuchRealm;
        if (row.purge_at_ms == 0) return error.NotMarkedForDelete;
        if (self.now() < row.purge_at_ms) return error.RetentionNotElapsed;

        if (self.findLoaded(id)) |l| {
            if (self.connectionsOf(l) > 0) return error.ConnectionsActive;
            self.dropLoaded(l);
        }
        self.stopRefuserFor(id);

        const abs = try self.absPath(row.dir);
        defer self.allocator.free(abs);
        // If the directory cannot be removed the realm stays marked and
        // archived, and its port answers again on the way out. The row is not
        // touched until the directory is gone, so this path never reads a row
        // that has been freed.
        Dir.cwd().deleteTree(self.io, abs) catch |e| {
            self.reconcile(row) catch {};
            return e;
        };
        self.registry.remove(row);
        try self.saveRegistry();
    }

    /// Load (if needed) and report. Loading may evict another realm.
    pub fn usage(self: *Host, id: u64) !Usage {
        self.lock();
        defer self.unlock();
        const row = self.registry.find(id) orelse return error.NoSuchRealm;
        const l = try self.ensureLoaded(row);
        self.touch(l);
        return self.usageOf(row, l);
    }

    /// A copy of the realm's registry row, with strings in `a`.
    pub fn view(self: *Host, a: std.mem.Allocator, id: u64) !Realm {
        self.lock();
        defer self.unlock();
        const row = self.registry.find(id) orelse return error.NoSuchRealm;
        return dupRealm(a, row.*);
    }

    pub fn listViews(self: *Host, a: std.mem.Allocator) ![]Realm {
        self.lock();
        defer self.unlock();
        const out = try a.alloc(Realm, self.registry.rows.items.len);
        for (self.registry.rows.items, 0..) |r, i| out[i] = try dupRealm(a, r.*);
        return out;
    }

    /// Mint a sync credential for a realm. The secret is returned once, in
    /// the caller's allocator, and is never retrievable afterwards.
    pub fn issueCredential(self: *Host, id: u64, opts: IssueOptions) ![]u8 {
        self.lock();
        defer self.unlock();
        const row = self.registry.find(id) orelse return error.NoSuchRealm;
        const dir = try self.absPath(row.dir);
        defer self.allocator.free(dir);
        var set = creds_mod.Set.init(self.allocator, self.io, dir);
        defer set.deinit();
        try set.load();
        if (set.liveCount() >= row.quota.max_devices) return error.QuotaExceeded;
        return set.issue(opts.id, .{
            .scope = opts.scope,
            .label = opts.label,
            .device = opts.device,
            .read_only = opts.read_only,
            .may_forward = opts.may_forward,
            .now_ms = self.now(),
            .expires_ms = opts.expires_ms,
        });
    }

    /// Every credential of a realm, with strings in `a`. Never the hash.
    pub fn credentials(self: *Host, a: std.mem.Allocator, id: u64) ![]CredView {
        self.lock();
        defer self.unlock();
        const row = self.registry.find(id) orelse return error.NoSuchRealm;
        const dir = try self.absPath(row.dir);
        defer self.allocator.free(dir);
        var set = creds_mod.Set.init(self.allocator, self.io, dir);
        defer set.deinit();
        try set.load();
        const out = try a.alloc(CredView, set.entries.items.len);
        for (set.entries.items, 0..) |e, i| {
            out[i] = .{
                .id = try a.dupe(u8, e.id),
                .label = try a.dupe(u8, e.label),
                .scope = try a.dupe(u8, e.scope),
                .device = e.device,
                .read_only = e.read_only,
                .may_forward = e.may_forward,
                .revoked = e.revoked,
                .created_ms = e.created_ms,
                .last_seen_ms = e.last_seen_ms,
                .expires_ms = e.expires_ms,
            };
        }
        return out;
    }

    /// Returns false when there is no such credential, or it is already revoked.
    pub fn revokeCredential(self: *Host, id: u64, cred_id: []const u8) !bool {
        self.lock();
        defer self.unlock();
        const row = self.registry.find(id) orelse return error.NoSuchRealm;
        const dir = try self.absPath(row.dir);
        defer self.allocator.free(dir);
        var set = creds_mod.Set.init(self.allocator, self.io, dir);
        defer set.deinit();
        try set.load();
        return set.revoke(cred_id);
    }

    /// Read one document through the engine, for an operator. Works on a realm
    /// in any state, which is how a marked-for-delete realm stays readable.
    /// Caller frees the result.
    pub fn documentJson(self: *Host, id: u64, partition: []const u8, collection: []const u8, doc: []const u8) !?[]u8 {
        self.lock();
        defer self.unlock();
        const row = self.registry.find(id) orelse return error.NoSuchRealm;
        const l = try self.ensureLoaded(row);
        self.touch(l);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const text = (try l.store.documentJson(arena.allocator(), partition, collection, doc)) orelse return null;
        return try self.allocator.dupe(u8, text);
    }

    /// Ensure a realm is loaded and its listener is the server. Called by a
    /// refuser when a client connects to an active realm that was evicted.
    pub fn promote(self: *Host, id: u64) !void {
        self.lock();
        defer self.unlock();
        try self.checkOpen();
        const row = self.registry.find(id) orelse return error.NoSuchRealm;
        if (row.state != .active) return error.RealmNotActive;
        const l = try self.ensureLoaded(row);
        try self.startServer(l, row);
    }

    pub fn isLoaded(self: *Host, id: u64) bool {
        self.lock();
        defer self.unlock();
        return self.findLoaded(id) != null;
    }

    // ── state transitions ────────────────────────────────────────────────

    fn transition(self: *Host, id: u64, from: State, to: State) !void {
        self.lock();
        defer self.unlock();
        const row = self.registry.find(id) orelse return error.NoSuchRealm;
        if (row.state != from) return error.InvalidTransition;
        try self.setState(row, to);
    }

    /// Caller holds the lock. Refuses while a connection is live, because a
    /// stopped server's connection tasks would outlive their store.
    fn setState(self: *Host, row: *Realm, to: State) !void {
        if (self.findLoaded(row.id)) |l| {
            if (self.connectionsOf(l) > 0) return error.ConnectionsActive;
        }
        const prev = row.state;
        row.state = to;
        errdefer row.state = prev;
        try self.saveRegistry();
        try self.reconcile(row);
    }

    // ── loading and eviction ─────────────────────────────────────────────

    fn now(self: *const Host) u64 {
        return self.clock_ms orelse server_mod.nowMs(self.io);
    }

    fn checkOpen(self: *const Host) !void {
        if (self.closing) return error.HostClosed;
    }

    fn lock(self: *Host) void {
        self.mutex.lockUncancelable(self.io);
    }

    fn unlock(self: *Host) void {
        self.mutex.unlock(self.io);
    }

    fn nextTick(self: *Host) u64 {
        self.tick += 1;
        return self.tick;
    }

    fn touch(self: *Host, l: *Loaded) void {
        l.last_used = self.nextTick();
    }

    fn findLoaded(self: *Host, id: u64) ?*Loaded {
        for (self.loaded.items) |l| if (l.id == id) return l;
        return null;
    }

    fn residentTotal(self: *const Host) u64 {
        var total: u64 = 0;
        for (self.loaded.items) |l| total += residentBytes(l.store.log.diskBytes());
        return total;
    }

    fn connectionsOf(self: *Host, l: *Loaded) u32 {
        const s = l.server orelse return 0;
        s.mutex.lockUncancelable(self.io);
        defer s.mutex.unlock(self.io);
        return s.connections;
    }

    /// Evict coldest-first until `need` more resident bytes fit.
    fn admit(self: *Host, need: u64, keep: u64) !void {
        if (need > self.options.resident_ceiling) return error.RealmTooLarge;
        while (self.residentTotal() + need > self.options.resident_ceiling) {
            const victim = self.coldest(keep) orelse return error.HostFull;
            self.evict(victim);
        }
    }

    fn coldest(self: *Host, keep: u64) ?*Loaded {
        var best: ?*Loaded = null;
        for (self.loaded.items) |l| {
            if (l.id == keep) continue;
            if (self.connectionsOf(l) > 0) continue;
            if (best == null or l.last_used < best.?.last_used) best = l;
        }
        return best;
    }

    fn ensureLoaded(self: *Host, row: *Realm) !*Loaded {
        if (self.findLoaded(row.id)) |l| {
            self.touch(l);
            return l;
        }
        const dir = try self.absPath(row.dir);
        defer self.allocator.free(dir);
        const oplog = try std.fs.path.join(self.allocator, &.{ dir, store_mod.oplog_file });
        defer self.allocator.free(oplog);
        const disk: u64 = if (Dir.cwd().statFile(self.io, oplog, .{})) |st| st.size else |_| 0;

        try self.admit(residentBytes(disk), row.id);
        const max_bytes = std.math.cast(usize, row.quota.max_log_bytes) orelse return error.InvalidQuota;

        const store = try self.allocator.create(Store);
        errdefer self.allocator.destroy(store);
        store.* = try Store.open(self.allocator, self.io, dir, .{
            .sync = self.options.sync,
            .max_bytes = max_bytes,
        });
        errdefer store.close();
        const l = try self.adopt(row.id, store);
        self.touch(l);
        return l;
    }

    /// Take ownership of an open store. On failure the caller still owns it.
    fn adopt(self: *Host, id: u64, store: *Store) !*Loaded {
        const l = try self.allocator.create(Loaded);
        errdefer self.allocator.destroy(l);
        l.* = .{ .id = id, .store = store, .last_used = self.nextTick() };
        try self.loaded.append(self.allocator, l);
        return l;
    }

    fn dropLoaded(self: *Host, l: *Loaded) void {
        self.stopServer(l);
        for (self.loaded.items, 0..) |x, i| {
            if (x == l) {
                _ = self.loaded.swapRemove(i);
                break;
            }
        }
        l.store.close();
        self.allocator.destroy(l.store);
        self.allocator.destroy(l);
    }

    /// Eviction is `dropLoaded` plus leaving the realm's port answering: an
    /// active realm gets a refuser that loads it on the next connection.
    fn evict(self: *Host, l: *Loaded) void {
        const id = l.id;
        self.dropLoaded(l);
        if (self.registry.find(id)) |row| {
            if (row.state == .active) self.setRefuser(row) catch |e| {
                self.note(.warn, "realm {s}: evicted, and its port is not held: {t}", .{ row.name, e });
            };
        }
    }

    // ── listeners ────────────────────────────────────────────────────────

    /// Make the realm's port match its state. Caller holds the lock.
    fn reconcile(self: *Host, row: *Realm) !void {
        if (row.state == .active) {
            if (self.findLoaded(row.id)) |l| return self.startServer(l, row);
            return self.setRefuser(row);
        }
        if (self.findLoaded(row.id)) |l| self.stopServer(l);
        return self.setRefuser(row);
    }

    fn startServer(self: *Host, l: *Loaded, row: *Realm) !void {
        if (l.server != null) return;
        self.stopRefuserFor(row.id);
        errdefer self.setRefuser(row) catch {};

        // The realm's own sync token. Derived, never returned by any call, and
        // never equal to the operator token. It exists so that an empty token
        // can never leave a realm open to anyone who connects.
        self.realmToken(row.id, &l.token_buf);

        const spec = try std.fmt.allocPrint(self.allocator, "127.0.0.1:{d}", .{row.port});
        defer self.allocator.free(spec);

        const s = try self.allocator.create(Server);
        s.* = Server.init(self.allocator, self.io, l.store, .{
            .tcp = spec,
            .token = l.token_buf[0..],
            .log = self.options.log,
        });
        s.listen() catch |e| {
            s.deinit();
            self.allocator.destroy(s);
            return e;
        };
        // From here the server is owned by `l`, so every failure below stops it
        // through `stopServer`, which the `errdefer` above then undoes.
        l.server = s;
        errdefer self.stopServer(l);

        if (row.port == 0) {
            row.port = s.boundPort() orelse return error.PortUnavailable;
            self.saveRegistry() catch |e| self.note(.warn, "realm {s}: port not persisted: {t}", .{ row.name, e });
        }
        l.group = .init;
        try l.group.concurrent(self.io, runServer, .{s});
    }

    fn stopServer(self: *Host, l: *Loaded) void {
        const s = l.server orelse return;
        s.stopping = true;
        s.deinit();
        l.group.cancel(self.io);
        l.group.await(self.io) catch {};
        self.allocator.destroy(s);
        l.server = null;
    }

    fn setRefuser(self: *Host, row: *Realm) !void {
        self.stopRefuserFor(row.id);
        if (row.port == 0) return;
        const reason: Reason = switch (row.state) {
            .active => .not_loaded,
            .suspended => .suspended,
            .archived => .archived,
        };
        try self.installRefuser(row.id, row.port, reason);
    }

    fn installRefuser(self: *Host, id: u64, port: u16, reason: Reason) !void {
        const a = self.allocator;
        const addr = try net.IpAddress.parse("127.0.0.1", port);
        const listener = addr.listen(self.io, .{ .reuse_address = true }) catch return error.PortUnavailable;
        const r = a.create(Refuser) catch |e| {
            var dead = listener;
            dead.deinit(self.io);
            return e;
        };
        r.* = .{
            .host = self,
            .allocator = a,
            .io = self.io,
            .id = id,
            .reason = reason,
            .listener = listener,
        };
        self.refusers.append(a, r) catch |e| {
            r.stop();
            a.destroy(r);
            return e;
        };
        r.accept_group.concurrent(self.io, Refuser.acceptLoop, .{r}) catch |e| {
            r.stop();
            return e;
        };
    }

    /// Close the refuser for a realm, and wait until its port is free. It
    /// stays in the list until `close`, so a handler still running on it is
    /// freed only once it has finished — see `Refuser.stop`, which draws the
    /// line between the accept loop (awaited here) and the handlers (not).
    fn stopRefuserFor(self: *Host, id: u64) void {
        for (self.refusers.items) |r| {
            if (r.id == id and !r.stopping) r.stop();
        }
    }

    fn hasRefuser(self: *Host, id: u64) bool {
        for (self.refusers.items) |r| if (r.id == id and !r.stopping) return true;
        return false;
    }

    // ── internal derivation and persistence ──────────────────────────────

    /// HMAC over the realm id, keyed by the host key. Written as lowercase hex
    /// into `out`.
    fn realmToken(self: *Host, id: u64, out: *[64]u8) void {
        var hex: [16]u8 = undefined;
        var msg_buf: [32]u8 = undefined;
        const msg = std.fmt.bufPrint(&msg_buf, "realm-sync|{s}", .{(DeviceId{ .raw = id }).text(&hex)}) catch unreachable;
        var mac: [32]u8 = undefined;
        HmacSha256.create(&mac, msg, &self.realm_key);
        _ = std.fmt.bufPrint(out, "{x}", .{&mac}) catch unreachable;
    }

    fn absPath(self: *const Host, rel: []const u8) ![]u8 {
        return std.fs.path.join(self.allocator, &.{ self.root, rel });
    }

    fn usageOf(self: *Host, row: *Realm, l: *Loaded) !Usage {
        const store = l.store;
        var last: u64 = store.clock.last.wall;
        for (store.devices.items) |d| last = @max(last, d.last_seen_ms);

        const dir = try self.absPath(row.dir);
        defer self.allocator.free(dir);
        var set = creds_mod.Set.init(self.allocator, self.io, dir);
        defer set.deinit();
        try set.load();

        const listener: []const u8 = if (l.server != null)
            "server"
        else if (self.hasRefuser(row.id))
            "refuser"
        else
            "none";
        const bytes = store.log.diskBytes();
        return .{
            .id = row.id,
            .state = row.state,
            .listener = listener,
            .ops = store.log.count(),
            .bytes = bytes,
            .resident_bytes = residentBytes(bytes),
            .resident_ceiling = self.options.resident_ceiling,
            .devices = store.devices.items.len,
            .last_activity_ms = last,
            .connections = self.connectionsOf(l),
            .credentials_live = set.liveCount(),
        };
    }

    fn note(self: *Host, level: server_mod.Level, comptime fmt: []const u8, args: anytype) void {
        const f = self.options.log orelse return;
        var buf: [512]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, fmt, args) catch "…";
        f(level, msg);
    }

    fn loadRegistry(self: *Host) !void {
        const path = try std.fs.path.join(self.allocator, &.{ self.root, registry_file });
        defer self.allocator.free(path);
        // No file is a host that has never provisioned anything.
        const raw = Dir.cwd().readFileAlloc(self.io, path, self.allocator, .limited(16 << 20)) catch return;
        defer self.allocator.free(raw);

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{}) catch return error.RegistryCorrupt;
        const top = switch (parsed) {
            .object => |o| o,
            else => return error.RegistryCorrupt,
        };
        const fmt_v = top.get("format") orelse return error.RegistryCorrupt;
        switch (fmt_v) {
            .integer => |i| if (i != registry_format) return error.UnsupportedRegistryFormat,
            else => return error.RegistryCorrupt,
        }
        const list = switch (top.get("realms") orelse return error.RegistryCorrupt) {
            .array => |arr| arr,
            else => return error.RegistryCorrupt,
        };
        for (list.items) |item| {
            const o = switch (item) {
                .object => |x| x,
                else => return error.RegistryCorrupt,
            };
            const id_text = try jsonString(o, "id");
            const id = (DeviceId.parse(id_text) catch return error.RegistryCorrupt).raw;
            const state = std.meta.stringToEnum(State, try jsonString(o, "state")) orelse return error.RegistryCorrupt;
            const port_u = try jsonU64(o, "port");
            if (port_u > 65535) return error.RegistryCorrupt;
            const q = switch (o.get("quota") orelse return error.RegistryCorrupt) {
                .object => |x| x,
                else => return error.RegistryCorrupt,
            };
            const row = try self.allocator.create(Realm);
            errdefer self.allocator.destroy(row);
            row.* = .{
                .id = id,
                .name = try self.allocator.dupe(u8, try jsonString(o, "name")),
                .dir = try self.allocator.dupe(u8, try jsonString(o, "dir")),
                .owner = try self.allocator.dupe(u8, try jsonString(o, "owner")),
                .created_ms = try jsonU64(o, "created_ms"),
                .state = state,
                .quota = .{
                    .max_log_bytes = try jsonU64(q, "max_log_bytes"),
                    .max_devices = std.math.cast(u32, try jsonU64(q, "max_devices")) orelse return error.RegistryCorrupt,
                },
                .port = @intCast(port_u),
                .purge_at_ms = try jsonU64(o, "purge_at_ms"),
            };
            try self.registry.rows.append(self.allocator, row);
        }
    }

    fn saveRegistry(self: *Host) !void {
        const a = self.allocator;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(a);
        try out.print(a, "{{\"format\": {d}, \"realms\": [\n", .{registry_format});
        for (self.registry.rows.items, 0..) |r, i| {
            var hex: [16]u8 = undefined;
            try out.appendSlice(a, "  {\"id\": \"");
            try out.appendSlice(a, (DeviceId{ .raw = r.id }).text(&hex));
            try out.appendSlice(a, "\", \"name\": ");
            try value_mod.appendJsonString(a, &out, r.name);
            try out.appendSlice(a, ", \"dir\": ");
            try value_mod.appendJsonString(a, &out, r.dir);
            try out.appendSlice(a, ", \"owner\": ");
            try value_mod.appendJsonString(a, &out, r.owner);
            try out.print(a, ", \"created_ms\": {d}, \"state\": \"{s}\", \"quota\": {{\"max_log_bytes\": {d}, \"max_devices\": {d}}}, \"port\": {d}, \"purge_at_ms\": {d}}}", .{
                r.created_ms,
                @tagName(r.state),
                r.quota.max_log_bytes,
                r.quota.max_devices,
                r.port,
                r.purge_at_ms,
            });
            if (i + 1 < self.registry.rows.items.len) try out.appendSlice(a, ",");
            try out.appendSlice(a, "\n");
        }
        try out.appendSlice(a, "]}\n");
        try store_mod.writeFileAtomicIn(a, self.io, self.root, registry_file, out.items);
    }
};

fn runServer(s: *Server) void {
    s.run() catch {};
}

fn loadOrCreateKey(allocator: std.mem.Allocator, io: Io, root: []const u8) ![32]u8 {
    const path = try std.fs.path.join(allocator, &.{ root, host_key_file });
    defer allocator.free(path);
    if (Dir.cwd().readFileAlloc(io, path, allocator, .limited(256))) |raw| {
        defer allocator.free(raw);
        if (raw.len != 64) return error.RegistryCorrupt;
        var key: [32]u8 = undefined;
        _ = std.fmt.hexToBytes(&key, raw) catch return error.RegistryCorrupt;
        return key;
    } else |_| {}
    var key: [32]u8 = undefined;
    io.random(&key);
    var hex: [64]u8 = undefined;
    _ = std.fmt.bufPrint(&hex, "{x}", .{&key}) catch unreachable;
    try writeOwnerOnly(allocator, io, root, host_key_file, &hex);
    return key;
}

/// Atomic like `store.writeFileAtomicIn`, but the file is CREATED owner-only.
/// The key derives every realm's sync token, so a umask that leaves it
/// group- or world-readable would hand those tokens to every local account.
fn writeOwnerOnly(allocator: std.mem.Allocator, io: Io, dir: []const u8, name: []const u8, data: []const u8) !void {
    const final = try std.fs.path.join(allocator, &.{ dir, name });
    defer allocator.free(final);
    const tmp = try std.fmt.allocPrint(allocator, "{s}.tmp", .{final});
    defer allocator.free(tmp);
    // A stale temp from a crash keeps whatever mode it was made with, so it
    // is removed first rather than reused.
    Dir.cwd().deleteFile(io, tmp) catch {};
    const f = try Dir.cwd().createFile(io, tmp, .{ .truncate = true, .permissions = .fromMode(0o600) });
    {
        defer f.close(io);
        try f.writePositionalAll(io, data, 0);
        try f.sync(io);
    }
    try Dir.cwd().rename(tmp, Dir.cwd(), final, io);
}

fn dupRealm(a: std.mem.Allocator, r: Realm) !Realm {
    return .{
        .id = r.id,
        .name = try a.dupe(u8, r.name),
        .dir = try a.dupe(u8, r.dir),
        .owner = try a.dupe(u8, r.owner),
        .created_ms = r.created_ms,
        .state = r.state,
        .quota = r.quota,
        .port = r.port,
        .purge_at_ms = r.purge_at_ms,
    };
}

fn jsonString(obj: std.json.ObjectMap, key: []const u8) ![]const u8 {
    const v = obj.get(key) orelse return error.RegistryCorrupt;
    switch (v) {
        .string => |s| return s,
        else => return error.RegistryCorrupt,
    }
}

fn jsonU64(obj: std.json.ObjectMap, key: []const u8) !u64 {
    const v = obj.get(key) orelse return error.RegistryCorrupt;
    switch (v) {
        .integer => |i| {
            if (i < 0) return error.RegistryCorrupt;
            return @intCast(i);
        },
        else => return error.RegistryCorrupt,
    }
}

// ───────────────────────────── the operator API ─────────────────────────────

/// The operator's HTTP surface. One request per connection, `Connection: close`.
///
///     GET    /v1/healthz                              no token needed
///     GET    /v1/realms                               list
///     POST   /v1/realms                               provision {name, owner, quota}
///     GET    /v1/realms/{id}                          row + usage
///     GET    /v1/realms/{id}/usage                    usage only
///     POST   /v1/realms/{id}/suspend | resume | archive
///     POST   /v1/realms/{id}/delete                   step one: mark
///     POST   /v1/realms/{id}/purge                    step two: remove
///     GET    /v1/realms/{id}/credentials              list, never secrets
///     POST   /v1/realms/{id}/credentials              issue {id, label, scope, device, read_only, may_forward, expires_in_ms}
///     POST   /v1/realms/{id}/credentials/{cid}/revoke
///
/// Every route except healthz needs `Authorization: Bearer <operator token>`.
pub const Api = struct {
    host: *Host,
    allocator: std.mem.Allocator,
    io: Io,
    listener: ?net.Server = null,
    group: Io.Group = .init,
    stopping: bool = false,

    pub fn init(host: *Host, allocator: std.mem.Allocator, io: Io) Api {
        return .{ .host = host, .allocator = allocator, .io = io };
    }

    /// Bind loopback only. A non-loopback operator port would carry the
    /// operator token in cleartext, and this file has no TLS to offer.
    pub fn bind(self: *Api, spec: []const u8) !u16 {
        const colon = std.mem.lastIndexOfScalar(u8, spec, ':') orelse return error.BadListenAddress;
        const port = std.fmt.parseInt(u16, spec[colon + 1 ..], 10) catch return error.BadListenAddress;
        const host_text = spec[0..colon];
        if (!std.mem.eql(u8, host_text, "127.0.0.1")) return error.RefusingOpenBind;
        const addr = try net.IpAddress.parse("127.0.0.1", port);
        self.listener = try addr.listen(self.io, .{ .reuse_address = true });
        return self.listener.?.socket.address.getPort();
    }

    /// Accept until the listener is closed. Run it with `group.concurrent`.
    pub fn serve(self: *Api) void {
        while (!self.stopping) {
            const l = &(self.listener orelse return);
            const stream = l.accept(self.io) catch return;
            self.group.concurrent(self.io, handle, .{ self, stream }) catch {
                self.handle(stream);
            };
        }
    }

    pub fn shutdown(self: *Api) void {
        self.stopping = true;
        if (self.listener) |*l| l.deinit(self.io);
        self.listener = null;
        self.group.cancel(self.io);
        self.group.await(self.io) catch {};
    }

    const Reply = struct {
        status: u16,
        reason: []const u8,
        body: []const u8,
    };

    fn handle(self: *Api, stream: net.Stream) void {
        defer stream.close(self.io);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var buf: std.ArrayList(u8) = .empty;
        const got = readRequest(a, self.io, stream, &buf) catch |e| switch (e) {
            error.ConnectionClosed => return,
            else => {
                const body = errorBody(a, "BadRequest") catch return;
                self.respond(stream, a, .{ .status = 400, .reason = "Bad Request", .body = body });
                return;
            },
        };
        const reply = self.route(a, got.req, got.body) catch |e| blk: {
            const st = statusFor(e);
            const body = errorBody(a, @errorName(e)) catch "{}";
            break :blk Reply{ .status = st.code, .reason = st.reason, .body = body };
        };
        self.respond(stream, a, reply);
    }

    fn respond(self: *Api, stream: net.Stream, a: std.mem.Allocator, reply: Reply) void {
        var out: std.ArrayList(u8) = .empty;
        http.writeResponse(a, &out, .{
            .status = reply.status,
            .reason = reply.reason,
            .content_type = "application/json",
            .body = reply.body,
            .keep_alive = false,
        }) catch return;
        var wbuf: [1024]u8 = undefined;
        var w = stream.writer(self.io, &wbuf);
        w.interface.writeAll(out.items) catch return;
        w.interface.flush() catch {};
    }

    fn authorised(self: *Api, req: http.Request) bool {
        const h = http.header(req.head, "Authorization") orelse return false;
        if (!std.mem.startsWith(u8, h, "Bearer ")) return false;
        const tok = std.mem.trim(u8, h["Bearer ".len..], " \t");
        if (tok.len == 0) return false;
        var digest: [32]u8 = undefined;
        Sha256.hash(tok, &digest, .{});
        return std.crypto.timing_safe.eql([32]u8, digest, self.host.operator_hash);
    }

    fn route(self: *Api, a: std.mem.Allocator, req: http.Request, body: []const u8) anyerror!Reply {
        const path = req.path();
        if (std.mem.eql(u8, path, "/v1/healthz")) {
            if (!std.mem.eql(u8, req.method, "GET")) return methodNotAllowed(a);
            return .{ .status = 200, .reason = "OK", .body = "{\"ok\":true}\n" };
        }
        if (!self.authorised(req)) {
            return .{ .status = 401, .reason = "Unauthorized", .body = try errorBody(a, "Unauthorised") };
        }
        if (!std.mem.startsWith(u8, path, "/v1/realms")) return notFound(a);
        const after = path["/v1/realms".len..];
        if (after.len != 0 and after[0] != '/') return notFound(a);

        var segs_buf: [4][]const u8 = undefined;
        var n: usize = 0;
        var it = std.mem.splitScalar(u8, after, '/');
        while (it.next()) |seg| {
            if (seg.len == 0) continue;
            if (n == segs_buf.len) return notFound(a);
            segs_buf[n] = seg;
            n += 1;
        }
        const segs = segs_buf[0..n];
        const m = req.method;

        if (segs.len == 0) {
            if (eq(m, "GET")) return self.listRealms(a);
            if (eq(m, "POST")) return self.provision(a, body);
            return methodNotAllowed(a);
        }

        const id = (DeviceId.parse(segs[0]) catch return notFound(a)).raw;

        if (segs.len == 1) {
            if (eq(m, "GET")) return self.detail(a, id, true);
            return methodNotAllowed(a);
        }
        if (segs.len == 2 and eq(segs[1], "usage")) {
            if (eq(m, "GET")) return self.detail(a, id, false);
            return methodNotAllowed(a);
        }
        if (segs.len == 2 and eq(segs[1], "credentials")) {
            if (eq(m, "GET")) return self.listCredentials(a, id);
            if (eq(m, "POST")) return self.issueCredential(a, id, body);
            return methodNotAllowed(a);
        }
        if (segs.len == 4 and eq(segs[1], "credentials") and eq(segs[3], "revoke")) {
            if (eq(m, "POST")) return self.revokeCredential(a, id, segs[2]);
            return methodNotAllowed(a);
        }
        if (segs.len == 2) {
            const action = segs[1];
            if (!eq(m, "POST")) return methodNotAllowed(a);
            if (eq(action, "suspend")) {
                try self.host.suspendRealm(id);
                return self.okRealm(a, id);
            }
            if (eq(action, "resume")) {
                try self.host.resumeRealm(id);
                return self.okRealm(a, id);
            }
            if (eq(action, "archive")) {
                try self.host.archive(id);
                return self.okRealm(a, id);
            }
            if (eq(action, "delete")) {
                const at = try self.host.markDelete(id);
                var out: std.ArrayList(u8) = .empty;
                try out.print(a, "{{\"marked\":true,\"purge_at_ms\":{d}}}\n", .{at});
                return .{ .status = 200, .reason = "OK", .body = out.items };
            }
            if (eq(action, "purge")) {
                try self.host.purge(id);
                return .{ .status = 200, .reason = "OK", .body = "{\"purged\":true}\n" };
            }
        }
        return notFound(a);
    }

    fn listRealms(self: *Api, a: std.mem.Allocator) !Reply {
        const rows = try self.host.listViews(a);
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(a, "{\"realms\": [");
        for (rows, 0..) |r, i| {
            if (i != 0) try out.appendSlice(a, ",");
            try renderRealm(a, &out, r);
        }
        try out.appendSlice(a, "]}\n");
        return ok(out.items);
    }

    fn provision(self: *Api, a: std.mem.Allocator, body: []const u8) !Reply {
        const obj = try parseObject(a, body);
        const name = strOf(obj.get("name")) orelse return error.BadRequest;
        const owner = strOf(obj.get("owner")) orelse "";
        var quota: ?Quota = null;
        if (obj.get("quota")) |qv| switch (qv) {
            .object => |q| {
                var qq: Quota = .{};
                if (uintOf(q.get("max_log_bytes"))) |v| qq.max_log_bytes = v;
                if (uintOf(q.get("max_devices"))) |v| {
                    qq.max_devices = std.math.cast(u32, v) orelse return error.InvalidQuota;
                }
                quota = qq;
            },
            else => return error.BadRequest,
        };
        const id = try self.host.createRealm(.{ .name = name, .owner = owner, .quota = quota });
        var out: std.ArrayList(u8) = .empty;
        try renderRealm(a, &out, try self.host.view(a, id));
        try out.appendSlice(a, "\n");
        return .{ .status = 201, .reason = "Created", .body = out.items };
    }

    fn detail(self: *Api, a: std.mem.Allocator, id: u64, with_realm: bool) !Reply {
        const u = try self.host.usage(id);
        var out: std.ArrayList(u8) = .empty;
        if (with_realm) {
            try out.appendSlice(a, "{\"realm\": ");
            try renderRealm(a, &out, try self.host.view(a, id));
            try out.appendSlice(a, ", \"usage\": ");
        }
        try renderUsage(a, &out, u);
        if (with_realm) try out.appendSlice(a, "}");
        try out.appendSlice(a, "\n");
        return ok(out.items);
    }

    fn okRealm(self: *Api, a: std.mem.Allocator, id: u64) !Reply {
        var out: std.ArrayList(u8) = .empty;
        try renderRealm(a, &out, try self.host.view(a, id));
        try out.appendSlice(a, "\n");
        return ok(out.items);
    }

    fn listCredentials(self: *Api, a: std.mem.Allocator, id: u64) !Reply {
        const rows = try self.host.credentials(a, id);
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(a, "{\"credentials\": [");
        for (rows, 0..) |c, i| {
            if (i != 0) try out.appendSlice(a, ",");
            try renderCred(a, &out, c);
        }
        try out.appendSlice(a, "]}\n");
        return ok(out.items);
    }

    fn issueCredential(self: *Api, a: std.mem.Allocator, id: u64, body: []const u8) !Reply {
        const obj = try parseObject(a, body);
        const cid = strOf(obj.get("id")) orelse return error.BadRequest;
        var device: ?DeviceId = null;
        if (strOf(obj.get("device"))) |d| device = DeviceId.parse(d) catch return error.BadRequest;
        const ttl = uintOf(obj.get("expires_in_ms")) orelse 0;
        const now_ms = self.host.now();
        const secret = try self.host.issueCredential(id, .{
            .id = cid,
            .label = strOf(obj.get("label")) orelse "",
            .scope = strOf(obj.get("scope")) orelse "",
            .device = device,
            .read_only = boolOf(obj.get("read_only")) orelse false,
            .may_forward = boolOf(obj.get("may_forward")) orelse false,
            .expires_ms = if (ttl == 0) 0 else now_ms + ttl,
        });
        defer self.allocator.free(secret);
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(a, "{\"id\": ");
        try value_mod.appendJsonString(a, &out, cid);
        try out.appendSlice(a, ", \"secret\": ");
        try value_mod.appendJsonString(a, &out, secret);
        try out.appendSlice(a, "}\n");
        return .{ .status = 201, .reason = "Created", .body = out.items };
    }

    fn revokeCredential(self: *Api, a: std.mem.Allocator, id: u64, cid: []const u8) !Reply {
        if (!try self.host.revokeCredential(id, cid)) return notFound(a);
        return ok("{\"revoked\":true}\n");
    }
};

const Incoming = struct { req: http.Request, body: []const u8 };

fn readRequest(a: std.mem.Allocator, io: Io, stream: net.Stream, buf: *std.ArrayList(u8)) !Incoming {
    var chunk: [4096]u8 = undefined;
    while (true) {
        if (try http.parse(buf.items)) |req| {
            if (buf.items.len >= req.totalLen()) {
                return .{ .req = req, .body = buf.items[req.head_len..req.totalLen()] };
            }
        }
        var data: [1][]u8 = .{&chunk};
        const n = stream.read(io, &data) catch return error.ConnectionClosed;
        if (n == 0) return error.ConnectionClosed;
        try buf.appendSlice(a, chunk[0..n]);
    }
}

const StatusText = struct { code: u16, reason: []const u8 };

fn statusFor(e: anyerror) StatusText {
    return switch (e) {
        error.NoSuchRealm => .{ .code = 404, .reason = "Not Found" },
        error.InvalidName, error.InvalidQuota, error.BadRequest, error.WeakOperatorToken => .{ .code = 400, .reason = "Bad Request" },
        error.InvalidCredentialId, error.InvalidScope => .{ .code = 400, .reason = "Bad Request" },
        error.InvalidTransition, error.ConnectionsActive, error.AlreadyMarked, error.NotMarkedForDelete => .{ .code = 409, .reason = "Conflict" },
        error.RetentionNotElapsed, error.QuotaExceeded, error.DuplicateCredential => .{ .code = 409, .reason = "Conflict" },
        error.RealmNotActive => .{ .code = 409, .reason = "Conflict" },
        error.RealmTooLarge, error.TooManyCredentials => .{ .code = 507, .reason = "Insufficient Storage" },
        error.HostFull, error.HostClosed => .{ .code = 503, .reason = "Service Unavailable" },
        else => .{ .code = 500, .reason = "Internal Server Error" },
    };
}

fn ok(body: []const u8) Api.Reply {
    return .{ .status = 200, .reason = "OK", .body = body };
}

fn notFound(a: std.mem.Allocator) !Api.Reply {
    return .{ .status = 404, .reason = "Not Found", .body = try errorBody(a, "NotFound") };
}

fn methodNotAllowed(a: std.mem.Allocator) !Api.Reply {
    return .{ .status = 405, .reason = "Method Not Allowed", .body = try errorBody(a, "MethodNotAllowed") };
}

fn errorBody(a: std.mem.Allocator, name: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "{\"error\": ");
    try value_mod.appendJsonString(a, &out, name);
    try out.appendSlice(a, "}\n");
    return out.items;
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn parseObject(a: std.mem.Allocator, body: []const u8) !std.json.ObjectMap {
    const text = if (std.mem.trim(u8, body, " \r\n\t").len == 0) "{}" else body;
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch return error.BadRequest;
    return switch (v) {
        .object => |o| o,
        else => error.BadRequest,
    };
}

fn strOf(v: ?std.json.Value) ?[]const u8 {
    const x = v orelse return null;
    return switch (x) {
        .string => |s| s,
        else => null,
    };
}

fn uintOf(v: ?std.json.Value) ?u64 {
    const x = v orelse return null;
    return switch (x) {
        .integer => |i| if (i < 0) null else @as(u64, @intCast(i)),
        else => null,
    };
}

fn boolOf(v: ?std.json.Value) ?bool {
    const x = v orelse return null;
    return switch (x) {
        .bool => |b| b,
        else => null,
    };
}

fn renderRealm(a: std.mem.Allocator, out: *std.ArrayList(u8), r: Realm) !void {
    var hex: [16]u8 = undefined;
    try out.appendSlice(a, "{\"id\": \"");
    try out.appendSlice(a, (DeviceId{ .raw = r.id }).text(&hex));
    try out.appendSlice(a, "\", \"name\": ");
    try value_mod.appendJsonString(a, out, r.name);
    try out.appendSlice(a, ", \"owner\": ");
    try value_mod.appendJsonString(a, out, r.owner);
    try out.appendSlice(a, ", \"dir\": ");
    try value_mod.appendJsonString(a, out, r.dir);
    try out.print(a, ", \"state\": \"{s}\", \"created_ms\": {d}", .{ @tagName(r.state), r.created_ms });
    try out.print(a, ", \"quota\": {{\"max_log_bytes\": {d}, \"max_devices\": {d}}}", .{ r.quota.max_log_bytes, r.quota.max_devices });
    if (r.port == 0) {
        try out.appendSlice(a, ", \"port\": null, \"endpoint\": null");
    } else {
        try out.print(a, ", \"port\": {d}, \"endpoint\": \"127.0.0.1:{d}\"", .{ r.port, r.port });
    }
    try out.print(a, ", \"purge_at_ms\": {d}}}", .{r.purge_at_ms});
}

fn renderUsage(a: std.mem.Allocator, out: *std.ArrayList(u8), u: Usage) !void {
    var hex: [16]u8 = undefined;
    try out.appendSlice(a, "{\"id\": \"");
    try out.appendSlice(a, (DeviceId{ .raw = u.id }).text(&hex));
    try out.print(a, "\", \"state\": \"{s}\", \"listener\": \"{s}\"", .{ @tagName(u.state), u.listener });
    try out.print(a, ", \"ops\": {d}, \"bytes\": {d}, \"resident_bytes\": {d}, \"resident_ceiling\": {d}", .{
        u.ops, u.bytes, u.resident_bytes, u.resident_ceiling,
    });
    try out.print(a, ", \"devices\": {d}, \"last_activity_ms\": {d}, \"connections\": {d}, \"credentials_live\": {d}}}", .{
        u.devices, u.last_activity_ms, u.connections, u.credentials_live,
    });
}

fn renderCred(a: std.mem.Allocator, out: *std.ArrayList(u8), c: CredView) !void {
    try out.appendSlice(a, "{\"id\": ");
    try value_mod.appendJsonString(a, out, c.id);
    try out.appendSlice(a, ", \"label\": ");
    try value_mod.appendJsonString(a, out, c.label);
    try out.appendSlice(a, ", \"scope\": ");
    try value_mod.appendJsonString(a, out, c.scope);
    try out.appendSlice(a, ", \"device\": ");
    if (c.device) |d| {
        var hex: [16]u8 = undefined;
        try value_mod.appendJsonString(a, out, d.text(&hex));
    } else {
        try out.appendSlice(a, "null");
    }
    try out.print(a, ", \"read_only\": {s}, \"may_forward\": {s}, \"revoked\": {s}", .{
        if (c.read_only) "true" else "false",
        if (c.may_forward) "true" else "false",
        if (c.revoked) "true" else "false",
    });
    try out.print(a, ", \"created_ms\": {d}, \"last_seen_ms\": {d}, \"expires_ms\": {d}}}", .{
        c.created_ms, c.last_seen_ms, c.expires_ms,
    });
}

// ───────────────────────────── tests ─────────────────────────────

const testing = std.testing;
const op_mod = @import("op.zig");

const Harness = struct {
    allocator: std.mem.Allocator,
    threaded: *Io.Threaded,
    io: Io,
    root: []const u8,
    host_dir: []const u8,

    fn create(allocator: std.mem.Allocator, tag: []const u8) !Harness {
        const threaded = try allocator.create(Io.Threaded);
        threaded.* = .init(allocator, .{});
        const io = threaded.io();
        var seed: [8]u8 = undefined;
        io.random(&seed);
        const root = try std.fmt.allocPrint(
            allocator,
            "/tmp/hkm-cloud-test-{s}-{x}",
            .{ tag, std.mem.readInt(u64, &seed, .little) },
        );
        try Dir.cwd().createDirPath(io, root);
        const host_dir = try std.fs.path.join(allocator, &.{ root, "host" });
        return .{ .allocator = allocator, .threaded = threaded, .io = io, .root = root, .host_dir = host_dir };
    }

    fn deinit(self: *Harness) void {
        Dir.cwd().deleteTree(self.io, self.root) catch {};
        self.allocator.free(self.host_dir);
        self.allocator.free(self.root);
        self.threaded.deinit();
        self.allocator.destroy(self.threaded);
    }
};

/// A response from the operator API. Lives in the caller's arena.
const Wire = struct {
    status: u16,
    body: []const u8,
};

/// One operator call, over a real socket to the real listener.
fn call(a: std.mem.Allocator, io: Io, port: u16, token: []const u8, method: []const u8, path: []const u8, body: []const u8) !Wire {
    const addr = try net.IpAddress.parse("127.0.0.1", port);
    var stream = try addr.connect(io, .{ .mode = .stream });
    defer stream.close(io);

    var req: std.ArrayList(u8) = .empty;
    try req.print(a, "{s} {s} HTTP/1.1\r\nHost: operator\r\nAuthorization: Bearer {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{ method, path, token, body.len });
    try req.appendSlice(a, body);
    var wbuf: [1024]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    try w.interface.writeAll(req.items);
    try w.interface.flush();

    var resp: std.ArrayList(u8) = .empty;
    var chunk: [4096]u8 = undefined;
    while (true) {
        var data: [1][]u8 = .{&chunk};
        const n = stream.read(io, &data) catch break;
        if (n == 0) break;
        try resp.appendSlice(a, chunk[0..n]);
    }
    const head = (try http.parseResponse(resp.items)) orelse return error.BadResponse;
    return .{ .status = head.status, .body = resp.items[head.head_len..head.totalLen()] };
}

/// `hello`, but a refusal reports the peer's own error line before it fails.
/// A bare `error.PeerRefused` in a CI log does not say WHICH refusal it was,
/// and on a cloud host the refusals are the subject: `realm_suspended`,
/// `realm_loading` and `host_full` all arrive as the same client error.
fn helloReported(
    c: *client_mod.Client,
    arena: std.mem.Allocator,
    device: DeviceId,
    name: []const u8,
    token: []const u8,
    realm: []const u8,
) !client_mod.Welcome {
    return c.hello(arena, device, name, token, realm) catch |e| {
        std.debug.print(
            "\nhello refused with {t}; the peer said: \"{s}\"\n",
            .{ e, c.last_error },
        );
        return e;
    };
}

/// A hello sent to a sync port, and the first reply line that comes back.
fn rawHello(a: std.mem.Allocator, io: Io, port: u16, device_hex: []const u8, token: []const u8) ![]const u8 {
    const addr = try net.IpAddress.parse("127.0.0.1", port);
    var stream = try addr.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var line: std.ArrayList(u8) = .empty;
    try line.print(a, "{{\"t\":\"hello\",\"device\":\"{s}\",\"name\":\"probe\",\"token\":\"{s}\",\"realm\":\"\",\"proto\":1}}\n", .{ device_hex, token });
    var wbuf: [512]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    try w.interface.writeAll(line.items);
    try w.interface.flush();
    var got: std.ArrayList(u8) = .empty;
    var chunk: [1024]u8 = undefined;
    while (std.mem.indexOfScalar(u8, got.items, '\n') == null) {
        var data: [1][]u8 = .{&chunk};
        const n = stream.read(io, &data) catch break;
        if (n == 0) break;
        try got.appendSlice(a, chunk[0..n]);
    }
    return got.items;
}

fn sleepMs(io: Io, ms: u64) void {
    io.sleep(.{ .nanoseconds = @intCast(ms * std.time.ns_per_ms) }, .awake) catch {};
}

fn fieldStr(obj: std.json.Value, key: []const u8) ![]const u8 {
    const v = obj.object.get(key) orelse return error.TestMissingField;
    return switch (v) {
        .string => |s| s,
        else => error.TestMissingField,
    };
}

fn fieldInt(obj: std.json.Value, key: []const u8) !i64 {
    const v = obj.object.get(key) orelse return error.TestMissingField;
    return switch (v) {
        .integer => |i| i,
        else => error.TestMissingField,
    };
}

fn portOf(endpoint: []const u8) !u16 {
    const i = std.mem.lastIndexOfScalar(u8, endpoint, ':') orelse return error.TestMissingField;
    return std.fmt.parseInt(u16, endpoint[i + 1 ..], 10);
}

fn parseJson(a: std.mem.Allocator, body: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, a, body, .{});
}

const operator_token = "operator-token-0123456789";
const phone_hex = "00000000000000aa";

/// A host and its operator API on an ephemeral loopback port.
const Rig = struct {
    host: *Host,
    api: Api,
    port: u16,

    fn start(a: std.mem.Allocator, io: Io, root: []const u8, options: Options) !Rig {
        const host = try Host.open(a, io, root, options);
        errdefer host.close();
        var rig: Rig = .{ .host = host, .api = Api.init(host, a, io), .port = 0 };
        rig.port = try rig.api.bind("127.0.0.1:0");
        return rig;
    }

    fn spawn(self: *Rig, io: Io) !void {
        try self.api.group.concurrent(io, Api.serve, .{&self.api});
    }

    fn stop(self: *Rig) void {
        self.api.shutdown();
        self.host.close();
    }
};

/// Provision through the API and return the parsed realm object.
fn provision(ar: std.mem.Allocator, io: Io, port: u16, name: []const u8, quota_json: []const u8) !std.json.Value {
    const body = try std.fmt.allocPrint(ar, "{{\"name\":\"{s}\",\"owner\":\"ops\",\"quota\":{s}}}", .{ name, quota_json });
    const r = try call(ar, io, port, operator_token, "POST", "/v1/realms", body);
    if (r.status != 201) {
        std.debug.print("provision failed: {d} {s}\n", .{ r.status, r.body });
        return error.TestProvisionFailed;
    }
    return parseJson(ar, r.body);
}

fn realmPath(ar: std.mem.Allocator, id: []const u8, suffix: []const u8) ![]u8 {
    return std.fmt.allocPrint(ar, "/v1/realms/{s}{s}", .{ id, suffix });
}

/// Issue a credential through the operator API and return its secret.
fn issueViaApi(ar: std.mem.Allocator, io: Io, port: u16, id: []const u8, cred_id: []const u8) ![]const u8 {
    const body = try std.fmt.allocPrint(ar, "{{\"id\":\"{s}\",\"label\":\"{s} device\"}}", .{ cred_id, cred_id });
    const r = try call(ar, io, port, operator_token, "POST", try realmPath(ar, id, "/credentials"), body);
    if (r.status != 201) return error.TestIssueFailed;
    return fieldStr(try parseJson(ar, r.body), "secret");
}

/// Retry an operator POST while it answers 409 (a connection is still
/// unwinding on the server), for at most a few seconds.
fn postWhenIdle(ar: std.mem.Allocator, io: Io, port: u16, path: []const u8) !Wire {
    var tries: usize = 0;
    while (tries < 400) : (tries += 1) {
        const r = try call(ar, io, port, operator_token, "POST", path, "");
        if (r.status != 409) return r;
        sleepMs(io, 5);
    }
    return error.TestTimeout;
}

/// Wait until no sync connection is live on a realm.
fn waitIdle(io: Io, host: *Host, id: u64) !void {
    var tries: usize = 0;
    while (tries < 400) : (tries += 1) {
        const u = try host.usage(id);
        if (u.connections == 0) return;
        sleepMs(io, 5);
    }
    return error.TestTimeout;
}

fn incOp(dev: u64, seq: u64, path: []const u8) op_mod.Op {
    return .{
        .device = .{ .raw = dev },
        .dev_seq = seq,
        .hlc = .{ .wall = 1000 + seq, .counter = 0 },
        .kind = .inc,
        .collection = "counters",
        .doc = "c1",
        .path = path,
        .value = .{ .int = 1 },
    };
}

test "a realm provisioned through the API is synced against by a real client" {
    const a = testing.allocator;
    var h = try Harness.create(a, "e2e");
    defer h.deinit();

    var rig = try Rig.start(a, h.io, h.host_dir, .{ .operator_token = operator_token, .sync = .never });
    defer rig.stop();
    try rig.spawn(h.io);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    const realm = try provision(ar, h.io, rig.port, "clinic", "{}");
    const id = try fieldStr(realm, "id");
    const sync_port = try portOf(try fieldStr(realm, "endpoint"));
    const secret = try issueViaApi(ar, h.io, rig.port, id, "pixel");

    var c = try client_mod.Client.connect(ar, h.io, .{ .tcp = .{ .host = "127.0.0.1", .port = sync_port } });
    defer c.close();
    _ = try c.hello(ar, .{ .raw = 0xAA }, "phone", secret, "");

    const ops = [_]op_mod.Op{
        .{ .device = .{ .raw = 0xAA }, .dev_seq = 1, .hlc = .{ .wall = 1000, .counter = 0 }, .kind = .set, .collection = "patients", .doc = "p1", .path = "name", .value = .{ .string = "Ada" } },
        .{ .device = .{ .raw = 0xAA }, .dev_seq = 2, .hlc = .{ .wall = 1001, .counter = 0 }, .kind = .inc, .collection = "patients", .doc = "p1", .path = "visits", .value = .{ .int = 2 } },
    };
    const pushed = try c.push(ar, &ops);
    try testing.expectEqual(@as(usize, 2), pushed.accepted);
    const doc = (try c.document(ar, "", "patients", "p1")).?;
    try testing.expectEqualStrings("{\"name\":\"Ada\",\"visits\":2}", doc);

    // Usage is read off the engine, so it agrees with what the client wrote.
    const usage = try call(ar, h.io, rig.port, operator_token, "GET", try realmPath(ar, id, "/usage"), "");
    try testing.expectEqual(@as(u16, 200), usage.status);
    const u = try parseJson(ar, usage.body);
    try testing.expectEqual(@as(i64, 2), try fieldInt(u, "ops"));
    try testing.expectEqualStrings("server", try fieldStr(u, "listener"));
}

test "an operator token is refused as a sync token, and a sync token as an operator token" {
    const a = testing.allocator;
    var h = try Harness.create(a, "tokens");
    defer h.deinit();

    var rig = try Rig.start(a, h.io, h.host_dir, .{ .operator_token = operator_token, .sync = .never });
    defer rig.stop();
    try rig.spawn(h.io);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    const realm = try provision(ar, h.io, rig.port, "tokens", "{}");
    const id = try fieldStr(realm, "id");
    const sync_port = try portOf(try fieldStr(realm, "endpoint"));
    const secret = try issueViaApi(ar, h.io, rig.port, id, "phone");

    // Direction 1: the operator token, presented to the SYNC port, is refused.
    const as_sync = try rawHello(ar, h.io, sync_port, phone_hex, operator_token);
    try testing.expect(std.mem.indexOf(u8, as_sync, "\"code\":\"unauthorised\"") != null);
    var c = try client_mod.Client.connect(ar, h.io, .{ .tcp = .{ .host = "127.0.0.1", .port = sync_port } });
    defer c.close();
    try testing.expectError(error.PeerRefused, c.hello(ar, .{ .raw = 0xBB }, "x", operator_token, ""));
    try testing.expectEqualStrings("token rejected", c.last_error);

    // Direction 2: the sync secret, presented to the OPERATOR API, is refused.
    const as_op = try call(ar, h.io, rig.port, secret, "GET", "/v1/realms", "");
    try testing.expectEqual(@as(u16, 401), as_op.status);
    const as_op_write = try call(ar, h.io, rig.port, secret, "POST", try realmPath(ar, id, "/suspend"), "");
    try testing.expectEqual(@as(u16, 401), as_op_write.status);
    // The refused call changed nothing.
    const still = try call(ar, h.io, rig.port, operator_token, "GET", try realmPath(ar, id, ""), "");
    try testing.expect(std.mem.indexOf(u8, still.body, "\"state\": \"active\"") != null);

    // No token at all is refused too; healthz is the only open route.
    const none = try call(ar, h.io, rig.port, "", "GET", "/v1/realms", "");
    try testing.expectEqual(@as(u16, 401), none.status);
    const health = try call(ar, h.io, rig.port, "", "GET", "/v1/healthz", "");
    try testing.expectEqual(@as(u16, 200), health.status);

    // The sync secret still works where it belongs.
    const as_sync_ok = try rawHello(ar, h.io, sync_port, phone_hex, secret);
    try testing.expect(std.mem.indexOf(u8, as_sync_ok, "\"t\":\"welcome\"") != null);

    // Listing credentials never returns a secret.
    const listing = try call(ar, h.io, rig.port, operator_token, "GET", try realmPath(ar, id, "/credentials"), "");
    try testing.expect(std.mem.indexOf(u8, listing.body, secret) == null);
    try testing.expect(std.mem.indexOf(u8, listing.body, "\"phone\"") != null);
}

test "a suspended realm refuses a sync and names why, and resumed it works" {
    const a = testing.allocator;
    var h = try Harness.create(a, "suspend");
    defer h.deinit();

    var rig = try Rig.start(a, h.io, h.host_dir, .{ .operator_token = operator_token, .sync = .never });
    defer rig.stop();
    try rig.spawn(h.io);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    const realm = try provision(ar, h.io, rig.port, "suspect", "{}");
    const id = try fieldStr(realm, "id");
    const sync_port = try portOf(try fieldStr(realm, "endpoint"));
    const secret = try issueViaApi(ar, h.io, rig.port, id, "phone");
    {
        var c = try client_mod.Client.connect(ar, h.io, .{ .tcp = .{ .host = "127.0.0.1", .port = sync_port } });
        defer c.close();
        _ = try c.hello(ar, .{ .raw = 0xAA }, "phone", secret, "");
    }

    const s = try postWhenIdle(ar, h.io, rig.port, try realmPath(ar, id, "/suspend"));
    try testing.expectEqual(@as(u16, 200), s.status);
    try testing.expect(std.mem.indexOf(u8, s.body, "\"state\": \"suspended\"") != null);

    // The refusal is a named reason, not a bare connection error, and it holds
    // even for the correct credential.
    const refusal = try rawHello(ar, h.io, sync_port, phone_hex, secret);
    try testing.expect(std.mem.indexOf(u8, refusal, "\"code\":\"realm_suspended\"") != null);
    try testing.expect(std.mem.indexOf(u8, refusal, "suspended") != null);

    // Resume: the same credential, the same port, and the sync works.
    const r = try call(ar, h.io, rig.port, operator_token, "POST", try realmPath(ar, id, "/resume"), "");
    try testing.expectEqual(@as(u16, 200), r.status);
    var c2 = try client_mod.Client.connect(ar, h.io, .{ .tcp = .{ .host = "127.0.0.1", .port = sync_port } });
    defer c2.close();
    _ = try helloReported(&c2, ar, .{ .raw = 0xAA }, "phone", secret, "");
    const pushed = try c2.push(ar, &[_]op_mod.Op{incOp(0xAA, 1, "n")});
    try testing.expectEqual(@as(usize, 1), pushed.accepted);
}

test "the LRU evicts the coldest realm under the ceiling, and eviction loses no writes" {
    const a = testing.allocator;
    var h = try Harness.create(a, "lru");
    defer h.deinit();

    var rig = try Rig.start(a, h.io, h.host_dir, .{ .operator_token = operator_token, .sync = .never });
    defer rig.stop();
    try rig.spawn(h.io);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    const alpha = try rig.host.createRealm(.{ .name = "alpha" });
    const sec = try rig.host.issueCredential(alpha, .{ .id = "writer" });
    defer a.free(sec);
    const port_a = (try rig.host.view(ar, alpha)).port;

    var ops: [30]op_mod.Op = undefined;
    for (&ops, 0..) |*o, i| o.* = incOp(0xAA, i + 1, "n");
    {
        var c = try client_mod.Client.connect(ar, h.io, .{ .tcp = .{ .host = "127.0.0.1", .port = port_a } });
        defer c.close();
        _ = try c.hello(ar, .{ .raw = 0xAA }, "writer", sec, "");
        const pushed = try c.push(ar, &ops);
        try testing.expectEqual(@as(usize, 30), pushed.accepted);
    }
    try waitIdle(h.io, rig.host, alpha);

    // The ceiling is exactly what alpha costs, plus a little: nothing else fits.
    const ua = try rig.host.usage(alpha);
    try testing.expectEqual(@as(usize, 30), ua.ops);
    rig.host.options.resident_ceiling = ua.resident_bytes + 10;

    // A second realm forces alpha out. Alpha has no connection, so it is the
    // coldest eligible realm.
    const beta = try rig.host.createRealm(.{ .name = "beta" });
    try testing.expect(!rig.host.isLoaded(alpha));
    try testing.expect(rig.host.isLoaded(beta));

    // Alpha's port is not a bare refusal: it names the state, and that the
    // realm is loading.
    const first = try rawHello(ar, h.io, port_a, phone_hex, sec);
    try testing.expect(std.mem.indexOf(u8, first, "\"code\":\"realm_loading\"") != null);

    // The retry reaches the server. Alpha loads again, and beta, now the
    // coldest, is evicted to make room.
    var tries: usize = 0;
    var c2_ok = false;
    while (tries < 400 and !c2_ok) : (tries += 1) {
        const probe = try rawHello(ar, h.io, port_a, phone_hex, sec);
        if (std.mem.indexOf(u8, probe, "\"t\":\"welcome\"") != null) {
            c2_ok = true;
        } else {
            sleepMs(h.io, 5);
        }
    }
    try testing.expect(c2_ok);
    try testing.expect(rig.host.isLoaded(alpha));
    try testing.expect(!rig.host.isLoaded(beta));

    // Nothing was lost in the round trip: the counter holds every increment,
    // and the log holds every op.
    var c3 = try client_mod.Client.connect(ar, h.io, .{ .tcp = .{ .host = "127.0.0.1", .port = port_a } });
    defer c3.close();
    _ = try helloReported(&c3, ar, .{ .raw = 0xBB }, "reader", sec, "");
    const doc = (try c3.document(ar, "", "counters", "c1")).?;
    try testing.expectEqualStrings("{\"n\":30}", doc);
    try testing.expectEqual(@as(usize, 30), (try rig.host.usage(alpha)).ops);
}

test "a quota refuses a write past the realm's ceiling" {
    const a = testing.allocator;
    var h = try Harness.create(a, "quota");
    defer h.deinit();

    var rig = try Rig.start(a, h.io, h.host_dir, .{ .operator_token = operator_token, .sync = .never });
    defer rig.stop();
    try rig.spawn(h.io);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    const realm = try provision(ar, h.io, rig.port, "capped", "{\"max_log_bytes\": 600}");
    const id = try fieldStr(realm, "id");
    const sync_port = try portOf(try fieldStr(realm, "endpoint"));
    const secret = try issueViaApi(ar, h.io, rig.port, id, "phone");

    var c = try client_mod.Client.connect(ar, h.io, .{ .tcp = .{ .host = "127.0.0.1", .port = sync_port } });
    defer c.close();
    _ = try c.hello(ar, .{ .raw = 0xAA }, "phone", secret, "");

    var ops: [20]op_mod.Op = undefined;
    for (&ops, 0..) |*o, i| o.* = incOp(0xAA, i + 1, "n");
    const pushed = try c.push(ar, &ops);
    try testing.expect(pushed.accepted > 0);
    try testing.expect(pushed.rejected > 0);
    try testing.expectEqualStrings("LogFull", pushed.first_error.?);

    // The ceiling bounds the file, and the accepted ops are the ones that fit.
    const u = try rig.host.usage((try ids_parse(id)).raw);
    try testing.expect(u.bytes <= 600);
    try testing.expectEqual(pushed.accepted, u.ops);
}

test "a realm is deleted in two steps: marked and still readable, then purged" {
    const a = testing.allocator;
    var h = try Harness.create(a, "delete");
    defer h.deinit();

    const root = h.host_dir;
    var rig = try Rig.start(a, h.io, root, .{ .operator_token = operator_token, .sync = .never });
    defer rig.stop();
    try rig.spawn(h.io);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    const realm = try provision(ar, h.io, rig.port, "gamma", "{}");
    const id = try fieldStr(realm, "id");
    const rel_dir = try fieldStr(realm, "dir");
    const sync_port = try portOf(try fieldStr(realm, "endpoint"));
    const secret = try issueViaApi(ar, h.io, rig.port, id, "phone");
    const id_raw = (try ids_parse(id)).raw;
    {
        var c = try client_mod.Client.connect(ar, h.io, .{ .tcp = .{ .host = "127.0.0.1", .port = sync_port } });
        defer c.close();
        _ = try c.hello(ar, .{ .raw = 0xAA }, "phone", secret, "");
        const ops = [_]op_mod.Op{
            .{ .device = .{ .raw = 0xAA }, .dev_seq = 1, .hlc = .{ .wall = 1000, .counter = 0 }, .kind = .set, .collection = "patients", .doc = "p1", .path = "name", .value = .{ .string = "Ada" } },
            .{ .device = .{ .raw = 0xAA }, .dev_seq = 2, .hlc = .{ .wall = 1001, .counter = 0 }, .kind = .set, .collection = "patients", .doc = "p1", .path = "ward", .value = .{ .string = "A" } },
        };
        _ = try c.push(ar, &ops);
    }
    try waitIdle(h.io, rig.host, id_raw);

    // Step one: mark. The realm stops serving sync, and keeps its data.
    const marked = try postWhenIdle(ar, h.io, rig.port, try realmPath(ar, id, "/delete"));
    try testing.expectEqual(@as(u16, 200), marked.status);
    const purge_at: u64 = @intCast(try fieldInt(try parseJson(ar, marked.body), "purge_at_ms"));
    try testing.expect(purge_at > 0);

    const refusal = try rawHello(ar, h.io, sync_port, phone_hex, secret);
    try testing.expect(std.mem.indexOf(u8, refusal, "\"code\":\"realm_archived\"") != null);

    // Still readable: the engine returns the document, and the operator sees
    // every op.
    const doc = (try rig.host.documentJson(id_raw, "", "patients", "p1")).?;
    defer a.free(doc);
    try testing.expectEqualStrings("{\"name\":\"Ada\",\"ward\":\"A\"}", doc);
    const usage = try call(ar, h.io, rig.port, operator_token, "GET", try realmPath(ar, id, "/usage"), "");
    try testing.expectEqual(@as(i64, 2), try fieldInt(try parseJson(ar, usage.body), "ops"));

    // Step two is refused until the retention window has passed.
    const early = try call(ar, h.io, rig.port, operator_token, "POST", try realmPath(ar, id, "/purge"), "");
    try testing.expectEqual(@as(u16, 409), early.status);
    try testing.expect(std.mem.indexOf(u8, early.body, "RetentionNotElapsed") != null);
    const still_there = try call(ar, h.io, rig.port, operator_token, "GET", try realmPath(ar, id, ""), "");
    try testing.expectEqual(@as(u16, 200), still_there.status);

    // Cross the window, and purge.
    rig.host.clock_ms = purge_at;
    const purged = try call(ar, h.io, rig.port, operator_token, "POST", try realmPath(ar, id, "/purge"), "");
    try testing.expectEqual(@as(u16, 200), purged.status);
    const gone = try call(ar, h.io, rig.port, operator_token, "GET", try realmPath(ar, id, ""), "");
    try testing.expectEqual(@as(u16, 404), gone.status);
    const abs = try std.fs.path.join(ar, &.{ root, rel_dir });
    try testing.expectError(error.FileNotFound, Dir.cwd().access(h.io, abs, .{}));
}

test "a revoked credential is refused on the next connection" {
    const a = testing.allocator;
    var h = try Harness.create(a, "revoke");
    defer h.deinit();

    var rig = try Rig.start(a, h.io, h.host_dir, .{ .operator_token = operator_token, .sync = .never });
    defer rig.stop();
    try rig.spawn(h.io);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    const realm = try provision(ar, h.io, rig.port, "delta", "{}");
    const id = try fieldStr(realm, "id");
    const sync_port = try portOf(try fieldStr(realm, "endpoint"));
    const secret = try issueViaApi(ar, h.io, rig.port, id, "tablet");

    {
        var c = try client_mod.Client.connect(ar, h.io, .{ .tcp = .{ .host = "127.0.0.1", .port = sync_port } });
        defer c.close();
        _ = try c.hello(ar, .{ .raw = 0xAA }, "tablet", secret, "");
    }

    const rv = try call(ar, h.io, rig.port, operator_token, "POST", try realmPath(ar, id, "/credentials/tablet/revoke"), "");
    try testing.expectEqual(@as(u16, 200), rv.status);

    // The running server picks up the revocation on the next hello.
    const after = try rawHello(ar, h.io, sync_port, phone_hex, secret);
    try testing.expect(std.mem.indexOf(u8, after, "\"code\":\"unauthorised\"") != null);
    var c2 = try client_mod.Client.connect(ar, h.io, .{ .tcp = .{ .host = "127.0.0.1", .port = sync_port } });
    defer c2.close();
    try testing.expectError(error.PeerRefused, c2.hello(ar, .{ .raw = 0xAA }, "tablet", secret, ""));

    // Revoking twice is a no-op the operator can see.
    const again = try call(ar, h.io, rig.port, operator_token, "POST", try realmPath(ar, id, "/credentials/tablet/revoke"), "");
    try testing.expectEqual(@as(u16, 404), again.status);
}

test "a realm larger than the resident ceiling is refused, and the refusal is named" {
    const a = testing.allocator;
    var h = try Harness.create(a, "toobig");
    defer h.deinit();
    const root = h.host_dir;

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    const host1 = try Host.open(a, h.io, root, .{ .operator_token = operator_token, .sync = .never });
    const id = try host1.createRealm(.{ .name = "heavy" });
    const port = (try host1.view(ar, id)).port;
    host1.close();

    // Reopen with a ceiling no realm can fit under.
    const host2 = try Host.open(a, h.io, root, .{ .operator_token = operator_token, .sync = .never, .resident_ceiling = 1 });
    defer host2.close();
    try testing.expectError(error.RealmTooLarge, host2.usage(id));
    try testing.expectError(error.RealmTooLarge, host2.createRealm(.{ .name = "new" }));

    // The sync port says so, by name, and does not pretend the realm is missing.
    const refusal = try rawHello(ar, h.io, port, phone_hex, "x");
    try testing.expect(std.mem.indexOf(u8, refusal, "\"code\":\"realm_too_large\"") != null);
}

test "the registry survives a restart, and a suspended realm stays suspended" {
    const a = testing.allocator;
    var h = try Harness.create(a, "restart");
    defer h.deinit();
    const root = h.host_dir;

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    const host1 = try Host.open(a, h.io, root, .{ .operator_token = operator_token, .sync = .never });
    const id = try host1.createRealm(.{
        .name = "kept",
        .owner = "ops",
        .quota = .{ .max_log_bytes = 4096, .max_devices = 7 },
    });
    try host1.suspendRealm(id);
    host1.close();

    const host2 = try Host.open(a, h.io, root, .{ .operator_token = operator_token, .sync = .never });
    defer host2.close();
    const r = try host2.view(ar, id);
    try testing.expectEqualStrings("kept", r.name);
    try testing.expectEqualStrings("ops", r.owner);
    try testing.expectEqual(State.suspended, r.state);
    try testing.expectEqual(@as(u64, 4096), r.quota.max_log_bytes);
    try testing.expectEqual(@as(u32, 7), r.quota.max_devices);

    // A fresh process answers on the same port with the same reason.
    const refusal = try rawHello(ar, h.io, r.port, phone_hex, "x");
    try testing.expect(std.mem.indexOf(u8, refusal, "\"code\":\"realm_suspended\"") != null);
}

test "a weak operator token and a non-loopback operator bind are both refused" {
    const a = testing.allocator;
    var h = try Harness.create(a, "refuse");
    defer h.deinit();
    const root = h.host_dir;

    try testing.expectError(error.WeakOperatorToken, Host.open(a, h.io, root, .{ .operator_token = "short" }));

    const host = try Host.open(a, h.io, root, .{ .operator_token = operator_token, .sync = .never });
    defer host.close();
    var api = Api.init(host, a, h.io);
    try testing.expectError(error.RefusingOpenBind, api.bind("0.0.0.0:0"));
}

test "the residentBytes arithmetic matches the measured factor" {
    try testing.expectEqual(@as(u64, 0), residentBytes(0));
    try testing.expectEqual(@as(u64, 2100), residentBytes(1000));
    // 47 MB on disk is about 98.7 MB resident; the measurement was ~93 MiB.
    try testing.expect(residentBytes(47 * 1000 * 1000) > 90 * 1000 * 1000);
}

fn ids_parse(hex: []const u8) !DeviceId {
    return DeviceId.parse(hex);
}

test "archive is terminal, and only the delete mark leaves it" {
    const a = testing.allocator;
    var h = try Harness.create(a, "archive");
    defer h.deinit();

    var rig = try Rig.start(a, h.io, h.host_dir, .{ .operator_token = operator_token, .sync = .never });
    defer rig.stop();
    try rig.spawn(h.io);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    const realm = try provision(ar, h.io, rig.port, "epsilon", "{}");
    const id = try fieldStr(realm, "id");
    const sync_port = try portOf(try fieldStr(realm, "endpoint"));
    const secret = try issueViaApi(ar, h.io, rig.port, id, "phone");

    const arc = try postWhenIdle(ar, h.io, rig.port, try realmPath(ar, id, "/archive"));
    try testing.expectEqual(@as(u16, 200), arc.status);
    try testing.expect(std.mem.indexOf(u8, arc.body, "\"state\": \"archived\"") != null);

    // Archived realms are not resumed or re-suspended: the operator gets a
    // conflict, not a silent state change.
    const res = try call(ar, h.io, rig.port, operator_token, "POST", try realmPath(ar, id, "/resume"), "");
    try testing.expectEqual(@as(u16, 409), res.status);
    const sus = try call(ar, h.io, rig.port, operator_token, "POST", try realmPath(ar, id, "/suspend"), "");
    try testing.expectEqual(@as(u16, 409), sus.status);

    const refusal = try rawHello(ar, h.io, sync_port, phone_hex, secret);
    try testing.expect(std.mem.indexOf(u8, refusal, "\"code\":\"realm_archived\"") != null);

    // The only way out is the two-step delete, which is still open to it.
    const mark = try call(ar, h.io, rig.port, operator_token, "POST", try realmPath(ar, id, "/delete"), "");
    try testing.expectEqual(@as(u16, 200), mark.status);
    const again = try call(ar, h.io, rig.port, operator_token, "POST", try realmPath(ar, id, "/delete"), "");
    try testing.expectEqual(@as(u16, 409), again.status);
}

test "list and usage report the realm, its live connections, its devices and its activity" {
    const a = testing.allocator;
    var h = try Harness.create(a, "usage");
    defer h.deinit();

    var rig = try Rig.start(a, h.io, h.host_dir, .{ .operator_token = operator_token, .sync = .never });
    defer rig.stop();
    try rig.spawn(h.io);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    const realm = try provision(ar, h.io, rig.port, "zeta", "{}");
    const id = try fieldStr(realm, "id");
    const sync_port = try portOf(try fieldStr(realm, "endpoint"));
    const secret = try issueViaApi(ar, h.io, rig.port, id, "phone");

    const listing = try call(ar, h.io, rig.port, operator_token, "GET", "/v1/realms", "");
    try testing.expectEqual(@as(u16, 200), listing.status);
    try testing.expect(std.mem.indexOf(u8, listing.body, id) != null);

    var c = try client_mod.Client.connect(ar, h.io, .{ .tcp = .{ .host = "127.0.0.1", .port = sync_port } });
    defer c.close();
    _ = try c.hello(ar, .{ .raw = 0xAA }, "phone", secret, "");
    _ = try c.push(ar, &[_]op_mod.Op{incOp(0xAA, 1, "n")});

    // Live: the connection is counted while it is open, and the device that
    // wrote an op is counted too.
    const live = try call(ar, h.io, rig.port, operator_token, "GET", try realmPath(ar, id, "/usage"), "");
    const lu = try parseJson(ar, live.body);
    try testing.expectEqual(@as(i64, 1), try fieldInt(lu, "connections"));
    try testing.expectEqual(@as(i64, 1), try fieldInt(lu, "devices"));
    try testing.expectEqual(@as(i64, 1), try fieldInt(lu, "ops"));
    try testing.expectEqual(@as(i64, 1), try fieldInt(lu, "credentials_live"));
    try testing.expect((try fieldInt(lu, "last_activity_ms")) > 0);
    try testing.expect((try fieldInt(lu, "resident_bytes")) > 0);
}

test "a device quota refuses the credential past the realm's ceiling" {
    const a = testing.allocator;
    var h = try Harness.create(a, "devquota");
    defer h.deinit();

    var rig = try Rig.start(a, h.io, h.host_dir, .{ .operator_token = operator_token, .sync = .never });
    defer rig.stop();
    try rig.spawn(h.io);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    const realm = try provision(ar, h.io, rig.port, "eta", "{\"max_devices\": 1}");
    const id = try fieldStr(realm, "id");
    _ = try issueViaApi(ar, h.io, rig.port, id, "first");
    const second = try call(ar, h.io, rig.port, operator_token, "POST", try realmPath(ar, id, "/credentials"), "{\"id\":\"second\"}");
    try testing.expectEqual(@as(u16, 409), second.status);
    try testing.expect(std.mem.indexOf(u8, second.body, "QuotaExceeded") != null);
}

test "the host key is written owner-only" {
    const a = testing.allocator;
    var h = try Harness.create(a, "hostkey");
    defer h.deinit();

    const host = try Host.open(a, h.io, h.host_dir, .{ .operator_token = operator_token, .sync = .never });
    defer host.close();
    const path = try std.fs.path.join(a, &.{ h.host_dir, host_key_file });
    defer a.free(path);
    const st = try Dir.cwd().statFile(h.io, path, .{});
    try testing.expectEqual(@as(u32, 0), @as(u32, @intCast(st.permissions.toMode())) & 0o077);
}

test "a second control plane on the same root is refused while the first runs" {
    const a = testing.allocator;
    var h = try Harness.create(a, "lock");
    defer h.deinit();

    const first = try Host.open(a, h.io, h.host_dir, .{ .operator_token = operator_token, .sync = .never });
    defer first.close();
    try testing.expectError(error.HostBusy, Host.open(a, h.io, h.host_dir, .{ .operator_token = operator_token, .sync = .never }));
}

test "a corrupt registry is refused at open, with nothing leaked or freed twice" {
    const a = testing.allocator;
    var h = try Harness.create(a, "corrupt");
    defer h.deinit();
    try Dir.cwd().createDirPath(h.io, h.host_dir);
    try store_mod.writeFileAtomicIn(a, h.io, h.host_dir, registry_file, "{not json");
    try testing.expectError(error.RegistryCorrupt, Host.open(a, h.io, h.host_dir, .{ .operator_token = operator_token, .sync = .never }));
    // The lock was released on the failure path, so a repaired host can open.
    try store_mod.writeFileAtomicIn(a, h.io, h.host_dir, registry_file, "{\"format\": 1, \"realms\": []}");
    const host = try Host.open(a, h.io, h.host_dir, .{ .operator_token = operator_token, .sync = .never });
    host.close();
}
