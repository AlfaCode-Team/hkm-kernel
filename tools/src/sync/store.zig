//! A realm — one synchronising data set on one replica, on disk.
//!
//! LAYOUT
//!     <dir>/realm.json    identity: realm id, THIS replica's device id, format
//!     <dir>/oplog.hkml    the append-only log (log.zig)
//!     <dir>/devices.json  every device seen, and how far each has acknowledged
//!
//! A server realm and a phone realm are the SAME structure. There is no
//! "client mode": a device holds a complete, verifiable log of the ops it has,
//! writes offline into it, and converges with anyone it later talks to. That is
//! the difference from Firebase and Atlas Device Sync, where the device's copy
//! is a cache with a queue in front of it and the authority is a service you
//! cannot run yourself. Here the authority is the op set, and the server is
//! simply the replica everyone can reach.
//!
//! WHERE dev_seq COMES FROM
//!     A device's own op counter is DERIVED at open — one past the highest
//!     `dev_seq` this device already has in the log — rather than persisted in
//!     realm.json. A counter in a side file can be rolled back by a restore, a
//!     stale copy or a crash between two writes, and reusing a dev_seq means
//!     two different ops share an id: the second is silently deduplicated away
//!     and that write is gone. Deriving it cannot drift from the log, because
//!     it IS the log.

const std = @import("std");
const builtin = @import("builtin");
const log_mod = @import("log.zig");
const vault = @import("vault.zig");
const scope_mod = @import("scope.zig");
const op_mod = @import("op.zig");
const crdt = @import("crdt.zig");
const hlc = @import("hlc.zig");
const ids = @import("ids.zig");
const value_mod = @import("value.zig");

const Io = std.Io;
const Dir = std.Io.Dir;
const Op = op_mod.Op;
const Value = value_mod.Value;
const DeviceId = ids.DeviceId;

pub const realm_file = "realm.json";
pub const lock_file = "lock";
pub const oplog_file = "oplog.hkml";
pub const devices_file = "devices.json";
pub const peers_file = "peers.json";
pub const consumers_file = "consumers.json";

pub const format_version: u32 = 1;

pub const OpenError = error{
    NotARealm,
    UnsupportedRealmFormat,
    RealmAlreadyExists,
    InvalidRealmMeta,
    /// Another process already holds this realm for writing.
    ///
    /// Nothing used to stop two of them. Two `hkm sync serve` processes on one
    /// directory, or a server plus any ordinary `hkm sync set`, each kept
    /// their own in-memory copy of the log and appended at their own offsets —
    /// so the second write landed on top of the first. BOTH writers were told
    /// their write was committed, and one of them was gone. A device that is
    /// told its push succeeded drops it from its outbox, so the loss is final
    /// and silent.
    RealmBusy,
} || std.mem.Allocator.Error || log_mod.OpenError || Dir.WriteFileError ||
    Dir.ReadFileAllocError || Dir.CreateDirPathError;

pub const WriteError = error{
    ClockDriftTooLarge,
} || log_mod.AppendError;

pub const Meta = struct {
    /// Human name of the realm, e.g. `clinic-kampala`.
    name: []const u8,
    /// Shared across every replica of the realm; a device refuses to sync with
    /// a server holding a different one, which is what stops a mis-pointed
    /// client from merging two unrelated data sets into one log.
    realm_id: u64,
    /// THIS replica.
    device: DeviceId,
    created_ms: u64,
};

pub const DeviceRecord = struct {
    id: DeviceId,
    name: []const u8 = "",
    /// Highest log sequence this device has confirmed it has. The prune
    /// horizon is the minimum of these.
    acked: u64 = 0,
    last_seen_ms: u64 = 0,
    /// Ops this device has authored in our log.
    ops: u64 = 0,
    /// Retired by an operator: still listed, still has its ops in the log, but
    /// no longer holds compaction back.
    ///
    /// A FLAG rather than a deletion, because the device table is rebuilt from
    /// the log at every open — a device with ops in the log reappears there
    /// whether or not devices.json still lists it. Deleting the record made
    /// `hkm sync forget` look like it had worked and quietly undid itself on
    /// the next command, which is the worst of both outcomes: an operator who
    /// believes a dead phone has been retired, and a log that still cannot be
    /// reclaimed.
    forgotten: bool = false,
};

pub const ApplyOutcome = struct {
    accepted: usize = 0,
    duplicates: usize = 0,
    rejected: usize = 0,
    /// The log sequence after applying — what the sender stores as its cursor.
    cursor: u64 = 0,
    /// First rejection's reason, for a caller that reports one line.
    first_error: ?[]const u8 = null,
    /// How many of `rejected` were refused for a reason that MAY NOT HOLD
    /// NEXT TIME — a clock that is too far ahead, a log at its ceiling, a
    /// failed allocation. See `retryableRejection`.
    retryable: usize = 0,
    /// The position IN THE BATCH of the first retryable rejection, so a
    /// caller can work out which op to ask for again. An index rather than a
    /// sequence number because the local sequence of a rejected op does not
    /// exist — it was never appended.
    first_retryable_index: ?usize = null,

    /// Record one rejection, classified.
    pub fn note(self: *ApplyOutcome, e: anyerror, batch_index: usize) void {
        self.rejected += 1;
        if (self.first_error == null) self.first_error = @errorName(e);
        if (retryableRejection(e)) {
            self.retryable += 1;
            if (self.first_retryable_index == null) self.first_retryable_index = batch_index;
        }
    }
};

/// Whether a rejected op is worth asking for again.
///
/// This distinction is the difference between a sync engine that keeps every
/// write and one that quietly drops some. A caller that advances its pull
/// cursor past a rejection has said "I have this", and on an acknowledged
/// cursor the PEER may then compact the record away — so a transient refusal
/// treated as permanent is not a delayed op, it is a lost one.
///
///   * `ClockDriftTooLarge` — the sender's clock is further ahead of ours than
///     `max_drift_ms`. Clocks converge; this op is fine in five minutes.
///   * `LogFull` / `LogTooLarge` — the local oplog is at its ceiling. A
///     compaction or a raised ceiling makes room.
///   * `OutOfMemory` — nothing is wrong with the op at all.
///
/// Everything else is a property of the op itself — a name that breaks the
/// grammar, a counter delta that is not a number, a path where none is
/// allowed — and asking for it again returns the same bytes and the same
/// refusal, forever.
pub fn retryableRejection(e: anyerror) bool {
    return switch (e) {
        error.ClockDriftTooLarge,
        error.LogFull,
        error.LogTooLarge,
        error.OutOfMemory,
        => true,
        else => false,
    };
}

/// Hard ceiling on registered devices.
///
/// Every `hello` from an unknown id registers one, and a registered device's
/// acknowledgement cursor vetoes compaction for good — so anyone holding the
/// token could mint ids until the device table was enormous and the log could
/// never be reclaimed. Ten thousand is far past any real fleet for one realm
/// and far below the point where it is a weapon.
pub const max_devices: usize = 10_000;

/// A named, durable read position in the log — the engine's consumer group.
///
/// A DEVICE cursor answers "has this replica received the change". A CONSUMER
/// GROUP cursor answers "has this pipeline processed the change", and the two
/// are different questions with different owners: a billing job, a webhook
/// relay, a search indexer and an analytics loader each read the whole realm
/// at their own pace and none of them is a replica of it.
///
/// Why it is here at all, rather than left to the reader to remember: a reader
/// that stores its own offset elsewhere has an offset the log knows nothing
/// about, so compaction will happily reclaim records the reader has not seen.
/// A committed offset held INSIDE the realm is what lets `pruneHorizon` refuse
/// to drop them. That is the whole of "it does not lose data" — not a stronger
/// disk, a floor under the thing that deletes.
pub const ConsumerGroup = struct {
    /// Group name, owned by the store.
    name: []const u8,
    /// Highest sequence this group has COMMITTED. Records above it are
    /// undelivered as far as the realm is concerned.
    offset: u64 = 0,
    created_ms: u64 = 0,
    last_ms: u64 = 0,
    /// Set by an operator to release the group's hold on compaction without
    /// deleting the record of it having existed.
    retired: bool = false,
};

/// Ceiling on consumer groups, for the same reason `max_devices` exists: every
/// group holds the prune horizon down, so an unbounded number of them is an
/// unbounded hold on the disk. Two hundred and fifty-six is far more pipelines
/// than one realm has and far below the point where it is a weapon.
pub const max_consumer_groups: usize = 256;

pub const Store = struct {
    allocator: std.mem.Allocator,
    io: Io,
    dir: []const u8,
    /// Held for the lifetime of a writable store. Null for a read-only one,
    /// which takes no lock on purpose: `verify`, `stat` and `log` have to work
    /// against a realm a server is currently serving.
    lock: ?Io.File = null,
    meta: Meta,
    log: log_mod.Log,
    /// False ONLY inside the window where the live log has been closed and its
    /// replacement is not open yet — `rekey` and `compact` both close, rename
    /// and reopen. `Log.close` ends with `self.* = undefined`, which is a real
    /// 0xAA fill in a safe build, so if the rename or the reopen fails the
    /// caller's `defer store.close()` would close that garbage. The rewrite
    /// itself is already safe at that point (the bytes on disk are a complete
    /// log either way); this is about not crashing on the way out.
    log_live: bool = true,
    clock: hlc.Clock,
    devices: std.ArrayList(DeviceRecord) = .empty,
    /// Named consumer groups, loaded at open and persisted on every commit.
    consumers: std.ArrayList(ConsumerGroup) = .empty,
    /// (partition, collection, doc) → the log entries that touch it.
    ///
    /// Every read of a document used to scan the WHOLE log: `get` was O(ops),
    /// `ls` was O(documents × ops), and the server did that scan while holding
    /// the one lock that every other device's push and pull waits on — so any
    /// client could stall the realm by asking for a document in a loop. The
    /// index costs one u32 per op and turns a materialise into a fold over
    /// just that document's ops.
    doc_index: std.StringHashMapUnmanaged(std.ArrayListUnmanaged(u32)) = .empty,
    /// Set when an index update could not be allocated. A read repairs the
    /// index before answering rather than answering from a version of it that
    /// is missing an op — a silently incomplete document is worse than a slow
    /// one.
    index_dirty: bool = false,
    next_dev_seq: u64 = 1,
    /// Bumped on every accepted write. A long-polling subscriber waits on this
    /// rather than on a timer, so a change reaches a device in the time it
    /// takes to write it, not on the next poll.
    change_generation: u32 = 0,

    pub const Options = struct {
        sync: log_mod.SyncMode = .always,
        read_only: bool = false,
        /// Skip the realm lock. ONLY for a caller that already holds it, or a
        /// test that deliberately opens the same realm twice.
        no_lock: bool = false,
        max_drift_ms: u64 = hlc.default_max_drift_ms,
        max_bytes: usize = log_mod.default_max_bytes,
        /// Encryption at rest for the OPLOG — which is every op, and so every
        /// document, value, name and membership in the realm. The side files
        /// (`realm.json`, `devices.json`, `peers.json`, `consumers.json`,
        /// `creds.json`) stay legible on purpose; see the note at the top of
        /// `vault.zig` for what that does and does not leave exposed.
        ///
        /// Mismatched against the realm on disk, `open` FAILS — `KeyRequired`
        /// one way, `NotEncrypted` the other. Changing a realm from one to
        /// the other is `Store.rekey`, never a side effect of opening it.
        secret: vault.Secret = .none,
    };

    /// Create a realm. Fails if one is already there — overwriting a realm
    /// would discard a log, and a log is the only copy of the writes in it.
    pub fn create(
        allocator: std.mem.Allocator,
        io: Io,
        dir: []const u8,
        name: []const u8,
        wall_ms: u64,
        options: Options,
    ) OpenError!Store {
        try Dir.cwd().createDirPath(io, dir);

        const meta_path = try std.fs.path.join(allocator, &.{ dir, realm_file });
        defer allocator.free(meta_path);
        if (fileExists(io, meta_path)) return error.RealmAlreadyExists;

        var seed: [16]u8 = undefined;
        io.random(&seed);
        const meta: Meta = .{
            .name = try allocator.dupe(u8, name),
            .realm_id = std.mem.readInt(u64, seed[0..8], .little),
            .device = .{ .raw = std.mem.readInt(u64, seed[8..16], .little) },
            .created_ms = wall_ms,
        };
        // The store takes ownership of `meta.name` only once it exists. Every
        // way out before that has to give it back — a failed open leaked the
        // realm's name, on this path and on `open`'s.
        errdefer allocator.free(meta.name);

        const json = try renderMeta(allocator, meta);
        defer allocator.free(json);
        try Dir.cwd().writeFile(io, .{ .sub_path = meta_path, .data = json });

        // If the log will not open, take the identity file back off disk.
        // `fileExists` above proved the realm did not exist, so this deletes
        // only what this call just wrote — there is nothing of the user's to
        // lose. Without it a failure here leaves a directory that LOOKS like
        // a realm and carries a RANDOM realm id: `create` then refuses it as
        // RealmAlreadyExists, so the operation is not retryable, and a clone
        // that got this far never reaches `adoptRealm`, so every later sync
        // against the real peer is RealmMismatch for good. Found by the
        // C-ABI binding work, which has to make `clone` idempotent.
        errdefer Dir.cwd().deleteFile(io, meta_path) catch {};

        return try openWithMeta(allocator, io, dir, meta, options);
    }

    pub fn open(allocator: std.mem.Allocator, io: Io, dir: []const u8, options: Options) OpenError!Store {
        const meta_path = try std.fs.path.join(allocator, &.{ dir, realm_file });
        defer allocator.free(meta_path);

        const raw = Dir.cwd().readFileAlloc(io, meta_path, allocator, .limited(1 << 20)) catch
            return error.NotARealm;
        defer allocator.free(raw);

        const meta = try parseMeta(allocator, raw);
        errdefer allocator.free(meta.name);
        return try openWithMeta(allocator, io, dir, meta, options);
    }

    fn openWithMeta(
        allocator: std.mem.Allocator,
        io: Io,
        dir: []const u8,
        meta: Meta,
        options: Options,
    ) OpenError!Store {
        // THE LOCK COMES FIRST — before the log is read, so no two writers
        // ever hold the same history in memory at once.
        var lock: ?Io.File = null;
        if (!options.read_only and !options.no_lock) {
            const lock_path = try std.fs.path.join(allocator, &.{ dir, lock_file });
            defer allocator.free(lock_path);
            lock = Dir.cwd().createFile(io, lock_path, .{
                .truncate = false,
                .lock = .exclusive,
                .lock_nonblocking = true,
            }) catch |e| switch (e) {
                error.WouldBlock => return error.RealmBusy,
                // A filesystem with no advisory locks (some network mounts)
                // must not silently become the unprotected case, but neither
                // can it stop a realm from opening at all. The caller is told
                // via `lock == null` and warns.
                error.FileLocksUnsupported => null,
                else => |other| return other,
            };
        }
        errdefer if (lock) |f| f.close(io);

        const oplog_path = try std.fs.path.join(allocator, &.{ dir, oplog_file });
        defer allocator.free(oplog_path);

        var log = try log_mod.Log.open(allocator, io, oplog_path, .{
            .sync = options.sync,
            .read_only = options.read_only,
            .max_bytes = options.max_bytes,
            .secret = options.secret,
        });
        errdefer log.close();

        var self: Store = .{
            .allocator = allocator,
            .io = io,
            .dir = try allocator.dupe(u8, dir),
            .lock = lock,
            .meta = meta,
            .log = log,
            .clock = .init(options.max_drift_ms),
        };
        // Everything below here can fail — reading the log, building the
        // index, loading the acks — and each of those left the store's own
        // allocations behind.
        errdefer {
            allocator.free(self.dir);
            self.clearIndex();
            self.doc_index.deinit(allocator);
            for (self.devices.items) |d| if (d.name.len > 0) allocator.free(d.name);
            self.devices.deinit(allocator);
            for (self.consumers.items) |c| allocator.free(c.name);
            self.consumers.deinit(allocator);
        }

        // Rebuild the clock and the device table from the log — the log is the
        // only thing that cannot be stale.
        for (self.log.entries.items) |e| {
            const o = self.log.opAt(e) catch continue;
            self.clock.last = self.clock.last.max(o.hlc);
            if (o.device.eql(self.meta.device) and o.dev_seq >= self.next_dev_seq) {
                self.next_dev_seq = o.dev_seq + 1;
            }
            const rec = try self.deviceSlot(o.device);
            rec.ops += 1;
        }
        try self.rebuildIndex();

        try self.loadDeviceAcks();
        try self.loadConsumers();
        return self;
    }

    pub fn close(self: *Store) void {
        if (self.log_live) self.log.close();
        self.clearIndex();
        self.doc_index.deinit(self.allocator);
        for (self.devices.items) |d| if (d.name.len > 0) self.allocator.free(d.name);
        self.devices.deinit(self.allocator);
        for (self.consumers.items) |c| self.allocator.free(c.name);
        self.consumers.deinit(self.allocator);
        self.allocator.free(self.meta.name);
        self.allocator.free(self.dir);
        if (self.lock) |f| f.close(self.io);
        self.* = undefined;
    }

    /// The index key. NUL-separated because NUL is the one byte the name
    /// grammar cannot contain, so no two different triples can spell the same
    /// key.
    fn docKey(a: std.mem.Allocator, partition: []const u8, collection: []const u8, doc: []const u8) ![]u8 {
        return std.fmt.allocPrint(a, "{s}\x00{s}\x00{s}", .{ partition, collection, doc });
    }

    /// A key that has NOT been joined, for looking one up without allocating.
    ///
    /// `indexOp` runs once per op at open, and it used to `allocPrint` a
    /// joined key EVERY time purely to ask whether the document was already
    /// known — then free it again on the hit. On a log with 500k ops over
    /// 5k documents that is 500k allocations of which 495k are immediately
    /// returned, and a profile of `Store.open` put 85% of the whole open in
    /// the allocator underneath this one function. The adapter below lets the
    /// hash map answer from the three slices it already has, so the only
    /// allocation left is the one that actually stores a NEW key.
    const DocTriple = struct {
        partition: []const u8,
        collection: []const u8,
        doc: []const u8,

        fn joinedLen(self: DocTriple) usize {
            return self.partition.len + 1 + self.collection.len + 1 + self.doc.len;
        }
    };

    /// Hashes a `DocTriple` to the SAME value `StringContext` gives the joined
    /// key, which is what makes it safe to mix adapted lookups with stored
    /// `[]u8` keys. `std.hash_map.hashString` is `Wyhash.hash(0, s)`, and
    /// streaming the pieces through `Wyhash.init(0)` is equal to hashing the
    /// concatenation — checked by the test "an adapted lookup finds a key the
    /// joined form stored", which is there precisely because getting this
    /// wrong would not crash: lookups would simply miss, and a document would
    /// silently come back empty.
    const DocTripleAdapter = struct {
        pub fn hash(_: @This(), k: DocTriple) u64 {
            var h = std.hash.Wyhash.init(0);
            h.update(k.partition);
            h.update("\x00");
            h.update(k.collection);
            h.update("\x00");
            h.update(k.doc);
            return h.final();
        }

        pub fn eql(_: @This(), k: DocTriple, stored: []const u8) bool {
            if (stored.len != k.joinedLen()) return false;
            var i: usize = 0;
            if (!std.mem.eql(u8, stored[i..][0..k.partition.len], k.partition)) return false;
            i += k.partition.len;
            if (stored[i] != 0) return false;
            i += 1;
            if (!std.mem.eql(u8, stored[i..][0..k.collection.len], k.collection)) return false;
            i += k.collection.len;
            if (stored[i] != 0) return false;
            i += 1;
            return std.mem.eql(u8, stored[i..], k.doc);
        }
    };

    fn clearIndex(self: *Store) void {
        var it = self.doc_index.iterator();
        while (it.next()) |e| {
            self.allocator.free(e.key_ptr.*);
            e.value_ptr.deinit(self.allocator);
        }
        self.doc_index.clearRetainingCapacity();
    }

    fn indexOp(self: *Store, entry_idx: u32, o: Op) !void {
        const triple: DocTriple = .{ .partition = o.partition, .collection = o.collection, .doc = o.doc };
        const got = try self.doc_index.getOrPutAdapted(self.allocator, triple, DocTripleAdapter{});
        if (!got.found_existing) {
            // Only a genuinely new document costs an allocation. The map stores
            // the joined form, so the key must be materialised here — and if
            // that fails the slot has to come back out, or the map holds a key
            // pointing at `o`'s borrowed slices, which the log buffer may move.
            const key = docKey(self.allocator, o.partition, o.collection, o.doc) catch |e| {
                self.doc_index.removeByPtr(got.key_ptr);
                return e;
            };
            got.key_ptr.* = key;
            got.value_ptr.* = .empty;
        }
        try got.value_ptr.append(self.allocator, entry_idx);
    }

    /// Rebuild from the log. Called at open and after a compaction, which
    /// rewrites every entry and so invalidates every index into it.
    fn rebuildIndex(self: *Store) !void {
        self.clearIndex();
        for (self.log.entries.items, 0..) |e, i| {
            const o = self.log.opAt(e) catch continue;
            try self.indexOp(@intCast(i), o);
        }
    }

    fn ensureIndex(self: *Store) void {
        if (!self.index_dirty) return;
        self.rebuildIndex() catch return;
        self.index_dirty = false;
    }

    /// The ops of one document, newest-last in log order.
    fn docOps(
        self: *const Store,
        arena: std.mem.Allocator,
        partition: []const u8,
        collection: []const u8,
        doc: []const u8,
    ) ![]Op {
        const list = self.doc_index.getAdapted(
            DocTriple{ .partition = partition, .collection = collection, .doc = doc },
            DocTripleAdapter{},
        ) orelse return &[_]Op{};
        var out = try arena.alloc(Op, list.items.len);
        var n: usize = 0;
        for (list.items) |idx| {
            if (idx >= self.log.entries.items.len) continue;
            const o = self.log.opAt(self.log.entries.items[idx]) catch continue;
            out[n] = try o.dupe(arena);
            n += 1;
        }
        return out[0..n];
    }

    fn deviceSlot(self: *Store, id: DeviceId) !*DeviceRecord {
        for (self.devices.items) |*d| if (d.id.eql(id)) return d;
        try self.devices.append(self.allocator, .{ .id = id });
        return &self.devices.items[self.devices.items.len - 1];
    }

    pub fn deviceRecord(self: *const Store, id: DeviceId) ?DeviceRecord {
        for (self.devices.items) |d| if (d.id.eql(id)) return d;
        return null;
    }

    /// Adopt another replica's realm id, rewriting realm.json.
    ///
    /// This is what makes a freshly created directory a REPLICA of an existing
    /// realm rather than a new one: `hkm sync clone` creates a realm, asks the
    /// server which realm it serves, and adopts that id. Refused once there are
    /// ops in the log, because the id is what stops two unrelated data sets
    /// from being merged into one history — and that merge cannot be undone.
    pub fn adoptRealm(self: *Store, realm_id: u64) !void {
        if (self.log.count() != 0) return error.RealmHasHistory;
        self.meta.realm_id = realm_id;
        const json = try renderMeta(self.allocator, self.meta);
        defer self.allocator.free(json);
        try self.writeFileAtomic(realm_file, json);
    }

    // ── writing ──────────────────────────────────────────────────────────

    /// Write locally: stamp with this replica's device id, its next dev_seq and
    /// a fresh HLC tick, then append.
    pub fn write(
        self: *Store,
        kind: op_mod.Kind,
        partition: []const u8,
        collection: []const u8,
        doc: []const u8,
        path: []const u8,
        value: Value,
        wall_ms: u64,
    ) WriteError!u64 {
        const o: Op = .{
            .device = self.meta.device,
            .dev_seq = self.next_dev_seq,
            .hlc = self.clock.tick(wall_ms),
            .kind = kind,
            .partition = partition,
            .collection = collection,
            .doc = doc,
            .path = path,
            .value = value,
        };
        // validate() runs inside append, BEFORE the clock tick is spent on a
        // record that will not exist — but the tick has already happened, so a
        // rejected write costs one counter value. That is deliberate: an HLC
        // that goes backwards to reclaim a tick is not an HLC.
        const r = try self.log.append(o);
        if (r.appended) {
            self.next_dev_seq += 1;
            const rec = try self.deviceSlot(self.meta.device);
            rec.ops += 1;
            try self.indexOp(@intCast(self.log.entries.items.len - 1), o);
            self.change_generation +%= 1;
        }
        return r.seq;
    }

    /// Apply ops that came from another replica.
    ///
    /// Every op is validated and clock-observed individually, and a rejection
    /// does NOT abort the batch: one device with a broken clock or a bad name
    /// must not be able to block everyone else's writes. The outcome reports
    /// the counts, and the first reason, so the sender learns what happened.
    pub fn applyRemote(self: *Store, ops: []const Op, wall_ms: u64) ApplyOutcome {
        var out: ApplyOutcome = .{};

        // ONE fsync FOR THE BATCH, not one per op.
        //
        // `Log.append` fsyncs under `.always`, so a 500-op push was paying 500
        // fsyncs — milliseconds each — plus one more at the end. The crash
        // semantics are identical either way: an interrupted batch leaves a
        // prefix of complete records and a torn tail, which is precisely what
        // recovery at open already handles. What changes is that a push of a
        // full batch is now bounded by one disk flush instead of five hundred.
        const saved_sync = self.log.options.sync;
        self.log.options.sync = .never;
        defer self.log.options.sync = saved_sync;

        for (ops, 0..) |incoming, idx| {
            var o = incoming;
            // The local sequence is ours to assign, never the sender's.
            o.seq = 0;

            o.validate() catch |e| {
                out.note(e, idx);
                continue;
            };
            _ = self.clock.observe(o.hlc, wall_ms) catch |e| {
                out.note(e, idx);
                continue;
            };

            const r = self.log.append(o) catch |e| {
                out.note(e, idx);
                continue;
            };
            if (r.appended) {
                out.accepted += 1;
                self.indexOp(@intCast(self.log.entries.items.len - 1), o) catch {
                    self.index_dirty = true;
                };
                const rec = self.deviceSlot(o.device) catch continue;
                rec.ops += 1;
                rec.last_seen_ms = wall_ms;
            } else {
                out.duplicates += 1;
            }
        }
        if (out.accepted > 0) {
            self.change_generation +%= 1;
            if (saved_sync == .always) self.log.file.sync(self.io) catch {};
        }
        out.cursor = self.log.lastSeq();
        return out;
    }

    // ── reading ──────────────────────────────────────────────────────────

    pub fn changesSince(
        self: *const Store,
        arena: std.mem.Allocator,
        since: u64,
        limit: usize,
        filter: log_mod.Filter,
    ) ![]Op {
        return self.log.collectSince(arena, since, limit, filter);
    }

    /// Materialise one document, or null when it does not exist.
    pub fn document(
        self: *Store,
        arena: std.mem.Allocator,
        partition: []const u8,
        collection: []const u8,
        doc: []const u8,
    ) !?crdt.DocState {
        self.ensureIndex();
        const ops = try self.docOps(arena, partition, collection, doc);
        if (ops.len == 0) return null;
        var state = try crdt.fold(arena, arena, ops, partition, collection, doc);
        if (!state.exists()) return null;
        return state;
    }

    pub fn documentJson(
        self: *Store,
        arena: std.mem.Allocator,
        partition: []const u8,
        collection: []const u8,
        doc: []const u8,
    ) !?[]const u8 {
        var state = (try self.document(arena, partition, collection, doc)) orelse return null;
        var out: std.ArrayList(u8) = .empty;
        try crdt.renderJson(arena, &state, &out);
        return try out.toOwnedSlice(arena);
    }

    /// Split an index key back into its three parts.
    fn splitKey(key: []const u8) struct { partition: []const u8, collection: []const u8, doc: []const u8 } {
        var it = std.mem.splitScalar(u8, key, 0);
        const partition = it.next() orelse "";
        const collection = it.next() orelse "";
        const doc = it.next() orelse "";
        return .{ .partition = partition, .collection = collection, .doc = doc };
    }

    /// Document ids present in one partition's collection, in byte order.
    /// Deleted documents are left out; their ops are still in the log.
    pub fn documentIds(
        self: *Store,
        arena: std.mem.Allocator,
        partition: []const u8,
        collection: []const u8,
    ) ![][]const u8 {
        self.ensureIndex();
        var out: std.ArrayList([]const u8) = .empty;
        var it = self.doc_index.iterator();
        while (it.next()) |entry| {
            const parts = splitKey(entry.key_ptr.*);
            if (!std.mem.eql(u8, parts.partition, partition)) continue;
            if (!std.mem.eql(u8, parts.collection, collection)) continue;

            // One scratch arena per document, so listing a collection costs
            // the largest document rather than the sum of all of them.
            var scratch = std.heap.ArenaAllocator.init(self.allocator);
            defer scratch.deinit();
            const sa = scratch.allocator();
            const ops = try self.docOps(sa, partition, collection, parts.doc);
            var state = try crdt.fold(sa, sa, ops, partition, collection, parts.doc);
            if (state.exists()) try out.append(arena, try arena.dupe(u8, parts.doc));
        }
        std.mem.sort([]const u8, out.items, {}, lessThanString);
        return out.toOwnedSlice(arena);
    }

    /// Collection names in one partition.
    pub fn collections(self: *Store, arena: std.mem.Allocator, partition: []const u8) ![][]const u8 {
        self.ensureIndex();
        var seen: std.StringArrayHashMapUnmanaged(void) = .empty;
        var it = self.doc_index.iterator();
        while (it.next()) |entry| {
            const parts = splitKey(entry.key_ptr.*);
            if (!std.mem.eql(u8, parts.partition, partition)) continue;
            if (seen.contains(parts.collection)) continue;
            try seen.put(arena, try arena.dupe(u8, parts.collection), {});
        }
        const out = try arena.dupe([]const u8, seen.keys());
        std.mem.sort([]const u8, out, {}, lessThanString);
        return out;
    }

    /// Every partition that has ops, in byte order. `hkm sync ls` needs it to
    /// show an operator what scopes exist before they pick one.
    pub fn partitions(self: *Store, arena: std.mem.Allocator) ![][]const u8 {
        self.ensureIndex();
        var seen: std.StringArrayHashMapUnmanaged(void) = .empty;
        var it = self.doc_index.iterator();
        while (it.next()) |entry| {
            const parts = splitKey(entry.key_ptr.*);
            if (seen.contains(parts.partition)) continue;
            try seen.put(arena, try arena.dupe(u8, parts.partition), {});
        }
        const out = try arena.dupe([]const u8, seen.keys());
        std.mem.sort([]const u8, out, {}, lessThanString);
        return out;
    }

    /// Every scope under `prefix` that holds at least one op, in byte order.
    ///
    /// This is how a room list is answered without a scan of the log: the
    /// document index is already keyed by scope, so the rooms of a project are
    /// a walk of its keys. `prefix` empty is the whole realm; `min_depth`
    /// filters to one level of the hierarchy — 3 for rooms, 2 for projects.
    pub fn scopesUnder(
        self: *Store,
        arena: std.mem.Allocator,
        prefix: []const u8,
        min_depth: usize,
    ) ![][]const u8 {
        self.ensureIndex();
        var seen: std.StringArrayHashMapUnmanaged(void) = .empty;
        var it = self.doc_index.iterator();
        while (it.next()) |entry| {
            const parts = splitKey(entry.key_ptr.*);
            if (!scope_mod.covers(prefix, parts.partition)) continue;
            if (scope_mod.depth(parts.partition) < min_depth) continue;
            const cut = if (min_depth == 0) parts.partition else scope_mod.ancestor(parts.partition, min_depth);
            if (seen.contains(cut)) continue;
            try seen.put(arena, try arena.dupe(u8, cut), {});
        }
        const out = try arena.dupe([]const u8, seen.keys());
        std.mem.sort([]const u8, out, {}, lessThanString);
        return out;
    }

    // ── device cursors ───────────────────────────────────────────────────

    /// Record how far a device has acknowledged. Persisted, because the prune
    /// horizon depends on it and a forgotten ack would let compaction drop ops
    /// a device had never received.
    /// How stale a persisted `last_seen_ms` may get before it is worth an
    /// fsync of its own. Every `hello` and every `ack` used to rewrite and
    /// flush the whole device table, so a fleet reconnecting after an outage
    /// meant one synchronous disk write per device per reconnect, all of them
    /// behind the realm's single lock.
    pub const last_seen_flush_ms: u64 = 60 * 1000;

    pub fn ack(self: *Store, device: DeviceId, cursor: u64, name: []const u8, wall_ms: u64) !void {
        const known = self.deviceRecord(device) != null;
        if (!known and self.devices.items.len >= max_devices) return error.TooManyDevices;

        const rec = try self.deviceSlot(device);
        var changed = !known;
        // A device that says hello again is back in the fold: it will hold
        // compaction to its own cursor from here on.
        if (rec.forgotten) {
            rec.forgotten = false;
            changed = true;
        }
        // Monotonic: a device reporting a LOWER cursor (a restore from backup,
        // a reinstall) must not raise the horizon back up, but it must also not
        // lower a horizon other devices already relied on — the cursor only
        // ever goes forward, and a device that lost data re-pulls from its own
        // real position instead.
        if (cursor > rec.acked) {
            rec.acked = cursor;
            changed = true;
        }
        if (name.len > 0 and rec.name.len == 0) {
            rec.name = try self.allocator.dupe(u8, name);
            changed = true;
        }
        if (wall_ms -| rec.last_seen_ms >= last_seen_flush_ms) changed = true;
        rec.last_seen_ms = wall_ms;

        if (changed) try self.saveDevices();
    }

    /// Drop a device's record. Returns false if it was not known.
    ///
    /// Its OPS stay — they are history, and history is not what is being
    /// forgotten here. What goes is the acknowledgement cursor, and with it
    /// the device's veto over compaction: a phone that was wiped, a laptop
    /// that was replaced, a short-lived import job. Until it is forgotten its
    /// cursor pins the prune horizon at wherever it stopped, which on a busy
    /// realm means a log that can never be reclaimed because of a device that
    /// no longer exists.
    ///
    /// If that device DOES come back, it re-registers on its next hello and
    /// pulls from its own stored cursor — so forgetting one that is merely
    /// asleep costs it a full re-sync, not its data.
    pub fn forgetDevice(self: *Store, id: DeviceId) !bool {
        for (self.devices.items) |*d| {
            if (!d.id.eql(id)) continue;
            if (d.forgotten) return false;
            d.forgotten = true;
            try self.saveDevices();
            return true;
        }
        return false;
    }

    // ── consumer groups (the durable readers) ────────────────────────────

    /// Raised when the group ceiling is reached. Named here because a caller
    /// reports it to an operator; the rest of the set is whatever writing a
    /// small file can fail with.
    pub const TooManyConsumerGroupsError = error{TooManyConsumerGroups};

    fn consumerSlot(self: *Store, name: []const u8) !*ConsumerGroup {
        for (self.consumers.items) |*c| if (std.mem.eql(u8, c.name, name)) return c;
        if (self.consumers.items.len >= max_consumer_groups) return error.TooManyConsumerGroups;
        const owned = try self.allocator.dupe(u8, name);
        errdefer self.allocator.free(owned);
        try self.consumers.append(self.allocator, .{ .name = owned });
        return &self.consumers.items[self.consumers.items.len - 1];
    }

    pub fn consumerGroup(self: *const Store, name: []const u8) ?ConsumerGroup {
        for (self.consumers.items) |c| if (std.mem.eql(u8, c.name, name)) return c;
        return null;
    }

    /// Where a group should read from next: one past its committed offset.
    pub fn consumerOffset(self: *const Store, name: []const u8) u64 {
        const g = self.consumerGroup(name) orelse return 0;
        return g.offset;
    }

    /// Register a group without moving it. Called on first `consume`, so that
    /// a reader which has connected but not yet committed anything already
    /// pins the horizon at zero — the window where a brand-new pipeline could
    /// have its backlog compacted away before it read it.
    pub fn joinConsumer(self: *Store, name: []const u8, wall_ms: u64) !u64 {
        try ids.validateName(name);
        const existing = self.consumerGroup(name) != null;
        const g = try self.consumerSlot(name);
        if (!existing) {
            g.created_ms = wall_ms;
            g.offset = 0;
        }
        g.retired = false;
        g.last_ms = wall_ms;
        if (!existing) try self.saveConsumers();
        return g.offset;
    }

    /// Commit a group's progress.
    ///
    /// MONOTONIC and CLAMPED, for the same reasons a device ack is: a replayed
    /// commit from a restarted worker must not drag the offset backwards and
    /// let a later compaction think the records in between were delivered, and
    /// an offset beyond our own log would hold nothing at all while looking
    /// like it held everything.
    pub fn commitConsumer(self: *Store, name: []const u8, offset: u64, wall_ms: u64) !u64 {
        try ids.validateName(name);
        const g = try self.consumerSlot(name);
        if (g.created_ms == 0) g.created_ms = wall_ms;
        const want = @min(offset, self.log.lastSeq());
        var changed = g.retired;
        g.retired = false;
        if (want > g.offset) {
            g.offset = want;
            changed = true;
        }
        g.last_ms = wall_ms;
        if (changed) try self.saveConsumers();
        return g.offset;
    }

    /// Release a group's hold on compaction.
    ///
    /// The record stays, retired, so `hkm sync consumers` still shows that the
    /// pipeline existed and where it stopped — which is the first thing anyone
    /// asks after a backlog was reclaimed. Returns false if the name was not
    /// known.
    pub fn retireConsumer(self: *Store, name: []const u8) !bool {
        for (self.consumers.items) |*c| {
            if (!std.mem.eql(u8, c.name, name)) continue;
            if (c.retired) return false;
            c.retired = true;
            try self.saveConsumers();
            return true;
        }
        return false;
    }

    /// How far behind the end of the log a group is.
    pub fn consumerLag(self: *const Store, name: []const u8) u64 {
        const g = self.consumerGroup(name) orelse return self.log.lastSeq();
        return self.log.lastSeq() -| g.offset;
    }

    /// The lowest committed offset across every live consumer group, or null
    /// when there are none. This is the Kafka-shaped half of the prune floor.
    pub fn consumerHorizon(self: *const Store) ?u64 {
        var min: ?u64 = null;
        for (self.consumers.items) |c| {
            if (c.retired) continue;
            min = if (min) |m| @min(m, c.offset) else c.offset;
        }
        return min;
    }

    fn loadConsumers(self: *Store) !void {
        const path = try std.fs.path.join(self.allocator, &.{ self.dir, consumers_file });
        defer self.allocator.free(path);
        const raw = Dir.cwd().readFileAlloc(self.io, path, self.allocator, .limited(8 << 20)) catch return;
        defer self.allocator.free(raw);

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), raw, .{}) catch return;
        const obj = switch (parsed) {
            .object => |o| o,
            else => return,
        };
        var it = obj.iterator();
        while (it.next()) |entry| {
            ids.validateName(entry.key_ptr.*) catch continue;
            const fields = switch (entry.value_ptr.*) {
                .object => |o| o,
                else => continue,
            };
            const g = self.consumerSlot(entry.key_ptr.*) catch continue;
            if (fields.get("offset")) |v| switch (v) {
                .integer => |i| g.offset = @intCast(@max(i, 0)),
                else => {},
            };
            if (fields.get("created_ms")) |v| switch (v) {
                .integer => |i| g.created_ms = @intCast(@max(i, 0)),
                else => {},
            };
            if (fields.get("last_ms")) |v| switch (v) {
                .integer => |i| g.last_ms = @intCast(@max(i, 0)),
                else => {},
            };
            if (fields.get("retired")) |v| switch (v) {
                .bool => |b| g.retired = b,
                else => {},
            };
        }
    }

    fn saveConsumers(self: *Store) !void {
        if (self.log.options.read_only) return;
        const a = self.allocator;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(a);

        try out.appendSlice(a, "{\n");
        for (self.consumers.items, 0..) |c, i| {
            try out.appendSlice(a, "  ");
            try value_mod.appendJsonString(a, &out, c.name);
            try out.print(a, ": {{\"offset\": {d}, \"created_ms\": {d}, \"last_ms\": {d}, \"retired\": {s}}}", .{
                c.offset, c.created_ms, c.last_ms, if (c.retired) "true" else "false",
            });
            if (i + 1 < self.consumers.items.len) try out.appendSlice(a, ",");
            try out.appendSlice(a, "\n");
        }
        try out.appendSlice(a, "}\n");
        try self.writeFileAtomic(consumers_file, out.items);
    }

    /// The highest sequence every known device has acknowledged — how far
    /// compaction could prune without any device missing a change.
    ///
    /// Zero when a known device has acknowledged nothing: a device that has
    /// never synced still needs the whole history. This replica's OWN entry
    /// counts as fully acknowledged, so a realm with no other devices has a
    /// horizon at the end of its log — delivery-wise there is nobody to break.
    /// That is why delivery safety is not the only guard on pruning; see
    /// `CompactOptions.keep_ms`.
    pub fn pruneHorizon(self: *const Store) u64 {
        var min: u64 = std.math.maxInt(u64);
        if (self.devices.items.len == 0) {
            min = 0;
        } else for (self.devices.items) |d| {
            if (d.forgotten) continue;
            // This replica authored its own ops, so it has them all by
            // definition; an unsynced self-ack must not pin the horizon at 0.
            const acked = if (d.id.eql(self.meta.device)) self.log.lastSeq() else d.acked;
            min = @min(min, acked);
        }
        // A consumer group that has not processed a record vetoes its removal
        // exactly as a device that has not received it does. Without this, a
        // realm whose devices are all up to date would prune a backlog an
        // analytics loader had never read, and nothing in the system would
        // ever report that it had happened.
        if (self.consumerHorizon()) |c| min = @min(min, c);
        return if (min == std.math.maxInt(u64)) 0 else min;
    }

    fn loadDeviceAcks(self: *Store) !void {
        const path = try std.fs.path.join(self.allocator, &.{ self.dir, devices_file });
        defer self.allocator.free(path);
        const raw = Dir.cwd().readFileAlloc(self.io, path, self.allocator, .limited(8 << 20)) catch return;
        defer self.allocator.free(raw);

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), raw, .{}) catch return;
        const obj = switch (parsed) {
            .object => |o| o,
            else => return,
        };
        var it = obj.iterator();
        while (it.next()) |entry| {
            const id = DeviceId.parse(entry.key_ptr.*) catch continue;
            const fields = switch (entry.value_ptr.*) {
                .object => |o| o,
                else => continue,
            };
            const rec = try self.deviceSlot(id);
            if (fields.get("acked")) |v| switch (v) {
                .integer => |i| rec.acked = @intCast(@max(i, 0)),
                else => {},
            };
            if (fields.get("last_seen_ms")) |v| switch (v) {
                .integer => |i| rec.last_seen_ms = @intCast(@max(i, 0)),
                else => {},
            };
            if (fields.get("forgotten")) |v| switch (v) {
                .bool => |b| rec.forgotten = b,
                else => {},
            };
            if (fields.get("name")) |v| switch (v) {
                .string => |s| if (rec.name.len == 0 and s.len > 0) {
                    rec.name = try self.allocator.dupe(u8, s);
                },
                else => {},
            };
        }
    }

    fn saveDevices(self: *Store) !void {
        if (self.log.options.read_only) return;

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.allocator);
        const a = self.allocator;

        try out.appendSlice(a, "{\n");
        for (self.devices.items, 0..) |d, i| {
            var hex: [16]u8 = undefined;
            try out.appendSlice(a, "  \"");
            try out.appendSlice(a, d.id.text(&hex));
            try out.appendSlice(a, "\": {");
            try out.print(a, "\"acked\": {d}, \"ops\": {d}, \"last_seen_ms\": {d}, \"forgotten\": {s}, \"name\": ", .{
                d.acked, d.ops, d.last_seen_ms, if (d.forgotten) "true" else "false",
            });
            try value_mod.appendJsonString(a, &out, d.name);
            try out.appendSlice(a, "}");
            if (i + 1 < self.devices.items.len) try out.appendSlice(a, ",");
            try out.appendSlice(a, "\n");
        }
        try out.appendSlice(a, "}\n");

        try self.writeFileAtomic(devices_file, out.items);
    }

    /// Write via a temp file and a rename.
    ///
    /// A half-written devices.json is a lost set of cursors, and a lost cursor
    /// makes compaction prune ops a device still needed — silent data loss, a
    /// week later, on one phone. Rename is atomic on every platform this runs
    /// on, so a reader sees the old file or the new one.
    fn writeFileAtomic(self: *Store, name: []const u8, data: []const u8) !void {
        return writeFileAtomicIn(self.allocator, self.io, self.dir, name, data);
    }

    // ── peer cursors ─────────────────────────────────────────────────────
    //
    // What this replica has already exchanged with each peer it syncs to, so a
    // repeat sync sends the new ops rather than the whole log. Purely an
    // optimisation: the server deduplicates by op id, so a lost or stale
    // peers.json costs bandwidth and never correctness. That is why it is a
    // separate file from devices.json, whose cursors compaction depends on.

    pub const PeerCursor = struct {
        /// Our own log position at the last successful push to this peer.
        pushed: u64 = 0,
        /// The peer's log position at our last successful pull from it.
        pulled: u64 = 0,
    };

    pub fn peerCursor(self: *const Store, peer: []const u8) PeerCursor {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const path = std.fs.path.join(a, &.{ self.dir, peers_file }) catch return .{};
        const raw = Dir.cwd().readFileAlloc(self.io, path, a, .limited(4 << 20)) catch return .{};
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{}) catch return .{};
        const obj = switch (parsed) {
            .object => |o| o,
            else => return .{},
        };
        const entry = switch (obj.get(peer) orelse return .{}) {
            .object => |o| o,
            else => return .{},
        };
        var out: PeerCursor = .{};
        if (entry.get("pushed")) |v| switch (v) {
            .integer => |i| out.pushed = @intCast(@max(i, 0)),
            else => {},
        };
        if (entry.get("pulled")) |v| switch (v) {
            .integer => |i| out.pulled = @intCast(@max(i, 0)),
            else => {},
        };
        return out;
    }

    pub fn setPeerCursor(self: *Store, peer: []const u8, cursor: PeerCursor) !void {
        if (self.log.options.read_only) return;

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        // Read, merge, write: a device syncs with more than one peer, and
        // rewriting the file from one peer's view would forget the others.
        var map: std.StringArrayHashMapUnmanaged(PeerCursor) = .empty;
        if (std.fs.path.join(a, &.{ self.dir, peers_file })) |path| {
            if (Dir.cwd().readFileAlloc(self.io, path, a, .limited(4 << 20))) |raw| {
                if (std.json.parseFromSliceLeaky(std.json.Value, a, raw, .{})) |parsed| {
                    switch (parsed) {
                        .object => |obj| {
                            var it = obj.iterator();
                            while (it.next()) |e| {
                                const fields = switch (e.value_ptr.*) {
                                    .object => |o| o,
                                    else => continue,
                                };
                                var c: PeerCursor = .{};
                                if (fields.get("pushed")) |v| switch (v) {
                                    .integer => |i| c.pushed = @intCast(@max(i, 0)),
                                    else => {},
                                };
                                if (fields.get("pulled")) |v| switch (v) {
                                    .integer => |i| c.pulled = @intCast(@max(i, 0)),
                                    else => {},
                                };
                                try map.put(a, e.key_ptr.*, c);
                            }
                        },
                        else => {},
                    }
                } else |_| {}
            } else |_| {}
        } else |_| {}

        try map.put(a, peer, cursor);

        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(a, "{\n");
        for (map.keys(), 0..) |k, i| {
            const c = map.get(k).?;
            try out.appendSlice(a, "  ");
            try value_mod.appendJsonString(a, &out, k);
            try out.print(a, ": {{\"pushed\": {d}, \"pulled\": {d}}}", .{ c.pushed, c.pulled });
            if (i + 1 < map.count()) try out.appendSlice(a, ",");
            try out.appendSlice(a, "\n");
        }
        try out.appendSlice(a, "}\n");

        try self.writeFileAtomic(peers_file, out.items);
    }

    // ── compaction ───────────────────────────────────────────────────────

    /// How much history pruning leaves alone regardless of acknowledgements.
    ///
    /// Delivery safety and retention are different questions. The horizon
    /// answers "can every device still catch up"; on a realm with one replica
    /// that is the end of the log, and pruning to it would throw away the
    /// entire history of a store whose selling point is that it keeps one. A
    /// week is the default floor, and `hkm sync compact --prune --keep 0`
    /// is how an operator says they meant it.
    pub const default_retention_ms: u64 = 7 * 24 * 60 * 60 * 1000;

    pub const CompactOptions = struct {
        /// Drop ops that no longer affect the state. Off by default.
        prune: bool = false,
        /// Never prune an op stamped within this many milliseconds of `now_ms`.
        keep_ms: u64 = default_retention_ms,
        now_ms: u64,
    };

    pub const CompactReport = struct {
        before_ops: usize = 0,
        after_ops: usize = 0,
        before_bytes: usize = 0,
        after_bytes: usize = 0,
        horizon: u64 = 0,
        pruned: bool = false,
    };

    pub const CompactError = error{
        /// Compaction verified its own output and the materialised state did
        /// not match. Nothing was swapped in.
        CompactionWouldChangeState,
        ReadOnlyLog,
        /// A value could not be rendered into its formatting buffer. Compaction
        /// materialises the state to check its own output, so a value that
        /// cannot be rendered stops the compaction rather than letting it swap
        /// in a log it could not verify. See `value.appendJson`.
        ValueTooLongToRender,
    } || std.mem.Allocator.Error || log_mod.OpenError || log_mod.AppendError ||
        Dir.RenameError || Dir.DeleteFileError || op_mod.DecodeError;

    pub const RekeyError = error{
        ReadOnlyRealm,
        /// The rewrite did not reproduce the history it was handed. Nothing
        /// was swapped in. See the note in `rekey` about why this is checked.
        RekeyWouldChangeHistory,
    } || std.mem.Allocator.Error || log_mod.OpenError || log_mod.AppendError ||
        Dir.RenameError || Dir.DeleteFileError || op_mod.DecodeError;

    pub const RekeyReport = struct {
        ops: usize = 0,
        was_encrypted: bool = false,
        now_encrypted: bool = false,
        before_bytes: u64 = 0,
        after_bytes: u64 = 0,
    };

    /// Change what the oplog is encrypted with — or whether it is encrypted
    /// at all.
    ///
    /// Three operations, one implementation: encrypt a cleartext realm, move
    /// an encrypted one onto a new key, and decrypt one back. Opening a realm
    /// never does any of these as a side effect, which is the whole reason
    /// this function exists: a mismatch between the key you supplied and the
    /// file you opened is an error, so the only way the format changes is
    /// because somebody asked for it here.
    ///
    /// SEQUENCE NUMBERS ARE PRESERVED, unlike compaction, which renumbers and
    /// re-bases every device's cursor afterwards. A rekey is not a change to
    /// the history, so every stored cursor — in `devices.json`, in
    /// `consumers.json`, in `peers.json`, and on every device that has ever
    /// synced with this replica — must keep meaning what it meant. The log
    /// re-stamps on append and a log's sequence numbers are dense and ordered,
    /// so replaying in order reproduces them; that is checked rather than
    /// assumed, and a mismatch aborts with the original file untouched. The
    /// alternative, discovering afterwards that every cursor is off by some
    /// amount, is a silent re-send of the whole history at best.
    ///
    /// COST: both logs are resident at once, so this wants roughly twice the
    /// log's size in memory, and it rewrites the whole file. It is an
    /// operator-initiated maintenance action, not something on a request path.
    pub fn rekey(self: *Store, to: vault.Secret) RekeyError!RekeyReport {
        if (self.log.options.read_only) return error.ReadOnlyRealm;

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var report: RekeyReport = .{
            .was_encrypted = self.log.encrypted(),
            .now_encrypted = to.given(),
            .before_bytes = self.log.diskBytes(),
            .ops = self.log.count(),
        };

        const all = try self.log.collectSince(a, 0, std.math.maxInt(usize), .{});
        const want_last = self.log.lastSeq();
        const log_opts = self.log.options;

        const tmp_name = try std.fmt.allocPrint(a, "{s}.rekey", .{oplog_file});
        const tmp_path = try std.fs.path.join(a, &.{ self.dir, tmp_name });
        const live_path = try std.fs.path.join(a, &.{ self.dir, oplog_file });
        // A leftover from an interrupted attempt is not a usable log: it is a
        // prefix of one. Always start from nothing.
        Dir.cwd().deleteFile(self.io, tmp_path) catch {};
        errdefer Dir.cwd().deleteFile(self.io, tmp_path) catch {};

        {
            var fresh = try log_mod.Log.open(self.allocator, self.io, tmp_path, .{
                // One fsync at the end. Until the rename lands, the live log
                // is still the original and this file is disposable.
                .sync = .never,
                // The ceiling is the same, and an ENCRYPTED rewrite is larger
                // than the cleartext it came from. A realm close enough to its
                // ceiling that the sealing overhead will not fit is refused
                // here, with the original intact, rather than part way
                // through.
                .max_bytes = log_opts.max_bytes,
                .secret = to,
            });
            defer fresh.close();

            for (all) |op_in| {
                var replayed = op_in;
                replayed.seq = 0;
                _ = try fresh.append(replayed);
            }

            // The guard described above. Checked while both files exist and
            // before anything is renamed.
            if (fresh.count() != report.ops or fresh.lastSeq() != want_last) {
                return error.RekeyWouldChangeHistory;
            }
            report.after_bytes = fresh.diskBytes();
            // Durable BEFORE the rename, or the new name can point at bytes
            // that never reached the disk.
            try fresh.file.sync(self.io);
        }

        self.log.close();
        self.log_live = false;
        try Dir.cwd().rename(tmp_path, Dir.cwd(), live_path, self.io);
        try syncDir(self.io, self.dir);
        self.log = try log_mod.Log.open(self.allocator, self.io, live_path, .{
            .sync = log_opts.sync,
            .max_bytes = log_opts.max_bytes,
            .secret = to,
        });
        self.log_live = true;
        // Entry offsets all moved, even though the sequence numbers did not.
        try self.rebuildIndex();
        self.index_dirty = false;
        self.change_generation +%= 1;
        return report;
    }

    /// Rewrite the log, optionally dropping ops that no longer affect the
    /// state.
    ///
    /// WITHOUT `prune` this is a defragment: every op is kept and the chain is
    /// rebuilt. It is what to run after a torn tail was repaired.
    ///
    /// WITH `prune` it drops superseded ops — overwritten register values,
    /// members that were added and removed, fields that were deleted — but
    /// ONLY below the horizon, the point every known device has acknowledged.
    /// Above it, nothing is touched: a device that has not synced since
    /// Tuesday must still receive what happened on Wednesday, including the
    /// writes that have since been overwritten, or its own merge would reach a
    /// different answer than the server's.
    ///
    /// The result is CHECKED before it is adopted: every document is
    /// materialised from the old log and from the new one and the renderings
    /// compared. A mismatch aborts and leaves the original log in place. A
    /// compaction that quietly changes an answer is indistinguishable from
    /// corruption, so it is not allowed to be quiet.
    pub fn compact(self: *Store, opts: CompactOptions) CompactError!CompactReport {
        if (self.log.options.read_only) return error.ReadOnlyLog;

        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var report: CompactReport = .{
            .before_ops = self.log.count(),
            .before_bytes = self.log.diskBytes(),
            .horizon = self.pruneHorizon(),
            .pruned = opts.prune,
        };

        // 1. Every op, in log order, with the ones to keep marked.
        const all = try self.log.collectSince(a, 0, std.math.maxInt(usize), .{});
        const keep = try a.alloc(bool, all.len);
        @memset(keep, true);

        if (opts.prune) {
            // The cut-off below which an op is old enough to prune. Saturating
            // on purpose: with `now_ms` smaller than the window — a test clock,
            // a freshly imported log — the cut-off is zero and nothing is old
            // enough, which is the conservative end of the mistake.
            const retain_before = if (opts.now_ms > opts.keep_ms) opts.now_ms - opts.keep_ms else 0;
            try self.markPrunable(a, all, keep, report.horizon, retain_before);
        }

        // 2. The expected answers, from the log as it stands.
        var expected: std.ArrayList([]const u8) = .empty;
        var docs: std.ArrayList(DocRef) = .empty;
        try self.collectDocRefs(a, all, &docs);
        for (docs.items) |d| {
            var state = try crdt.fold(a, a, try refOps(a, all, d), d.partition, d.collection, d.doc);
            var buf: std.ArrayList(u8) = .empty;
            try crdt.renderJson(a, &state, &buf);
            try expected.append(a, try buf.toOwnedSlice(a));
        }

        // 3. The surviving ops, and the same answers computed from them.
        var kept: std.ArrayList(Op) = .empty;
        for (all, 0..) |o, i| if (keep[i]) try kept.append(a, o);

        for (docs.items, 0..) |d, i| {
            // Only this document's SURVIVING ops, not the whole kept array.
            var mine: std.ArrayList(Op) = .empty;
            for (d.ops) |idx| if (keep[idx]) try mine.append(a, all[idx]);
            var state = try crdt.fold(a, a, mine.items, d.partition, d.collection, d.doc);
            var buf: std.ArrayList(u8) = .empty;
            try crdt.renderJson(a, &state, &buf);
            if (!std.mem.eql(u8, expected.items[i], buf.items)) {
                return error.CompactionWouldChangeState;
            }
        }

        // 4. Build the replacement beside the original, then swap. The original
        //    is never modified in place, so an interrupted compaction loses
        //    nothing — the next open reads the untouched log and the temp file
        //    is overwritten on the next attempt.
        const tmp_name = try std.fmt.allocPrint(a, "{s}.compact", .{oplog_file});
        const tmp_path = try std.fs.path.join(a, &.{ self.dir, tmp_name });
        Dir.cwd().deleteFile(self.io, tmp_path) catch {};

        // The options are read AFTER `self.log.close()` below, and `close`
        // ends with `self.* = undefined` — which in a safe build is a real
        // 0xAA fill, so `max_bytes` came back as 12 exabytes and the log's
        // size ceiling silently stopped existing. Captured here, while the log
        // is still alive.
        const log_opts = self.log.options;
        // Captured here for the same reason as the options above, and with a
        // sharper consequence: dropping it would rewrite an ENCRYPTED realm
        // as cleartext. A compaction that silently removes the encryption is
        // not a failure anybody would see — the realm keeps working, keeps
        // answering, and is readable by whoever can read the directory.
        //
        // The derived key rather than `log_opts.secret`, so a passphrase is
        // stretched once per process and not once per file.
        const log_secret: vault.Secret = if (self.log.encryptionKey()) |k|
            .{ .key = k }
        else
            .none;

        {
            var fresh = try log_mod.Log.open(self.allocator, self.io, tmp_path, .{
                // The rewrite is fsynced ONCE, at the end. Per-op durability
                // buys nothing here: until the rename lands, the live log is
                // the original and the temp file is disposable.
                .sync = .never,
                .max_bytes = log_opts.max_bytes,
                .secret = log_secret,
            });
            defer fresh.close();
            for (kept.items) |o| {
                var renumbered = o;
                // Sequence numbers are re-issued densely. They are LOCAL
                // cursors, and every device's cursor is re-based below.
                renumbered.seq = 0;
                _ = try fresh.append(renumbered);
            }
            report.after_ops = fresh.count();
            // On disk, matching `stat`'s "log size" and the ceiling it is
            // measured against. Reporting the in-memory image here while
            // `stat` reported the file made the two disagree by the sealing
            // overhead on every encrypted realm.
            report.after_bytes = fresh.diskBytes();
            // Durable BEFORE the rename, or a crash can leave the new name
            // pointing at bytes that never reached the disk.
            if (log_opts.sync == .always) try fresh.file.sync(self.io);
        }

        // 5. Swap, reopen, and re-base the cursors.
        const live_path = try std.fs.path.join(a, &.{ self.dir, oplog_file });
        self.log.close();
        self.log_live = false;
        try Dir.cwd().rename(tmp_path, Dir.cwd(), live_path, self.io);
        try syncDir(self.io, self.dir);
        self.log = try log_mod.Log.open(self.allocator, self.io, live_path, .{
            .sync = log_opts.sync,
            .max_bytes = log_opts.max_bytes,
            .secret = log_secret,
        });
        self.log_live = true;
        // Every entry index the old index held is now meaningless.
        try self.rebuildIndex();
        self.index_dirty = false;

        // RE-BASE, DO NOT CLAMP.
        //
        // The old code clamped each cursor to the new end, reasoning that only
        // acknowledged ops were dropped so nothing between a device's cursor
        // and the end was unseen. That reasoning quietly assumed the SURVIVING
        // ops kept their numbers. They do not — `append` above re-issues them
        // densely from 1 — so after a prune a cursor value means something
        // different, and a clamp that changes nothing is the worst case rather
        // than the safe one.
        //
        // Ten ops, a phone acknowledging five, prune drops those five: the
        // survivors renumber 1..5, the phone's cursor stays 5, it asks for
        // `since > 5`, and it receives NOTHING. The five writes it had never
        // seen became permanently unreachable to it and its document stayed at
        // the old value for good. Measured exactly that way before this was
        // changed, and it is not a federation corner — a partially
        // acknowledged device is the normal state of a phone.
        //
        // The correct new cursor is how many SURVIVING ops the device had
        // already seen, which is the count of kept ops whose OLD sequence is
        // at or below its old cursor. `kept` is filtered out of `all` in log
        // order, so it ascends and the scan can stop early. That count is
        // exactly the device's position in the new numbering: the phone above
        // re-bases to 0 and receives all five survivors, which is what it was
        // missing.
        const end = self.log.lastSeq();
        for (self.devices.items) |*d| {
            var seen: u64 = 0;
            for (kept.items) |o| {
                if (o.seq > d.acked) break;
                seen += 1;
            }
            d.acked = @min(seen, end);
        }
        try self.saveDevices();
        self.change_generation +%= 1;
        return report;
    }

    const DocRef = struct {
        partition: []const u8,
        collection: []const u8,
        doc: []const u8,
        /// Indices into `all` of the ops belonging to this document.
        ///
        /// Carried on the ref so compaction stops re-scanning the whole op
        /// array once per document. With a document per op — the worst case
        /// and not a strange one for an import — the old shape was quadratic
        /// three times over: once to collect each document's ops and twice to
        /// fold them for the self-check.
        ops: []const usize,
    };

    /// Group every op by the document it belongs to, in ONE pass.
    fn collectDocRefs(self: *const Store, a: std.mem.Allocator, all: []const Op, out: *std.ArrayList(DocRef)) !void {
        _ = self;
        var groups: std.StringArrayHashMapUnmanaged(std.ArrayListUnmanaged(usize)) = .empty;
        for (all, 0..) |o, i| {
            const key = try docKey(a, o.partition, o.collection, o.doc);
            const got = try groups.getOrPut(a, key);
            if (!got.found_existing) got.value_ptr.* = .empty;
            try got.value_ptr.append(a, i);
        }
        var it = groups.iterator();
        while (it.next()) |e| {
            const parts = splitKey(e.key_ptr.*);
            try out.append(a, .{
                .partition = parts.partition,
                .collection = parts.collection,
                .doc = parts.doc,
                .ops = e.value_ptr.items,
            });
        }
    }

    /// The ops of one grouped document, in the order the fold wants them.
    fn refOps(a: std.mem.Allocator, all: []const Op, ref: DocRef) ![]Op {
        const out = try a.alloc(Op, ref.ops.len);
        for (ref.ops, 0..) |idx, i| out[i] = all[idx];
        return out;
    }

    /// Mark ops that can be dropped: acknowledged by every device, older than
    /// the retention window, and no longer part of any document's state.
    fn markPrunable(
        self: *const Store,
        a: std.mem.Allocator,
        all: []const Op,
        keep: []bool,
        horizon: u64,
        retain_before: u64,
    ) !void {
        if (horizon == 0 or retain_before == 0) return;

        var docs: std.ArrayList(DocRef) = .empty;
        try self.collectDocRefs(a, all, &docs);

        for (docs.items) |d| {
            // The ops of this document, in merge order — the same order the
            // fold uses, so "the last one to touch this field" means the same
            // thing here as it does there. Already grouped, so this is a copy
            // and a sort rather than a scan of every op in the realm.
            var mine: std.ArrayList(usize) = .empty;
            try mine.appendSlice(a, d.ops);
            std.mem.sort(usize, mine.items, all, struct {
                fn lt(ctx: []const Op, x: usize, y: usize) bool {
                    return ctx[x].mergeOrder(ctx[y]) == .lt;
                }
            }.lt);

            var state = try crdt.fold(a, a, try refOps(a, all, d), d.partition, d.collection, d.doc);

            // Which paths are sets that ended up EMPTY. Their history is kept
            // whole: reconstructing "this field is an empty set" from a pruned
            // log would need the add and the remove that cancelled, and
            // picking that pair correctly is fiddler's work for a rare case.
            var empty_sets: std.StringArrayHashMapUnmanaged(void) = .empty;
            for (state.fields.keys()) |p| {
                switch (state.fields.get(p).?) {
                    .members => |m| if (m.count() == 0) try empty_sets.put(a, p, {}),
                    else => {},
                }
            }

            // Walk newest → oldest and keep the ops that still matter.
            var seen_base: std.StringArrayHashMapUnmanaged(void) = .empty;
            var i = mine.items.len;
            var passed_docdel = false;
            while (i > 0) {
                i -= 1;
                const idx = mine.items[i];
                const o = all[idx];
                const prunable = o.seq <= horizon and o.hlc.wall < retain_before;

                if (empty_sets.contains(o.path)) continue; // keep

                switch (o.kind) {
                    .docdel => {
                        // The newest tombstone is the live one; older ones are
                        // superseded by it, and everything below it is gone
                        // from the state anyway.
                        if (passed_docdel and prunable) keep[idx] = false;
                        passed_docdel = true;
                    },
                    .set, .del => {
                        if (passed_docdel and prunable) {
                            keep[idx] = false;
                        } else if (seen_base.contains(o.path)) {
                            // A newer set/del already decides this field.
                            if (prunable) keep[idx] = false;
                        } else {
                            try seen_base.put(a, o.path, {});
                            // A `del` whose field is not in the state has
                            // nothing left to say: the field is simply absent,
                            // and an absent field needs no op to prove it.
                            if (o.kind == .del and state.fields.get(o.path) == null and prunable) {
                                keep[idx] = false;
                            }
                        }
                    },
                    .inc => {
                        // Deltas below the field's live base are already folded
                        // into nothing by the set above them.
                        if ((passed_docdel or seen_base.contains(o.path)) and prunable) {
                            keep[idx] = false;
                        }
                    },
                    .sadd, .srem => {
                        if (passed_docdel and prunable) {
                            keep[idx] = false;
                            continue;
                        }
                        const field = state.fields.get(o.path);
                        const still_a_set = field != null and field.? == .members;
                        if (!still_a_set) {
                            // A later `set` replaced the whole set.
                            if (prunable) keep[idx] = false;
                            continue;
                        }
                        const present = blk: {
                            const m = field.?.members;
                            var buf: std.ArrayList(u8) = .empty;
                            try buf.append(a, @intFromEnum(o.value.tag()));
                            try o.value.encodeInto(a, &buf);
                            break :blk m.contains(buf.items);
                        };
                        // A member that is present needs its add; one that is
                        // absent needs neither its add nor its remove.
                        if (o.kind == .sadd and !present and prunable) keep[idx] = false;
                        if (o.kind == .srem and !present and prunable) keep[idx] = false;
                    },
                }
            }
        }
    }

    pub const Stats = struct {
        ops: usize,
        bytes: usize,
        last_seq: u64,
        devices: usize,
        horizon: u64,
        dropped_bytes: u64,
        /// Where a complete record failed verification. Reported SEPARATELY
        /// from `dropped_bytes`, because `stat` used to describe corruption as
        /// "a torn tail — this replica died mid-append", which is the one
        /// reading that tells an operator not to worry.
        corrupt_at_offset: ?u64 = null,
        corrupt_tail_bytes: u64 = 0,
        /// False when the realm could not be locked because the filesystem
        /// does not support advisory locks.
        locked: bool = true,
        /// Live consumer groups, and the worst lag among them. A realm whose
        /// log refuses to shrink is almost always a reader that stopped
        /// committing, so the number that explains it belongs in `stat`.
        consumer_groups: usize = 0,
        worst_consumer_lag: u64 = 0,
        /// Distinct scopes with at least one op — groups, projects and rooms
        /// together.
        scopes: usize = 0,
    };

    /// How full the log is, as a percentage of its ceiling.
    ///
    /// Exists because the ceiling is a CLIFF, not a slope: past `max_bytes`
    /// an append fails with `LogFull` rather than slowing down, and the whole
    /// log is held in memory, so the number is also this replica's resident
    /// size. An operator needs to see it coming.
    pub fn logPressure(self: *const Store) u8 {
        const max = self.log.options.max_bytes;
        if (max == 0) return 0;
        // The FILE against the ceiling, because the ceiling bounds the file.
        // On an encrypted realm the file is the larger of the two, so
        // measuring the image would under-report the pressure by the sealing
        // overhead and the warning would arrive late.
        const pct = (self.log.diskBytes() * 100) / max;
        return @intCast(@min(pct, 100));
    }

    pub fn stats(self: *const Store) Stats {
        return .{
            .ops = self.log.count(),
            .bytes = self.log.sizeBytes(),
            .last_seq = self.log.lastSeq(),
            .devices = self.devices.items.len,
            .horizon = self.pruneHorizon(),
            .dropped_bytes = self.log.recovery.dropped_bytes,
            .corrupt_at_offset = self.log.recovery.corrupt_at_offset,
            .corrupt_tail_bytes = self.log.recovery.corrupt_tail_bytes,
            .locked = self.lock != null or self.log.options.read_only,
            .consumer_groups = live: {
                var n: usize = 0;
                for (self.consumers.items) |c| if (!c.retired) {
                    n += 1;
                };
                break :live n;
            },
            .worst_consumer_lag = worst: {
                var w: u64 = 0;
                for (self.consumers.items) |c| if (!c.retired) {
                    w = @max(w, self.log.lastSeq() -| c.offset);
                };
                break :worst w;
            },
            .scopes = self.doc_index.count(),
        };
    }
};

fn lessThanString(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// fsync a directory, so a rename inside it is durable and not merely atomic.
///
/// A directory has no `Io.File` of its own, but its handle is a file
/// descriptor like any other on POSIX, and fsync on it is the documented way
/// to flush a rename. Windows has no equivalent and needs none.
///
/// `.iterate` is what makes the handle fsync-able, and it is not optional.
/// Without it std opens a directory with O_PATH wherever the platform has it,
/// which is Linux: an O_PATH descriptor refers to the entry, not to an open
/// file, so fsync answers EBADF. std classes EBADF as a programmer bug and
/// PANICS on it in debug, so `catch {}` below never sees an error and cannot
/// soften it. macOS has no O_PATH, which is why this read as portable.
fn syncDir(io: Io, path: []const u8) !void {
    if (builtin.os.tag == .windows) return;
    var d = Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return;
    defer d.close(io);
    const as_file: Io.File = .{ .handle = d.handle, .flags = .{ .nonblocking = false } };
    as_file.sync(io) catch {};
}

fn fileExists(io: Io, path: []const u8) bool {
    _ = Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

fn renderMeta(allocator: std.mem.Allocator, meta: Meta) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var hex: [16]u8 = undefined;
    try out.appendSlice(allocator, "{\n  \"format\": ");
    try out.print(allocator, "{d},\n  \"name\": ", .{format_version});
    try value_mod.appendJsonString(allocator, &out, meta.name);
    try out.print(allocator, ",\n  \"realm_id\": \"{x:0>16}\",\n  \"device\": \"{s}\",\n  \"created_ms\": {d}\n}}\n", .{
        meta.realm_id, meta.device.text(&hex), meta.created_ms,
    });
    return out.toOwnedSlice(allocator);
}

fn parseMeta(allocator: std.mem.Allocator, raw: []const u8) OpenError!Meta {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), raw, .{}) catch
        return error.InvalidRealmMeta;
    const obj = switch (parsed) {
        .object => |o| o,
        else => return error.InvalidRealmMeta,
    };

    const format = switch (obj.get("format") orelse return error.InvalidRealmMeta) {
        .integer => |i| i,
        else => return error.InvalidRealmMeta,
    };
    if (format != format_version) return error.UnsupportedRealmFormat;

    const name = switch (obj.get("name") orelse return error.InvalidRealmMeta) {
        .string => |s| s,
        else => return error.InvalidRealmMeta,
    };
    const realm_text = switch (obj.get("realm_id") orelse return error.InvalidRealmMeta) {
        .string => |s| s,
        else => return error.InvalidRealmMeta,
    };
    const device_text = switch (obj.get("device") orelse return error.InvalidRealmMeta) {
        .string => |s| s,
        else => return error.InvalidRealmMeta,
    };
    const created = switch (obj.get("created_ms") orelse std.json.Value{ .integer = 0 }) {
        .integer => |i| i,
        else => 0,
    };

    const realm_id = (DeviceId.parse(realm_text) catch return error.InvalidRealmMeta).raw;
    const device = DeviceId.parse(device_text) catch return error.InvalidRealmMeta;

    return .{
        .name = try allocator.dupe(u8, name),
        .realm_id = realm_id,
        .device = device,
        .created_ms = @intCast(@max(created, 0)),
    };
}

/// Replace `<dir>/<name>` with `data`, atomically and durably.
///
/// A free function rather than a method because `creds.zig` needs exactly
/// this and must not get a second, subtly different implementation: there is
/// one place in the tree that knows how to land a side file safely, and this
/// is it.
///
/// ATOMIC IS NOT THE SAME AS DURABLE. A rename makes the new file visible in
/// one step, which is what stops a reader seeing half a file — but on a crash
/// the rename can be on disk while the BYTES are still in the page cache, and
/// the realm comes back with an empty devices.json. An empty devices.json is a
/// lost set of acknowledgement cursors, and a lost cursor is compaction
/// pruning ops a device still needed. So the data is flushed before the
/// rename, not after.
pub fn writeFileAtomicIn(
    allocator: std.mem.Allocator,
    io: Io,
    dir: []const u8,
    name: []const u8,
    data: []const u8,
) !void {
    const final = try std.fs.path.join(allocator, &.{ dir, name });
    defer allocator.free(final);
    const tmp = try std.fmt.allocPrint(allocator, "{s}.tmp", .{final});
    defer allocator.free(tmp);

    const f = try Dir.cwd().createFile(io, tmp, .{ .truncate = true });
    {
        defer f.close(io);
        try f.writePositionalAll(io, data, 0);
        try f.sync(io);
    }
    try Dir.cwd().rename(tmp, Dir.cwd(), final, io);
    // And the DIRECTORY, because the rename is a change to the directory, not
    // to the file: flushing the bytes says nothing about whether the new name
    // survives a power cut. POSIX needs both.
    try syncDir(io, dir);
}

// ───────────────────────────── tests ─────────────────────────────

const testing = std.testing;

const Harness = struct {
    allocator: std.mem.Allocator,
    threaded: *Io.Threaded,
    io: Io,
    root: []const u8,

    fn create(allocator: std.mem.Allocator, tag: []const u8) !Harness {
        const threaded = try allocator.create(Io.Threaded);
        threaded.* = .init(allocator, .{});
        const io = threaded.io();
        var seed: [8]u8 = undefined;
        io.random(&seed);
        const root = try std.fmt.allocPrint(allocator, "/tmp/hkm-store-test-{s}-{x}", .{
            tag, std.mem.readInt(u64, &seed, .little),
        });
        try Dir.cwd().createDirPath(io, root);
        return .{ .allocator = allocator, .threaded = threaded, .io = io, .root = root };
    }

    fn sub(self: Harness, name: []const u8) ![]const u8 {
        return std.fs.path.join(self.allocator, &.{ self.root, name });
    }

    fn deinit(self: *Harness) void {
        removeTree(self.io, self.root);
        self.allocator.free(self.root);
        self.threaded.deinit();
        self.allocator.destroy(self.threaded);
    }
};

fn removeTree(io: Io, path: []const u8) void {
    var d = Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return;
    var it = d.iterate();
    while (it.next(io) catch null) |e| {
        if (e.kind == .directory) {
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            const child = std.fmt.bufPrint(&buf, "{s}/{s}", .{ path, e.name }) catch continue;
            removeTree(io, child);
        } else {
            d.deleteFile(io, e.name) catch {};
        }
    }
    d.close(io);
    Dir.cwd().deleteDir(io, path) catch {};
}

test "a realm is created, reopened, and keeps its identity" {
    const a = testing.allocator;
    var h = try Harness.create(a, "identity");
    defer h.deinit();
    const dir = try h.sub("realm");
    defer a.free(dir);

    var realm_id: u64 = 0;
    var device: u64 = 0;
    {
        var s = try Store.create(a, h.io, dir, "clinic", 1000, .{ .sync = .never });
        defer s.close();
        realm_id = s.meta.realm_id;
        device = s.meta.device.raw;
        _ = try s.write(.set, "", "patients", "p1", "name", .{ .string = "Ada" }, 1001);
    }

    var s = try Store.open(a, h.io, dir, .{ .sync = .never });
    defer s.close();
    try testing.expectEqual(realm_id, s.meta.realm_id);
    try testing.expectEqual(device, s.meta.device.raw);
    try testing.expectEqualStrings("clinic", s.meta.name);
    // dev_seq picks up past the highest one in the log, so no id is reused.
    try testing.expectEqual(@as(u64, 2), s.next_dev_seq);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const json = (try s.documentJson(arena.allocator(), "", "patients", "p1")).?;
    try testing.expectEqualStrings("{\"name\":\"Ada\"}", json);
}

test "a realm refuses a second writer and still serves readers" {
    const a = testing.allocator;
    var h = try Harness.create(a, "busy");
    defer h.deinit();
    const dir = try h.sub("realm");
    defer a.free(dir);

    var first = try Store.create(a, h.io, dir, "clinic", 1000, .{ .sync = .never });
    defer first.close();
    _ = try first.write(.set, "", "c", "d", "f", .{ .int = 1 }, 1001);

    // THE SCENARIO THIS PREVENTS. Two writers each kept their own copy of the
    // log in memory and appended at their own byte offsets, so the second
    // write landed on top of the first — and both were told they had
    // succeeded. A device that is told its push committed drops it from its
    // outbox, so the loss was silent and final.
    try testing.expectError(error.RealmBusy, Store.open(a, h.io, dir, .{ .sync = .never }));

    // Read-only still opens, because `stat`, `log` and `verify` have to work
    // against a realm a server is serving.
    var reader = try Store.open(a, h.io, dir, .{ .read_only = true });
    defer reader.close();
    try testing.expectEqual(@as(usize, 1), reader.log.count());
}

test "a corrupt record refuses an appendable open and loses nothing" {
    const a = testing.allocator;
    var h = try Harness.create(a, "corrupt");
    defer h.deinit();
    const dir = try h.sub("realm");
    defer a.free(dir);

    const oplog = try std.fs.path.join(a, &.{ dir, oplog_file });
    defer a.free(oplog);

    var size_before: u64 = 0;
    var bad_at: usize = 0;
    {
        var s = try Store.create(a, h.io, dir, "clinic", 1000, .{ .sync = .never });
        defer s.close();
        for (1..11) |i| {
            _ = try s.write(.set, "", "c", "d", "f", .{ .int = @intCast(i) }, 1000 + i);
        }
        size_before = s.log.sizeBytes();
        // Byte inside the FIFTH record's payload — the middle of the history,
        // not its tail.
        bad_at = @intCast(s.log.entries.items[4].offset);
    }

    {
        const f = try Dir.cwd().createFile(h.io, oplog, .{ .read = true, .truncate = false });
        defer f.close(h.io);
        var one: [1]u8 = undefined;
        _ = try f.readPositionalAll(h.io, &one, bad_at + 8);
        one[0] ^= 0x01;
        try f.writePositionalAll(h.io, &one, bad_at + 8);
    }

    // ONE flipped byte used to cost the whole history: an appendable open
    // treated the damage as a torn tail and truncated to the good prefix, so
    // an ordinary `hkm sync set` turned ten documents into four and exited
    // zero. Now it refuses, and the bytes are still there.
    try testing.expectError(error.LogCorrupt, Store.open(a, h.io, dir, .{ .sync = .never }));

    var reader = try Store.open(a, h.io, dir, .{ .read_only = true });
    defer reader.close();
    try testing.expectEqual(size_before, reader.log.sizeBytes());
    try testing.expect(reader.log.recovery.corrupt_at_offset != null);
    try testing.expect(reader.log.recovery.corrupt_tail_bytes > 0);
    // And it is NOT described as a torn tail, which is the reading that tells
    // an operator to ignore it.
    try testing.expectEqual(@as(u64, 0), reader.log.recovery.dropped_bytes);
}

test "two partitions holding the same document id do not fold into each other" {
    const a = testing.allocator;
    var h = try Harness.create(a, "parts");
    defer h.deinit();
    const dir = try h.sub("realm");
    defer a.free(dir);

    var s = try Store.create(a, h.io, dir, "clinic", 1000, .{ .sync = .never });
    defer s.close();
    _ = try s.write(.set, "tenantA", "patients", "p1", "ssn", .{ .string = "AAA" }, 1001);
    _ = try s.write(.set, "tenantB", "patients", "p1", "ssn", .{ .string = "BBB" }, 1002);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    // Before the partition was part of a document's identity, both of these
    // answered "BBB" — the later write won for both tenants — and either
    // tenant could read the other's value by naming the document.
    try testing.expectEqualStrings("{\"ssn\":\"AAA\"}", (try s.documentJson(ar, "tenantA", "patients", "p1")).?);
    try testing.expectEqualStrings("{\"ssn\":\"BBB\"}", (try s.documentJson(ar, "tenantB", "patients", "p1")).?);
    // And the default partition holds no such document at all.
    try testing.expectEqual(@as(?[]const u8, null), try s.documentJson(ar, "", "patients", "p1"));

    // Listing is scoped the same way.
    const in_a = try s.documentIds(ar, "tenantA", "patients");
    try testing.expectEqual(@as(usize, 1), in_a.len);
    const parts = try s.partitions(ar);
    try testing.expectEqual(@as(usize, 2), parts.len);
}

test "an encrypted realm round-trips, and the oplog file holds no cleartext" {
    const a = testing.allocator;
    var h = try Harness.create(a, "encrealm");
    defer h.deinit();
    const dir = try h.sub("realm");
    defer a.free(dir);

    const key = vault.generate(h.io);
    const secret: vault.Secret = .{ .key = key };

    {
        var s = try Store.create(a, h.io, dir, "clinic", 1000, .{ .sync = .never, .secret = secret });
        defer s.close();
        _ = try s.write(.set, "acme.clinic.ward4", "observations", "bed-2", "systolic", .{ .int = 128 }, 1000);
        _ = try s.write(.set, "acme.clinic.ward4", "observations", "bed-2", "note", .{ .string = "patient resting" }, 1001);
        try testing.expect(s.log.encrypted());
    }

    // The scope, the collection, the field and the text are all ops, so all of
    // them are inside the sealed records.
    {
        const path = try std.fs.path.join(a, &.{ dir, oplog_file });
        defer a.free(path);
        const raw = try Dir.cwd().readFileAlloc(h.io, path, a, .limited(1 << 20));
        defer a.free(raw);
        for ([_][]const u8{ "acme.clinic.ward4", "observations", "systolic", "patient resting" }) |needle| {
            try testing.expect(std.mem.indexOf(u8, raw, needle) == null);
        }
    }

    // With the key, the document reads back exactly as it was written.
    {
        var s = try Store.open(a, h.io, dir, .{ .sync = .never, .secret = secret });
        defer s.close();
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const json = (try s.documentJson(arena.allocator(), "acme.clinic.ward4", "observations", "bed-2")).?;
        try testing.expectEqualStrings("{\"note\":\"patient resting\",\"systolic\":128}", json);
    }

    // Without it, the realm does not open at all — and the wrong key is named
    // as the wrong key rather than as corruption.
    try testing.expectError(error.KeyRequired, Store.open(a, h.io, dir, .{ .sync = .never }));
    try testing.expectError(error.WrongKey, Store.open(a, h.io, dir, .{
        .sync = .never,
        .secret = .{ .key = vault.generate(h.io) },
    }));
}

test "compaction does not quietly decrypt the realm" {
    const a = testing.allocator;
    var h = try Harness.create(a, "enccompact");
    defer h.deinit();
    const dir = try h.sub("realm");
    defer a.free(dir);

    const secret: vault.Secret = .{ .key = vault.generate(h.io) };
    var s = try Store.create(a, h.io, dir, "clinic", 1000, .{ .sync = .never, .secret = secret });
    defer s.close();
    for (1..6) |i| {
        _ = try s.write(.set, "", "c", "d", "f", .{ .int = @intCast(i) }, 1000 + i);
    }

    _ = try s.compact(.{ .now_ms = 2_000_000 });

    // Compaction builds a NEW log and renames it over the live one. Passing
    // the key to that new log is the only thing keeping the realm encrypted,
    // and losing it would look like nothing at all: the realm still works, and
    // is now readable by anyone who can read the directory.
    try testing.expect(s.log.encrypted());
    const path = try std.fs.path.join(a, &.{ dir, oplog_file });
    defer a.free(path);
    const raw = try Dir.cwd().readFileAlloc(h.io, path, a, .limited(1 << 20));
    defer a.free(raw);
    try testing.expectEqualStrings(log_mod.sealed_magic, raw[0..8]);

    // And it still reopens under the same key afterwards.
    s.close();
    s = try Store.open(a, h.io, dir, .{ .sync = .never, .secret = secret });
    try testing.expectEqual(@as(usize, 5), s.log.count());
}

test "rekey encrypts, rotates and decrypts, and every cursor survives" {
    const a = testing.allocator;
    var h = try Harness.create(a, "rekey");
    defer h.deinit();
    const dir = try h.sub("realm");
    defer a.free(dir);

    const first = vault.generate(h.io);
    const second = vault.generate(h.io);
    const phone: DeviceId = .{ .raw = 0xAAAA };

    // Start cleartext, with history and with a device cursor to protect.
    var s = try Store.create(a, h.io, dir, "clinic", 1000, .{ .sync = .never });
    defer s.close();
    for (1..8) |i| {
        _ = try s.write(.set, "", "c", "d", "f", .{ .int = @intCast(i) }, 1000 + i);
    }
    try s.ack(phone, 4, "ada's phone", 2000);
    const last_seq = s.log.lastSeq();
    try testing.expect(!s.log.encrypted());

    // ── encrypt ──
    const r1 = try s.rekey(.{ .key = first });
    try testing.expect(!r1.was_encrypted and r1.now_encrypted);
    try testing.expectEqual(@as(usize, 7), r1.ops);
    try testing.expect(s.log.encrypted());
    // THE POINT OF PRESERVING SEQUENCE NUMBERS: a cursor recorded before the
    // rekey still names the same op afterwards. Renumbering here would make
    // every device re-send its history, or skip part of it.
    try testing.expectEqual(last_seq, s.log.lastSeq());
    try testing.expectEqual(@as(u64, 4), s.deviceRecord(phone).?.acked);
    try testing.expect(s.log.verify().ok);

    // ── rotate onto a second key ──
    const r2 = try s.rekey(.{ .key = second });
    try testing.expect(r2.was_encrypted and r2.now_encrypted);
    try testing.expectEqual(last_seq, s.log.lastSeq());
    try testing.expectEqual(@as(u64, 4), s.deviceRecord(phone).?.acked);

    // The old key is genuinely dead.
    s.close();
    try testing.expectError(error.WrongKey, Store.open(a, h.io, dir, .{
        .sync = .never,
        .secret = .{ .key = first },
    }));
    s = try Store.open(a, h.io, dir, .{ .sync = .never, .secret = .{ .key = second } });
    try testing.expectEqual(@as(usize, 7), s.log.count());

    // ── decrypt back ──
    const r3 = try s.rekey(.none);
    try testing.expect(r3.was_encrypted and !r3.now_encrypted);
    try testing.expect(!s.log.encrypted());
    try testing.expectEqual(last_seq, s.log.lastSeq());
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    try testing.expectEqualStrings(
        "{\"f\":7}",
        (try s.documentJson(arena.allocator(), "", "c", "d")).?,
    );
    s.close();
    s = try Store.open(a, h.io, dir, .{ .sync = .never });
    try testing.expectEqual(@as(usize, 7), s.log.count());
}

test "rekey leaves the realm alone when it cannot finish" {
    const a = testing.allocator;
    var h = try Harness.create(a, "rekeyfail");
    defer h.deinit();
    const dir = try h.sub("realm");
    defer a.free(dir);

    // A ceiling the cleartext log fits under and the encrypted rewrite does
    // not: the rewrite runs out of room part way through.
    var s = try Store.create(a, h.io, dir, "clinic", 1000, .{ .sync = .never });
    defer s.close();
    for (1..40) |i| {
        _ = try s.write(.set, "", "c", "d", "f", .{ .int = @intCast(i) }, 1000 + i);
    }
    const before = s.log.diskBytes();
    s.log.options.max_bytes = @intCast(before + 8);

    try testing.expectError(error.LogFull, s.rekey(.{ .key = vault.generate(h.io) }));

    // Still cleartext, still every op, still readable — and no stray
    // `.rekey` file left behind to be mistaken for a log.
    try testing.expect(!s.log.encrypted());
    try testing.expectEqual(@as(usize, 39), s.log.count());
    try testing.expectEqual(before, s.log.diskBytes());
    const stray = try std.fs.path.join(a, &.{ dir, oplog_file ++ ".rekey" });
    defer a.free(stray);
    try testing.expect(!fileExists(h.io, stray));
}

test "a rewrite that dies between the close and the reopen can still be closed" {
    const a = testing.allocator;
    var h = try Harness.create(a, "rewindow");
    defer h.deinit();
    const dir = try h.sub("realm");
    defer a.free(dir);

    var s = try Store.create(a, h.io, dir, "clinic", 1000, .{ .sync = .never });
    for (1..5) |i| _ = try s.write(.set, "", "c", "d", "f", .{ .int = @intCast(i) }, 1000 + i);

    // The window `rekey` and `compact` both pass through: the live log is
    // closed, and the rename or the reopen after it fails. Both return the
    // error to a caller whose `defer store.close()` then runs. `Log.close`
    // ends with `self.* = undefined` — a real 0xAA fill in a safe build — so
    // without the flag this is a close of garbage: a wild file handle and a
    // free of a pointer that was never an allocation.
    s.log.close();
    s.log_live = false;

    s.close();
}

test "compaction keeps the log's options" {
    const a = testing.allocator;
    var h = try Harness.create(a, "copts");
    defer h.deinit();
    const dir = try h.sub("realm");
    defer a.free(dir);

    var s = try Store.create(a, h.io, dir, "clinic", 1000, .{ .sync = .never, .max_bytes = 4 << 20 });
    defer s.close();
    for (1..6) |i| _ = try s.write(.set, "", "c", "d", "f", .{ .int = @intCast(i) }, 1000 + i);

    _ = try s.compact(.{ .now_ms = 2_000_000 });

    // `compact` read these out of the log AFTER closing it, and `close` ends
    // with `self.* = undefined` — a real 0xAA fill in a safe build. The
    // ceiling came back as 12 exabytes, so the limit that stops a log growing
    // past what it can reopen silently stopped existing.
    try testing.expectEqual(@as(usize, 4 << 20), s.log.options.max_bytes);
    try testing.expectEqual(log_mod.SyncMode.never, s.log.options.sync);
}

test "creating over an existing realm is refused" {
    const a = testing.allocator;
    var h = try Harness.create(a, "exists");
    defer h.deinit();
    const dir = try h.sub("realm");
    defer a.free(dir);

    var s = try Store.create(a, h.io, dir, "one", 1000, .{ .sync = .never });
    s.close();
    try testing.expectError(error.RealmAlreadyExists, Store.create(a, h.io, dir, "two", 1000, .{}));
}

test "opening a directory that is not a realm fails" {
    const a = testing.allocator;
    var h = try Harness.create(a, "notrealm");
    defer h.deinit();
    const dir = try h.sub("empty");
    defer a.free(dir);
    try Dir.cwd().createDirPath(h.io, dir);
    try testing.expectError(error.NotARealm, Store.open(a, h.io, dir, .{}));
}

test "two replicas converge on the same document, whichever way the ops travel" {
    const a = testing.allocator;
    var h = try Harness.create(a, "converge");
    defer h.deinit();
    const dir_a = try h.sub("a");
    defer a.free(dir_a);
    const dir_b = try h.sub("b");
    defer a.free(dir_b);

    var sa = try Store.create(a, h.io, dir_a, "r", 1000, .{ .sync = .never });
    defer sa.close();
    var sb = try Store.create(a, h.io, dir_b, "r", 1000, .{ .sync = .never });
    defer sb.close();

    // Both offline. A sets the name and adds a tag; B sets the name later and
    // increments a counter.
    _ = try sa.write(.set, "", "c", "d", "name", .{ .string = "from-a" }, 2000);
    _ = try sa.write(.sadd, "", "c", "d", "tags", .{ .string = "x" }, 2001);
    _ = try sa.write(.inc, "", "c", "d", "votes", .{ .int = 1 }, 2002);
    _ = try sb.write(.set, "", "c", "d", "name", .{ .string = "from-b" }, 3000);
    _ = try sb.write(.inc, "", "c", "d", "votes", .{ .int = 1 }, 3001);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    // They meet.
    const from_a = try sa.changesSince(ar, 0, 1000, .{});
    const from_b = try sb.changesSince(ar, 0, 1000, .{});
    const into_b = sb.applyRemote(from_a, 4000);
    const into_a = sa.applyRemote(from_b, 4000);
    try testing.expectEqual(@as(usize, 3), into_b.accepted);
    try testing.expectEqual(@as(usize, 2), into_a.accepted);
    try testing.expectEqual(@as(usize, 0), into_a.rejected);

    const ja = (try sa.documentJson(ar, "", "c", "d")).?;
    const jb = (try sb.documentJson(ar, "", "c", "d")).?;
    try testing.expectEqualStrings(ja, jb);
    // B wrote the name later, so B's name wins; both increments survived.
    try testing.expectEqualStrings("{\"name\":\"from-b\",\"tags\":[\"x\"],\"votes\":2}", ja);

    // Syncing again changes nothing and accepts nothing: the op ids are known.
    const again = sb.applyRemote(try sa.changesSince(ar, 0, 1000, .{}), 5000);
    try testing.expectEqual(@as(usize, 0), again.accepted);
    try testing.expectEqualStrings(jb, (try sb.documentJson(ar, "", "c", "d")).?);
}

test "a remote op with an absurd clock is rejected without blocking the batch" {
    const a = testing.allocator;
    var h = try Harness.create(a, "drift");
    defer h.deinit();
    const dir = try h.sub("r");
    defer a.free(dir);

    var s = try Store.create(a, h.io, dir, "r", 1000, .{ .sync = .never });
    defer s.close();

    const good: Op = .{
        .device = .{ .raw = 2 },
        .dev_seq = 1,
        .hlc = .{ .wall = 1000, .counter = 0 },
        .kind = .set,
        .collection = "c",
        .doc = "d",
        .path = "ok",
        .value = .{ .int = 1 },
    };
    var far_future = good;
    far_future.dev_seq = 2;
    far_future.path = "bad";
    far_future.hlc = .{ .wall = 1000 + hlc.default_max_drift_ms + 1, .counter = 0 };
    var bad_name = good;
    bad_name.dev_seq = 3;
    bad_name.collection = "not a name";

    const out = s.applyRemote(&.{ good, far_future, bad_name }, 1000);
    try testing.expectEqual(@as(usize, 1), out.accepted);
    try testing.expectEqual(@as(usize, 2), out.rejected);
    try testing.expectEqualStrings("ClockDriftTooLarge", out.first_error.?);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const json = (try s.documentJson(arena.allocator(), "", "c", "d")).?;
    try testing.expectEqualStrings("{\"ok\":1}", json);
}

test "device acks persist and set the prune horizon" {
    const a = testing.allocator;
    var h = try Harness.create(a, "acks");
    defer h.deinit();
    const dir = try h.sub("r");
    defer a.free(dir);

    {
        var s = try Store.create(a, h.io, dir, "r", 1000, .{ .sync = .never });
        defer s.close();
        for (0..5) |i| {
            _ = try s.write(.set, "", "c", "d", "f", .{ .int = @intCast(i) }, 1000 + i);
        }
        // A device the server has heard of but which has acknowledged nothing
        // pins the horizon at zero — it still needs everything.
        try s.ack(.{ .raw = 42 }, 0, "phone", 2000);
        try testing.expectEqual(@as(u64, 0), s.pruneHorizon());
        try s.ack(.{ .raw = 42 }, 3, "phone", 2001);
        try testing.expectEqual(@as(u64, 3), s.pruneHorizon());
        // A cursor never goes backwards.
        try s.ack(.{ .raw = 42 }, 1, "phone", 2002);
        try testing.expectEqual(@as(u64, 3), s.pruneHorizon());
    }

    var s = try Store.open(a, h.io, dir, .{ .sync = .never });
    defer s.close();
    try testing.expectEqual(@as(u64, 3), s.pruneHorizon());
    const rec = s.deviceRecord(.{ .raw = 42 }).?;
    try testing.expectEqualStrings("phone", rec.name);
}

test "compaction without prune keeps every op and rebuilds the chain" {
    const a = testing.allocator;
    var h = try Harness.create(a, "defrag");
    defer h.deinit();
    const dir = try h.sub("r");
    defer a.free(dir);

    var s = try Store.create(a, h.io, dir, "r", 1000, .{ .sync = .never });
    defer s.close();
    for (0..10) |i| {
        _ = try s.write(.set, "", "c", "d", "f", .{ .int = @intCast(i) }, 1000 + i);
    }

    const r = try s.compact(.{ .now_ms = 9000 });
    try testing.expectEqual(@as(usize, 10), r.before_ops);
    try testing.expectEqual(@as(usize, 10), r.after_ops);
    try testing.expect(s.log.verify().ok);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    try testing.expectEqualStrings("{\"f\":9}", (try s.documentJson(arena.allocator(), "", "c", "d")).?);
}

test "prune drops superseded ops below the horizon and keeps the state identical" {
    const a = testing.allocator;
    var h = try Harness.create(a, "prune");
    defer h.deinit();
    const dir = try h.sub("r");
    defer a.free(dir);

    var s = try Store.create(a, h.io, dir, "r", 1000, .{ .sync = .never });
    defer s.close();

    // A history full of waste: ten overwrites, a field added then deleted, a
    // tag added then removed, and a document created then deleted.
    for (0..10) |i| {
        _ = try s.write(.set, "", "c", "d1", "f", .{ .int = @intCast(i) }, 1000 + i);
    }
    _ = try s.write(.set, "", "c", "d1", "gone", .{ .int = 1 }, 1100);
    _ = try s.write(.del, "", "c", "d1", "gone", .null, 1101);
    _ = try s.write(.sadd, "", "c", "d1", "tags", .{ .string = "keep" }, 1102);
    _ = try s.write(.sadd, "", "c", "d1", "tags", .{ .string = "drop" }, 1103);
    _ = try s.write(.srem, "", "c", "d1", "tags", .{ .string = "drop" }, 1104);
    _ = try s.write(.inc, "", "c", "d1", "n", .{ .int = 2 }, 1105);
    _ = try s.write(.inc, "", "c", "d1", "n", .{ .int = 3 }, 1106);
    _ = try s.write(.set, "", "c", "d2", "x", .{ .int = 1 }, 1200);
    _ = try s.write(.docdel, "", "c", "d2", "", .null, 1201);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const before = try a.dupe(u8, (try s.documentJson(ar, "", "c", "d1")).?);
    defer a.free(before);

    // Within the retention window, prune drops nothing — the default keeps a
    // week of history whatever the acknowledgements say.
    const fresh = try s.compact(.{ .prune = true, .now_ms = 2000 });
    try testing.expectEqual(fresh.before_ops, fresh.after_ops);

    // Now a device acknowledges the whole log, and the operator says they do
    // mean to reclaim the history.
    try s.ack(.{ .raw = 77 }, s.log.lastSeq(), "phone", 2000);
    const r = try s.compact(.{ .prune = true, .keep_ms = 0, .now_ms = 9001 });
    try testing.expect(r.after_ops < r.before_ops);
    try testing.expect(s.log.verify().ok);

    // The whole point: less log, same answers.
    const after = (try s.documentJson(ar, "", "c", "d1")).?;
    try testing.expectEqualStrings(before, after);
    try testing.expectEqualStrings("{\"f\":9,\"n\":5,\"tags\":[\"keep\"]}", after);
    try testing.expectEqual(@as(?[]const u8, null), try s.documentJson(ar, "", "c", "d2"));

    // Cursors were re-based onto the shorter log, not left dangling past it.
    try testing.expect(s.deviceRecord(.{ .raw = 77 }).?.acked <= s.log.lastSeq());
}

test "prune leaves ops above the horizon alone" {
    const a = testing.allocator;
    var h = try Harness.create(a, "horizon");
    defer h.deinit();
    const dir = try h.sub("r");
    defer a.free(dir);

    var s = try Store.create(a, h.io, dir, "r", 1000, .{ .sync = .never });
    defer s.close();

    for (0..4) |i| _ = try s.write(.set, "", "c", "d", "f", .{ .int = @intCast(i) }, 1000 + i);
    // The phone has only seen the first two.
    try s.ack(.{ .raw = 5 }, 2, "phone", 2000);
    for (0..4) |i| _ = try s.write(.set, "", "c", "d", "f", .{ .int = @intCast(10 + i) }, 1100 + i);

    const r = try s.compact(.{ .prune = true, .keep_ms = 0, .now_ms = 9000 });
    // Ops 1 and 2 are superseded AND acknowledged, so they can go; 3 onwards
    // must stay, because the phone has not received them and needs each
    // intermediate value to reach the same answer we did.
    try testing.expect(r.after_ops >= 6);
    try testing.expect(r.after_ops < r.before_ops);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    try testing.expectEqualStrings("{\"f\":13}", (try s.documentJson(arena.allocator(), "", "c", "d")).?);
}

test "a fresh realm can adopt a server's realm id, a used one cannot" {
    const a = testing.allocator;
    var h = try Harness.create(a, "adopt");
    defer h.deinit();
    const dir = try h.sub("r");
    defer a.free(dir);

    {
        var s = try Store.create(a, h.io, dir, "device", 1000, .{ .sync = .never });
        defer s.close();
        try s.adoptRealm(0xdeadbeefcafef00d);
        try testing.expectEqual(@as(u64, 0xdeadbeefcafef00d), s.meta.realm_id);

        _ = try s.write(.set, "", "c", "d", "f", .{ .int = 1 }, 1001);
        try testing.expectError(error.RealmHasHistory, s.adoptRealm(1));
    }

    // It survived the rewrite of realm.json.
    var s = try Store.open(a, h.io, dir, .{ .sync = .never });
    defer s.close();
    try testing.expectEqual(@as(u64, 0xdeadbeefcafef00d), s.meta.realm_id);
}

test "forgetting a device releases the prune horizon it was pinning" {
    const a = testing.allocator;
    var h = try Harness.create(a, "forget");
    defer h.deinit();
    const dir = try h.sub("r");
    defer a.free(dir);

    var s = try Store.create(a, h.io, dir, "r", 1000, .{ .sync = .never });
    defer s.close();
    for (0..3) |i| _ = try s.write(.set, "", "c", "d", "f", .{ .int = @intCast(i) }, 1000 + i);

    try s.ack(.{ .raw = 1 }, 3, "live", 2000);
    try s.ack(.{ .raw = 2 }, 0, "wiped-phone", 2000);
    // The wiped phone has acknowledged nothing, so nothing can be pruned.
    try testing.expectEqual(@as(u64, 0), s.pruneHorizon());

    try testing.expect(try s.forgetDevice(.{ .raw = 2 }));
    try testing.expectEqual(@as(u64, 3), s.pruneHorizon());
    // Its ops are still here: forgetting a device is not deleting its history.
    try testing.expectEqual(@as(usize, 3), s.log.count());
    // Forgetting it twice is not an error worth two messages.
    try testing.expect(!try s.forgetDevice(.{ .raw = 2 }));
    // Still LISTED, so `hkm sync devices` can show what it wrote.
    try testing.expect(s.deviceRecord(.{ .raw = 2 }).?.forgotten);

    // And if it comes back, it holds compaction again.
    try s.ack(.{ .raw = 2 }, 1, "wiped-phone", 3000);
    try testing.expect(!s.deviceRecord(.{ .raw = 2 }).?.forgotten);
    try testing.expectEqual(@as(u64, 1), s.pruneHorizon());
}

test "a forgotten device stays forgotten across a reopen" {
    const a = testing.allocator;
    var h = try Harness.create(a, "forget-persist");
    defer h.deinit();
    const dir = try h.sub("r");
    defer a.free(dir);

    {
        var s = try Store.create(a, h.io, dir, "r", 1000, .{ .sync = .never });
        defer s.close();
        _ = try s.write(.set, "", "c", "d", "f", .{ .int = 1 }, 1000);
        // An op from the dead device, so the log itself re-creates its record
        // at every open — the reason the flag has to be persisted.
        const outcome = s.applyRemote(&.{.{
            .device = .{ .raw = 2 },
            .dev_seq = 1,
            .hlc = .{ .wall = 1001, .counter = 0 },
            .kind = .set,
            .collection = "c",
            .doc = "d",
            .path = "g",
            .value = .{ .int = 2 },
        }}, 1002);
        try testing.expectEqual(@as(usize, 1), outcome.accepted);
        try testing.expectEqual(@as(u64, 0), s.pruneHorizon());
        try testing.expect(try s.forgetDevice(.{ .raw = 2 }));
        try testing.expectEqual(@as(u64, 2), s.pruneHorizon());
    }

    var s = try Store.open(a, h.io, dir, .{ .sync = .never });
    defer s.close();
    try testing.expect(s.deviceRecord(.{ .raw = 2 }).?.forgotten);
    try testing.expectEqual(@as(u64, 2), s.pruneHorizon());
}

test "peer cursors persist and do not forget other peers" {
    const a = testing.allocator;
    var h = try Harness.create(a, "peers");
    defer h.deinit();
    const dir = try h.sub("r");
    defer a.free(dir);

    {
        var s = try Store.create(a, h.io, dir, "r", 1000, .{ .sync = .never });
        defer s.close();
        try testing.expectEqual(@as(u64, 0), s.peerCursor("hub").pushed);
        try s.setPeerCursor("hub", .{ .pushed = 10, .pulled = 20 });
        try s.setPeerCursor("laptop", .{ .pushed = 3, .pulled = 4 });
    }

    var s = try Store.open(a, h.io, dir, .{ .sync = .never });
    defer s.close();
    try testing.expectEqual(@as(u64, 10), s.peerCursor("hub").pushed);
    try testing.expectEqual(@as(u64, 20), s.peerCursor("hub").pulled);
    // Writing one peer kept the other.
    try testing.expectEqual(@as(u64, 3), s.peerCursor("laptop").pushed);
    try testing.expectEqual(@as(u64, 0), s.peerCursor("never-seen").pushed);
}

test "document listing skips deleted documents" {
    const a = testing.allocator;
    var h = try Harness.create(a, "list");
    defer h.deinit();
    const dir = try h.sub("r");
    defer a.free(dir);

    var s = try Store.create(a, h.io, dir, "r", 1000, .{ .sync = .never });
    defer s.close();
    _ = try s.write(.set, "", "c", "b", "f", .{ .int = 1 }, 1000);
    _ = try s.write(.set, "", "c", "a", "f", .{ .int = 1 }, 1001);
    _ = try s.write(.set, "", "c", "z", "f", .{ .int = 1 }, 1002);
    _ = try s.write(.docdel, "", "c", "z", "", .null, 1003);
    _ = try s.write(.set, "", "other", "q", "f", .{ .int = 1 }, 1004);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    const docs = try s.documentIds(ar, "", "c");
    try testing.expectEqual(@as(usize, 2), docs.len);
    try testing.expectEqualStrings("a", docs[0]);
    try testing.expectEqualStrings("b", docs[1]);

    const cols = try s.collections(ar, "");
    try testing.expectEqual(@as(usize, 2), cols.len);
    try testing.expectEqualStrings("c", cols[0]);
    try testing.expectEqualStrings("other", cols[1]);
}

test "a create that cannot open the log leaves no half-made realm behind" {
    // The failure is forced the only deterministic way there is: hold the
    // lock file open exclusively FIRST, so `create` gets past its
    // RealmAlreadyExists check (there is no realm.json yet), writes the
    // identity file, and only then fails to take the lock.
    //
    // What is asserted is not that `create` fails — that was already true —
    // but that the directory afterwards is NOT a realm. Before the errdefer
    // it was: realm.json survived with a random realm_id, which made the
    // operation unretryable and any later sync a permanent RealmMismatch.
    const a = testing.allocator;
    var h = try Harness.create(a, "create-rollback");
    defer h.deinit();
    const dir = try h.sub("r");
    defer a.free(dir);

    try Dir.cwd().createDirPath(h.io, dir);
    const lock_path = try std.fs.path.join(a, &.{ dir, lock_file });
    defer a.free(lock_path);
    var held = try Dir.cwd().createFile(h.io, lock_path, .{
        .truncate = false,
        .lock = .exclusive,
        .lock_nonblocking = true,
    });

    try testing.expectError(
        error.RealmBusy,
        Store.create(a, h.io, dir, "device", 1000, .{ .sync = .never }),
    );

    const meta_path = try std.fs.path.join(a, &.{ dir, realm_file });
    defer a.free(meta_path);
    try testing.expect(!fileExists(h.io, meta_path));

    // And the retry, once the blocker is gone, succeeds — which is the point.
    held.close(h.io);
    var s = try Store.create(a, h.io, dir, "device", 1000, .{ .sync = .never });
    defer s.close();
    try testing.expect(s.meta.realm_id != 0);
}

test "an adapted lookup finds a key the joined form stored" {
    // The one thing that would make `DocTripleAdapter` silently wrong: a hash
    // that disagrees with the one `StringContext` gives the joined key. The
    // map would then store under one slot and look up in another, every
    // lookup would miss, and `docOps` would return an EMPTY document rather
    // than failing — a corrupted read that no other test would catch, because
    // every other test writes and reads through the same (consistent) path
    // only after a successful insert.
    //
    // So this asserts the two hashes are equal directly, and then that a
    // round trip through the real map works for keys with an empty partition,
    // an empty collection, and a name long enough to span more than one
    // Wyhash block.
    const a = testing.allocator;
    const cases = [_]Store.DocTriple{
        .{ .partition = "", .collection = "c", .doc = "d1" },
        .{ .partition = "tenant-a", .collection = "patients", .doc = "p-1" },
        .{ .partition = "", .collection = "", .doc = "" },
        .{ .partition = "p", .collection = "coll", .doc = "a-document-name-long-enough-to-span-more-than-one-wyhash-block-of-input" },
    };

    var map: std.StringHashMapUnmanaged(u32) = .empty;
    defer {
        var it = map.iterator();
        while (it.next()) |e| a.free(e.key_ptr.*);
        map.deinit(a);
    }

    for (cases, 0..) |c, i| {
        const joined = try Store.docKey(a, c.partition, c.collection, c.doc);
        errdefer a.free(joined);

        try testing.expectEqual(
            std.hash_map.hashString(joined),
            Store.DocTripleAdapter.hash(.{}, c),
        );
        try testing.expect(Store.DocTripleAdapter.eql(.{}, c, joined));

        try map.put(a, joined, @intCast(i));
    }

    // Stored by the joined form; found by the triple, with no allocation.
    for (cases, 0..) |c, i| {
        const got = map.getAdapted(c, Store.DocTripleAdapter{});
        try testing.expect(got != null);
        try testing.expectEqual(@as(u32, @intCast(i)), got.?);
    }

    // And a triple that differs only in where the boundary falls must MISS,
    // which is the whole reason the separator is a byte the grammar forbids.
    try testing.expect(map.getAdapted(
        Store.DocTriple{ .partition = "tenant-a", .collection = "patients", .doc = "p-2" },
        Store.DocTripleAdapter{},
    ) == null);
}

test "a prune re-bases a partly-acknowledged cursor instead of stranding it" {
    // THE REGRESSION THIS GUARDS
    //
    // Prune renumbers the survivors densely from 1, and the old code only
    // CLAMPED each device cursor to the new end — which, for a cursor already
    // at or below that end, changed nothing at all. Ten ops, a phone that has
    // acknowledged five, prune drops those five: survivors renumber 1..5, the
    // phone's cursor stays 5, it asks for `since > 5` and receives NOTHING.
    // The five writes it had never seen became permanently unreachable and its
    // document stayed at the old value for good — silent, and not a corner
    // case, because a partly-acknowledged device is the normal state of a
    // phone.
    const a = testing.allocator;
    var h = try Harness.create(a, "partial-prune");
    defer h.deinit();
    const dir = try h.sub("r");
    defer a.free(dir);
    var s = try Store.create(a, h.io, dir, "d", 1000, .{ .sync = .never });
    defer s.close();

    var i: usize = 0;
    while (i < 10) : (i += 1) {
        _ = try s.write(.set, "", "c", "d1", "f", .{ .int = @intCast(i) }, 2000 + i);
    }

    // The phone has seen the first five and said so. Nothing else is
    // registered, so the horizon is five and prune may drop ops 1..5.
    try s.ack(.{ .raw = 77 }, 5, "phone", 2000);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    // What it is owed, before anything is pruned.
    const owed = try s.log.collectSince(ar, 5, 100, .{});
    try testing.expectEqual(@as(usize, 5), owed.len);
    const owed_last = owed[owed.len - 1].value.int;

    const r = try s.compact(.{ .prune = true, .keep_ms = 0, .now_ms = 9001 });
    try testing.expect(r.after_ops < r.before_ops);

    // Re-based, not clamped: it had seen none of the SURVIVORS, so its cursor
    // is 0 rather than the 5 a clamp would have left it at.
    const acked = s.deviceRecord(.{ .raw = 77 }).?.acked;
    try testing.expectEqual(@as(u64, 0), acked);

    // And the ops it is owed are still reachable — same count, same final
    // value, so it converges on the same document rather than stalling at the
    // value it had.
    const still_owed = try s.log.collectSince(ar, acked, 100, .{});
    try testing.expectEqual(@as(usize, 5), still_owed.len);
    try testing.expectEqual(owed_last, still_owed[still_owed.len - 1].value.int);

    // A device that had acknowledged EVERYTHING still re-bases to the end, so
    // the fix does not turn a caught-up device into one that re-receives the
    // whole log.
    try s.ack(.{ .raw = 78 }, s.log.lastSeq(), "caught-up", 9002);
    const r2 = try s.compact(.{ .prune = true, .keep_ms = 0, .now_ms = 9003 });
    _ = r2;
    const caught = s.deviceRecord(.{ .raw = 78 }).?.acked;
    try testing.expectEqual(s.log.lastSeq(), caught);
    try testing.expectEqual(@as(usize, 0), (try s.log.collectSince(ar, caught, 100, .{})).len);
}
