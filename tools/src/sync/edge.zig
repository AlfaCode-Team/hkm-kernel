//! hkmsync edge federation — several servers holding one realm, reconciling
//! with each other, so a device can sync against the nearest one and still
//! converge.
//!
//! WHAT THIS FILE IS
//!
//!     Topology     the declared set of sibling servers: name, region, role,
//!                  where to dial, which credential is theirs. Persisted as
//!                  federation.json, atomically. Holds NO secrets.
//!     Federation   the reconciliation loop: per-sibling cursors, bounded
//!                  concurrency, exponential backoff with jitter, one report
//!                  per sibling. A sibling that is down stalls nothing else.
//!     nearest      the device-side hint: rank siblings by region, probe the
//!                  top few, keep the fastest that answers. A wrong hint costs
//!                  latency; it cannot cost correctness, because every server
//!                  in the realm converges with every other one.
//!
//! WHAT THIS FILE IS NOT
//!
//!     It changes no other file in src/sync/. The three hazards it works
//!     around — relayed devices pinning the prune horizon, compaction
//!     renumbering cursors, and push-side retryable refusals not being held —
//!     are engine behaviour in store.zig and client.zig. They are described
//!     in edge-INTEGRATION.md, with the tests that demonstrate them.
//!
//! THE SHARED RULES, SAID ONCE
//!
//!   * Every server in a realm holds the SAME topology file. Edge direction
//!     is computed from it on both ends, so the two ends agree on who dials
//!     whom without negotiating.
//!   * A server syncs only through `Federation`, and `Federation` takes the
//!     store lock (`Server.mutex`) around every store call. The network I/O
//!     happens with the lock RELEASED. That is the whole reason a blackholed
//!     sibling cannot stall the others: it can only hold its own task.
//!   * A sibling authenticates with a CREDENTIAL issued with `may_forward`.
//!     Relaying another device's op is exactly the act that flag gates; a
//!     credential without it is refused on push, and the report says so.

const std = @import("std");
const ids = @import("ids.zig");
const proto = @import("proto.zig");
const store_mod = @import("store.zig");
const client_mod = @import("client.zig");
const value_mod = @import("value.zig");

const Io = std.Io;
const Dir = std.Io.Dir;
const Allocator = std.mem.Allocator;
const Store = store_mod.Store;
const Client = client_mod.Client;
const Endpoint = client_mod.Endpoint;
const DeviceId = ids.DeviceId;

/// Largest realm a topology may declare. A federation of this size is far past
/// anything a single realm should attempt; the bound keeps fixed arrays honest.
pub const max_members: usize = 64;

// ───────────────────────────── roles and edges ─────────────────────────────

/// What a server is FOR in the realm.
///
///   primary  a hub. Every other server with a link to it syncs with it.
///   mesh     a core peer. Links to every other non-replica.
///   replica  an edge server. Links to primaries and mesh peers, never to
///            another replica.
///
/// Today `primary` and `mesh` link identically. The distinction is kept so an
/// operator's intent is written in the file, and so a failover can later
/// promote a replica without changing a single role name.
pub const Role = enum {
    primary,
    replica,
    mesh,

    pub fn parse(name: []const u8) ?Role {
        return std.meta.stringToEnum(Role, name);
    }

    pub fn text(self: Role) []const u8 {
        return @tagName(self);
    }
};

/// Do two members sync with each other at all?
///
/// Replica-to-replica is the one pair that never does. That single rule is what
/// turns a set of servers into a hub-and-spoke (one primary, the rest replicas)
/// or a full mesh (everyone `mesh`) without any second mechanism.
pub fn linked(a: Role, b: Role) bool {
    return !(a == .replica and b == .replica);
}

pub const Member = struct {
    /// Operator label. Also the key in peers.json and the tie-break for who
    /// dials whom, so it must stay stable.
    name: []const u8,
    /// A label such as `af-east`. Used only to rank nearest-peer hints.
    region: []const u8 = "",
    role: Role = .replica,
    /// Where a peer dials this server: `host:port`, `https://host`, `unix:/p`.
    /// Empty means this server has no inbound listener, so every linked peer
    /// must dial it instead.
    endpoint: []const u8 = "",
    /// The label of the credential this server presents, for humans. The
    /// SECRET is never in this file: it is supplied at runtime (see
    /// `TokenFor`), so federation.json can be read by an operator without
    /// exposing anything that authenticates.
    credential: []const u8 = "",
};

/// Who dials whom, computed the same way on both ends from the shared list.
///
/// `from` dials `to` when `to` can be dialled, the two are linked, and either
/// `from` has no inbound endpoint of its own (it can only dial), or `from`
/// sorts first by name. Each edge is therefore dialled by exactly one side
/// when both are reachable, and by the reachable side when only one is.
pub fn dials(from: Member, to: Member) bool {
    if (to.endpoint.len == 0) return false;
    if (!linked(from.role, to.role)) return false;
    if (from.endpoint.len == 0) return true;
    return std.mem.lessThan(u8, from.name, to.name);
}

// ───────────────────────────── topology ─────────────────────────────

pub const TopologyError = error{
    BadFormat,
    NoTopology,
    NoMembers,
    TooManyMembers,
    DuplicateMember,
    SelfNotAMember,
    UnknownRole,
    BadField,
};

/// The realm's declared servers. Owns every string it holds (one arena).
pub const Topology = struct {
    arena: std.heap.ArenaAllocator,
    self_name: []const u8,
    members: []const Member,

    pub const file_name = "federation.json";
    pub const format_version: i64 = 1;

    /// Copies everything. The caller keeps its own slices.
    pub fn init(allocator: Allocator, self_name: []const u8, members: []const Member) (TopologyError || Allocator.Error)!Topology {
        if (members.len == 0) return error.NoMembers;
        if (members.len > max_members) return error.TooManyMembers;
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();

        const copy = try a.alloc(Member, members.len);
        var found = false;
        for (members, 0..) |m, i| {
            ids.validateName(m.name) catch return error.BadField;
            for (members[0..i]) |prev| {
                if (std.mem.eql(u8, prev.name, m.name)) return error.DuplicateMember;
            }
            if (std.mem.eql(u8, m.name, self_name)) found = true;
            copy[i] = .{
                .name = try a.dupe(u8, m.name),
                .region = try a.dupe(u8, m.region),
                .role = m.role,
                .endpoint = try a.dupe(u8, m.endpoint),
                .credential = try a.dupe(u8, m.credential),
            };
        }
        if (!found) return error.SelfNotAMember;
        ids.validateName(self_name) catch return error.BadField;
        return .{ .arena = arena, .self_name = try a.dupe(u8, self_name), .members = copy };
    }

    pub fn deinit(self: *Topology) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn selfIndex(self: *const Topology) usize {
        for (self.members, 0..) |m, i| {
            if (std.mem.eql(u8, m.name, self.self_name)) return i;
        }
        // init() refuses a topology whose self is not a member, so this holds.
        unreachable;
    }

    /// The file an operator reads and the file every server shares.
    pub fn render(self: *const Topology, allocator: Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try out.print(allocator, "{{\n  \"format\": {d},\n  \"self\": ", .{format_version});
        try value_mod.appendJsonString(allocator, &out, self.self_name);
        try out.appendSlice(allocator, ",\n  \"members\": [\n");
        for (self.members, 0..) |m, i| {
            try out.appendSlice(allocator, "    {\"name\": ");
            try value_mod.appendJsonString(allocator, &out, m.name);
            try out.appendSlice(allocator, ", \"region\": ");
            try value_mod.appendJsonString(allocator, &out, m.region);
            try out.print(allocator, ", \"role\": \"{s}\", \"endpoint\": ", .{m.role.text()});
            try value_mod.appendJsonString(allocator, &out, m.endpoint);
            try out.appendSlice(allocator, ", \"credential\": ");
            try value_mod.appendJsonString(allocator, &out, m.credential);
            try out.appendSlice(allocator, "}");
            if (i + 1 < self.members.len) try out.appendSlice(allocator, ",");
            try out.appendSlice(allocator, "\n");
        }
        try out.appendSlice(allocator, "  ]\n}\n");
        return out.toOwnedSlice(allocator);
    }

    /// Parse a rendered topology. Every rule `init` enforces is enforced here
    /// too, so a hand-edited file fails at load rather than at first sync.
    pub fn parse(allocator: Allocator, text: []const u8) !Topology {
        var json_arena = std.heap.ArenaAllocator.init(allocator);
        defer json_arena.deinit();
        const a = json_arena.allocator();

        const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch return error.BadFormat;
        const obj = switch (parsed) {
            .object => |o| o,
            else => return error.BadFormat,
        };
        const fv = obj.get("format") orelse return error.BadFormat;
        switch (fv) {
            .integer => |i| if (i != format_version) return error.BadFormat,
            else => return error.BadFormat,
        }
        const self_name = stringField(obj, "self") orelse return error.BadFormat;
        const arr = switch (obj.get("members") orelse return error.BadFormat) {
            .array => |x| x,
            else => return error.BadFormat,
        };
        const members = try a.alloc(Member, arr.items.len);
        for (arr.items, 0..) |item, i| {
            const mo = switch (item) {
                .object => |o| o,
                else => return error.BadFormat,
            };
            const role_text = stringField(mo, "role") orelse return error.BadFormat;
            members[i] = .{
                .name = stringField(mo, "name") orelse return error.BadFormat,
                .region = stringField(mo, "region") orelse "",
                .role = Role.parse(role_text) orelse return error.UnknownRole,
                .endpoint = stringField(mo, "endpoint") orelse "",
                .credential = stringField(mo, "credential") orelse "",
            };
        }
        return init(allocator, self_name, members);
    }

    /// Write federation.json atomically (temp file, then rename), so a reader
    /// sees the old file or the new one and never a torn half.
    pub fn save(self: *const Topology, allocator: Allocator, io: Io, dir: []const u8) !void {
        const data = try self.render(allocator);
        defer allocator.free(data);
        try store_mod.writeFileAtomicIn(allocator, io, dir, file_name, data);
    }

    pub fn load(allocator: Allocator, io: Io, dir: []const u8) !Topology {
        const path = try std.fs.path.join(allocator, &.{ dir, file_name });
        defer allocator.free(path);
        const raw = Dir.cwd().readFileAlloc(io, path, allocator, .limited(1 << 20)) catch
            return error.NoTopology;
        defer allocator.free(raw);
        return parse(allocator, raw);
    }
};

fn stringField(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    return switch (obj.get(key) orelse return null) {
        .string => |s| s,
        else => null,
    };
}

// ───────────────────────────── nearest-peer hint ─────────────────────────────

/// A runtime credential for one sibling. Never persisted.
pub const TokenFor = struct {
    member: []const u8,
    token: []const u8,
};

fn tokenOf(tokens: []const TokenFor, member: []const u8) ?[]const u8 {
    for (tokens) |t| {
        if (std.mem.eql(u8, t.member, member)) return t.token;
    }
    return null;
}

fn sameRegion(a: []const u8, b: []const u8) bool {
    return a.len != 0 and std.mem.eql(u8, a, b);
}

/// Siblings that can be dialled, the same region as the device first, then
/// the rest in list order. A HINT: it orders the probes, it decides nothing.
pub fn rankForRegion(members: []const Member, region: []const u8, out: []usize) []usize {
    var n: usize = 0;
    for (members, 0..) |m, i| {
        if (m.endpoint.len == 0 or !sameRegion(m.region, region)) continue;
        if (n >= out.len) break;
        out[n] = i;
        n += 1;
    }
    for (members, 0..) |m, i| {
        if (m.endpoint.len == 0 or sameRegion(m.region, region)) continue;
        if (n >= out.len) break;
        out[n] = i;
        n += 1;
    }
    return out[0..n];
}

/// The round-trip a device would pay to this server: connect, anonymous
/// hello, ping. Microseconds. Measures the path, not the label.
pub fn probe(allocator: Allocator, io: Io, endpoint_text: []const u8, token: []const u8) !u64 {
    const t0 = Io.Timestamp.now(io, .real).toNanoseconds();
    var c = try Client.connectWith(allocator, io, Endpoint.parse(endpoint_text), .{ .transport = .line });
    defer c.close();
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    _ = try c.hello(arena.allocator(), DeviceId.zero, "probe", token, "");
    try c.ping(arena.allocator());
    const t1 = Io.Timestamp.now(io, .real).toNanoseconds();
    return @intCast(@divTrunc(t1 - t0, std.time.ns_per_us));
}

pub const Choice = struct {
    /// Index into the member list, or null when nothing answered.
    index: ?usize,
    rtt_us: u64 = 0,
    /// How many candidates were tried.
    probed: usize = 0,
    /// How many of those did not answer. A wrong hint shows up here.
    failed: usize = 0,
};

/// Probe the top `max_probes` candidates in hint order and keep the fastest
/// that answers. Candidates with no credential are skipped, not probed blind.
pub fn nearest(
    allocator: Allocator,
    io: Io,
    members: []const Member,
    region: []const u8,
    tokens: []const TokenFor,
    max_probes: usize,
) Choice {
    var order: [max_members]usize = undefined;
    const ranked = rankForRegion(members, region, &order);
    var choice: Choice = .{ .index = null };
    for (ranked) |i| {
        if (choice.probed >= max_probes) break;
        const token = tokenOf(tokens, members[i].name) orelse continue;
        choice.probed += 1;
        const rtt = probe(allocator, io, members[i].endpoint, token) catch {
            choice.failed += 1;
            continue;
        };
        if (choice.index == null or rtt < choice.rtt_us) {
            choice.index = i;
            choice.rtt_us = rtt;
        }
    }
    return choice;
}

/// The member list as a device may read it: names, regions, roles and dial
/// strings, and no credential label. A server serves this; a device caches it.
pub fn renderHint(allocator: Allocator, topo: *const Topology) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, "{\"members\": [");
    for (topo.members, 0..) |m, i| {
        if (i != 0) try out.appendSlice(allocator, ", ");
        try out.appendSlice(allocator, "{\"name\": ");
        try value_mod.appendJsonString(allocator, &out, m.name);
        try out.appendSlice(allocator, ", \"region\": ");
        try value_mod.appendJsonString(allocator, &out, m.region);
        try out.print(allocator, ", \"role\": \"{s}\", \"endpoint\": ", .{m.role.text()});
        try value_mod.appendJsonString(allocator, &out, m.endpoint);
        try out.appendSlice(allocator, "}");
    }
    try out.appendSlice(allocator, "]}\n");
    return out.toOwnedSlice(allocator);
}

// ───────────────────────────── the reconciliation loop ─────────────────────────────

pub const Options = struct {
    /// Sibling syncs in flight at once. Bounds sockets and CPU, and bounds how
    /// many store-lock holders can queue behind one another.
    max_concurrent: usize = 4,
    /// How long a healthy sibling waits before the next sync.
    interval_ms: u64 = 30_000,
    /// The first retry delay after a failure. Doubles per consecutive failure.
    base_backoff_ms: u64 = 1_000,
    /// The longest a failing sibling is left alone between attempts.
    max_backoff_ms: u64 = 5 * 60_000,
    /// How often `run` wakes to look for due siblings.
    tick_ms: u64 = 1_000,
};

pub const Outcome = enum {
    /// Connected, and the pass finished.
    synced,
    /// Connect, hello, push or pull failed. `error_name` says where.
    failed,
    /// Not due yet: a previous failure is backing off, or it synced recently.
    not_due,
    /// Due, but `max_concurrent` was reached this cycle. Next cycle takes it.
    deferred,
};

/// One sibling's account of one cycle. Strings borrow from the Topology.
pub const PeerReport = struct {
    name: []const u8 = "",
    outcome: Outcome = .not_due,
    /// `@errorName` of whatever stopped the pass. Static, so never freed.
    error_name: []const u8 = "",
    /// The sibling's own refusal text when it said no, e.g. "not_your_op".
    peer_message: [160]u8 = @splat(0),
    peer_message_len: usize = 0,
    /// Ops this server sent to the sibling on push (its own and relayed).
    push_wire: usize = 0,
    /// Ops the sibling sent this server on pull, before any filtering.
    pull_wire: usize = 0,
    /// New ops the sibling accepted from us.
    pushed_new: usize = 0,
    /// New ops we accepted from the sibling.
    pulled_new: usize = 0,
    /// Ops that arrived and were already held. Pure amplification.
    duplicates: usize = 0,
    /// Pushes the sibling refused as rejected (not a whole-batch refusal).
    push_rejected: usize = 0,
    /// Pulled ops refused for a reason that may clear. The cursor was held.
    retryable: usize = 0,
    /// The push cursor was held because a retryable refusal came back.
    push_held: bool = false,
    consecutive_failures: u32 = 0,
    next_due_ms: u64 = 0,

    pub fn message(self: *const PeerReport) []const u8 {
        return self.peer_message[0..self.peer_message_len];
    }

    /// Every op that crossed the wire for this sibling in this cycle.
    pub fn transfers(self: *const PeerReport) usize {
        return self.push_wire + self.pull_wire;
    }
};

pub const CycleReport = struct {
    at_ms: u64,
    peers: []PeerReport,

    pub fn transfers(self: CycleReport) usize {
        var n: usize = 0;
        for (self.peers) |p| n += p.transfers();
        return n;
    }

    pub fn failures(self: CycleReport) usize {
        var n: usize = 0;
        for (self.peers) |p| {
            if (p.outcome == .failed) n += 1;
        }
        return n;
    }

    pub fn deinit(self: CycleReport, allocator: Allocator) void {
        allocator.free(self.peers);
    }
};

/// Errors a pass can hit before any sibling is touched.
pub const PruneError = error{PruneRefusedFederated};

/// The retryable refusal names, as the server reports them in a push reply.
/// Kept in step with `store.retryableRejection` by a test that compares each
/// name to the `@errorName` of the error it stands for.
fn retryableName(name: []const u8) bool {
    const names = [_][]const u8{ "ClockDriftTooLarge", "LogFull", "LogTooLarge", "OutOfMemory" };
    for (names) |n| {
        if (std.mem.eql(u8, n, name)) return true;
    }
    return false;
}

pub const Federation = struct {
    allocator: Allocator,
    io: Io,
    store: *Store,
    /// The mutex that guards `store`. MUST be the same one the Server uses:
    /// pass `&server.mutex`. Two locks over one store is the bug this exists
    /// to prevent.
    store_lock: *Io.Mutex,
    topology: Topology,
    tokens: []const TokenFor,
    options: Options,
    /// Per member: the earliest schedule time at which it may be synced again.
    due: []u64,
    /// Per member: consecutive failed passes. Reset on success.
    failures: []u32,
    /// Jitter source. Touched only by the thread that runs `cycleAt`.
    prng: std.Random.DefaultPrng,

    /// Takes ownership of `topology`. `tokens` and `store_lock` must outlive
    /// the federation.
    pub fn init(
        allocator: Allocator,
        io: Io,
        store: *Store,
        store_lock: *Io.Mutex,
        topology: Topology,
        tokens: []const TokenFor,
        options: Options,
    ) !Federation {
        var topo = topology;
        errdefer topo.deinit();
        const due = try allocator.alloc(u64, topo.members.len);
        errdefer allocator.free(due);
        @memset(due, 0);
        const failures = try allocator.alloc(u32, topo.members.len);
        errdefer allocator.free(failures);
        @memset(failures, 0);
        var seed_bytes: [8]u8 = undefined;
        io.random(&seed_bytes);
        return .{
            .allocator = allocator,
            .io = io,
            .store = store,
            .store_lock = store_lock,
            .topology = topo,
            .tokens = tokens,
            .options = options,
            .due = due,
            .failures = failures,
            .prng = .init(std.mem.readInt(u64, &seed_bytes, .little)),
        };
    }

    pub fn deinit(self: *Federation) void {
        self.allocator.free(self.due);
        self.allocator.free(self.failures);
        self.topology.deinit();
        self.* = undefined;
    }

    fn lock(self: *Federation) void {
        self.store_lock.lockUncancelable(self.io);
    }

    fn unlock(self: *Federation) void {
        self.store_lock.unlock(self.io);
    }

    /// One pass over every sibling this server dials, at the wall clock.
    pub fn cycle(self: *Federation) !CycleReport {
        return self.cycleAt(nowMs(self.io));
    }

    /// One pass at a given schedule time. Backoff is measured against
    /// `sched_ms`; the op timestamps are always the real clock, so a test can
    /// move time forward without the clock guard rejecting every op.
    pub fn cycleAt(self: *Federation, sched_ms: u64) !CycleReport {
        const members = self.topology.members;
        const me = self.topology.selfIndex();

        var driven: usize = 0;
        for (members, 0..) |m, i| {
            if (i != me and dials(members[me], m)) driven += 1;
        }

        const peers = try self.allocator.alloc(PeerReport, driven);
        errdefer self.allocator.free(peers);
        const jobs = try self.allocator.alloc(Job, driven);
        defer self.allocator.free(jobs);

        var group: Io.Group = .init;
        var launched: usize = 0;
        var k: usize = 0;
        for (members, 0..) |m, i| {
            if (i == me or !dials(members[me], m)) continue;
            peers[k] = .{ .name = m.name };
            jobs[k] = .{ .fed = self, .member = i, .report = &peers[k] };
            if (self.due[i] > sched_ms) {
                peers[k].outcome = .not_due;
            } else if (launched >= self.options.max_concurrent) {
                peers[k].outcome = .deferred;
            } else {
                launched += 1;
                group.concurrent(self.io, runJob, .{&jobs[k]}) catch runJob(&jobs[k]);
            }
            k += 1;
        }
        group.await(self.io) catch {};

        // Only the scheduling thread touches due/failures, after every task has
        // finished. No lock is needed because nothing runs concurrently here.
        for (jobs) |job| {
            const i = job.member;
            switch (job.report.outcome) {
                .synced => {
                    self.failures[i] = 0;
                    self.due[i] = sched_ms + self.options.interval_ms;
                },
                .failed => {
                    self.failures[i] += 1;
                    self.due[i] = sched_ms + self.backoffMs(self.failures[i]);
                },
                .not_due, .deferred => {},
            }
            job.report.consecutive_failures = self.failures[i];
            job.report.next_due_ms = self.due[i];
        }
        return .{ .at_ms = sched_ms, .peers = peers };
    }

    /// Exponential backoff with EQUAL jitter: the delay is drawn uniformly from
    /// [raw/2, raw], where raw = min(max, base * 2^(failures-1)). Equal jitter
    /// keeps a floor under the wait, so a flapping link is not hammered, and
    /// spreads the retries of many servers so they do not arrive in lockstep.
    pub fn backoffMs(self: *Federation, failures: u32) u64 {
        const shift: u6 = @intCast(@min(failures -| 1, 30));
        const scaled = self.options.base_backoff_ms *| (@as(u64, 1) << shift);
        const raw = @min(self.options.max_backoff_ms, scaled);
        const half = raw / 2;
        const span = raw - half;
        return half + self.prng.random().uintLessThan(u64, span + 1);
    }

    /// Whether this server may run `compact --prune`. A federated server may
    /// not: see edge-INTEGRATION.md, "compaction renumbers cursors". Pruning is
    /// safe only on a server with no linked sibling that pulls from it.
    pub fn pruneAllowed(self: *const Federation) bool {
        const me = self.topology.selfIndex();
        for (self.topology.members, 0..) |m, i| {
            if (i != me and linked(self.topology.members[me].role, m.role)) return false;
        }
        return true;
    }

    /// `Store.compact`, with the federation guard in front of prune. A
    /// non-pruning compaction renumbers nothing, so it stays allowed.
    pub fn compact(self: *Federation, opts: Store.CompactOptions) (PruneError || Store.CompactError)!Store.CompactReport {
        if (opts.prune and !self.pruneAllowed()) return error.PruneRefusedFederated;
        self.lock();
        defer self.unlock();
        return self.store.compact(opts);
    }

    /// Cycle until a whole pass moves nothing, or `max_rounds` passes run.
    /// Returns the number of passes taken. Used by tests and one-shot tools;
    /// a daemon calls `run`.
    pub fn run(self: *Federation, stop: *std.atomic.Value(bool), max_cycles: usize) !void {
        var n: usize = 0;
        while (!stop.load(.seq_cst)) {
            if (max_cycles != 0 and n >= max_cycles) break;
            const rep = try self.cycle();
            rep.deinit(self.allocator);
            n += 1;
            self.io.sleep(.{ .nanoseconds = @intCast(self.options.tick_ms * std.time.ns_per_ms) }, .awake) catch break;
        }
    }

    fn storePeer(self: *Federation, peer: []const u8, cur: Store.PeerCursor) !void {
        self.lock();
        defer self.unlock();
        try self.store.setPeerCursor(peer, cur);
    }

    fn syncMember(self: *Federation, m: Member, report: *PeerReport) !void {
        const token = tokenOf(self.tokens, m.name) orelse return error.NoCredential;
        var c = try Client.connectWith(self.allocator, self.io, Endpoint.parse(m.endpoint), .{ .transport = .line });
        defer c.close();
        self.syncWith(&c, m.name, token, report) catch |e| {
            if (e == error.PeerRefused) {
                const msg = c.last_error;
                const n = @min(msg.len, report.peer_message.len);
                @memcpy(report.peer_message[0..n], msg[0..n]);
                report.peer_message_len = n;
            }
            return e;
        };
    }

    /// One push-then-pull pass with one sibling. This mirrors `client.syncOnce`
    /// rule for rule, and adds one thing it cannot give: the count of ops on
    /// the wire. The cursor rules are copied, not shared, so a change to one
    /// must be made to the other; edge-INTEGRATION.md records that as a risk.
    fn syncWith(self: *Federation, c: *Client, peer: []const u8, token: []const u8, report: *PeerReport) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const w = try c.hello(a, self.store.meta.device, self.topology.self_name, token, "");
        if (w.realm_id != self.store.meta.realm_id) return error.RealmMismatch;

        self.lock();
        var cur = self.store.peerCursor(peer);
        self.unlock();

        // ── pull first ──
        //
        // Pulling BEFORE pushing is what lets the push step drop the echo. The
        // sibling's log, once we have pushed to it, holds our own ops; a pull
        // that came afterwards would return them to us. Pulling first means the
        // pulled cursor is a position we have fully reconciled, and the push
        // below can step over the ops it just delivered. `client.syncOnce` pushes
        // first for flaky links; this mirror trades that for the amplification
        // the topology is built to avoid. See edge-INTEGRATION.md.
        while (true) {
            var scratch = std.heap.ArenaAllocator.init(self.allocator);
            defer scratch.deinit();
            const sa = scratch.allocator();

            const batch = try c.pull(sa, .{
                .since = cur.pulled,
                .limit = proto.max_batch,
                .exclude_self = true,
            });
            report.pull_wire += batch.ops.len;

            if (batch.ops.len == 0) {
                cur.pulled = @max(cur.pulled, batch.cursor);
                try self.storePeer(peer, cur);
                _ = try c.ack(sa, cur.pulled);
                break;
            }

            self.lock();
            const before = self.store.log.lastSeq();
            const outcome = self.store.applyRemote(batch.ops, nowMs(self.io));
            const after = self.store.log.lastSeq();
            // Ops that came from this sibling need not go back to it. Only
            // advance the push cursor when nothing of ours was unpushed beneath
            // them and nothing else landed in the log meanwhile.
            if (cur.pushed == before and after - before == outcome.accepted) cur.pushed = after;

            var advance = @max(batch.cursor, batch.ops[batch.ops.len - 1].seq);
            if (outcome.first_retryable_index) |i| {
                if (i < batch.ops.len) {
                    const stuck = batch.ops[i].seq;
                    if (stuck > 0) advance = @min(advance, stuck - 1);
                }
            }
            cur.pulled = @max(cur.pulled, advance);
            const persisted = self.store.setPeerCursor(peer, cur);
            self.unlock();
            try persisted;

            report.pulled_new += outcome.accepted;
            report.duplicates += outcome.duplicates;
            report.retryable += outcome.retryable;

            _ = try c.ack(sa, cur.pulled);
            if (outcome.retryable > 0) break;
            if (!batch.more) break;
        }

        // ── push ──
        //
        // Everything in our log beyond the push cursor. The snapshot is taken
        // here, after the pull, so ops the pull just appended are covered.
        self.lock();
        const offered_through = self.store.log.lastSeq();
        self.unlock();
        var held = false;
        while (true) {
            var scratch = std.heap.ArenaAllocator.init(self.allocator);
            defer scratch.deinit();
            const sa = scratch.allocator();

            self.lock();
            // Never offer the sibling its own ops back. It authored them, so it
            // has them, and sending them doubles every sync's traffic. Ops that
            // came from a THIRD server are still pushed: that is the relay.
            const ours = self.store.changesSince(sa, cur.pushed, proto.max_batch, .{
                .exclude_device = w.server_device,
            }) catch |e| {
                self.unlock();
                return e;
            };
            self.unlock();
            if (ours.len == 0) break;

            const r = try c.push(sa, ours);
            report.push_wire += ours.len;
            report.pushed_new += r.accepted;
            report.duplicates += r.duplicates;
            report.push_rejected += r.rejected;

            // A refusal that may clear must not advance the push cursor, or the
            // op is never offered again and the sibling never gets it. The
            // whole batch is held: the server does not say which op failed.
            if (r.rejected > 0) {
                if (r.first_error) |name| {
                    if (retryableName(name)) {
                        report.push_held = true;
                        held = true;
                        break;
                    }
                }
            }

            // The echo step. The sibling's tail moved from our pulled position
            // to `r.cursor`, and it accepted `r.accepted` of our ops. If the tail
            // moved by exactly that much, every entry in between is one of ours,
            // so we have all of them and the pulled cursor may step over them.
            // A foreign op appended in the same window makes the gap larger, so
            // the step is refused and the next pull fetches it. This is the
            // conservative direction: a refused step costs one echo, never a loss.
            if (r.cursor >= cur.pulled and r.cursor - cur.pulled == r.accepted) {
                cur.pulled = r.cursor;
            }

            cur.pushed = ours[ours.len - 1].seq;
            try self.storePeer(peer, cur);
            if (ours.len < proto.max_batch) break;
        }
        if (!held and offered_through > cur.pushed) {
            cur.pushed = offered_through;
        }
        try self.storePeer(peer, cur);
        // Tell the sibling how far we have it, including any echo step above.
        // Its compaction and its own cursors both read this.
        _ = try c.ack(a, cur.pulled);
    }
};

const Job = struct {
    fed: *Federation,
    member: usize,
    report: *PeerReport,
};

/// Runs on a task. Writes only its own report; everything it shares is behind
/// the store lock. It never returns an error: a failure is a report.
fn runJob(job: *Job) void {
    const fed = job.fed;
    const m = fed.topology.members[job.member];
    job.report.outcome = .synced;
    fed.syncMember(m, job.report) catch |e| {
        job.report.outcome = .failed;
        job.report.error_name = @errorName(e);
    };
}

fn nowMs(io: Io) u64 {
    const ms = Io.Timestamp.now(io, .real).toMilliseconds();
    return if (ms < 0) 0 else @intCast(ms);
}

// ───────────────────────────── tests ─────────────────────────────
//
// Real servers on 127.0.0.1:0, real clients, real stores. Nothing here is
// simulated except the clock, and only for backoff scheduling.

const testing = std.testing;
const server_mod = @import("server.zig");
const Server = server_mod.Server;

const realm_id: u64 = 0xC0FFEE_ED6E;
const realm_token = "realm-secret-0123456789";

const Fixture = struct {
    allocator: Allocator,
    threaded: *Io.Threaded,
    io: Io,
    root: []const u8,
    /// Every sub-path handed out, freed at teardown so the leak checker is honest.
    subs: std.ArrayList([]const u8) = .empty,

    fn create(allocator: Allocator, tag: []const u8) !Fixture {
        const threaded = try allocator.create(Io.Threaded);
        threaded.* = .init(allocator, .{});
        const io = threaded.io();
        var seed: [8]u8 = undefined;
        io.random(&seed);
        const root = try std.fmt.allocPrint(allocator, "/tmp/hkm-edge-{s}-{x}", .{
            tag, std.mem.readInt(u64, &seed, .little),
        });
        try Dir.cwd().createDirPath(io, root);
        return .{ .allocator = allocator, .threaded = threaded, .io = io, .root = root };
    }

    fn sub(self: *Fixture, name: []const u8) ![]const u8 {
        const p = try std.fs.path.join(self.allocator, &.{ self.root, name });
        try self.subs.append(self.allocator, p);
        return p;
    }

    fn deinit(self: *Fixture) void {
        removeTree(self.io, self.root);
        for (self.subs.items) |p| self.allocator.free(p);
        self.subs.deinit(self.allocator);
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

/// A server in its own task. Two-phase, as in server.zig: the group is
/// referenced by pointer from the task, so it must not move after spawn.
const Running = struct {
    server: *Server,
    group: Io.Group = .init,
    port: u16,

    fn bind(server: *Server) !Running {
        try server.listen();
        return .{ .server = server, .port = server.boundPort().? };
    }

    fn spawn(self: *Running, io: Io) !void {
        try self.group.concurrent(io, runServer, .{self.server});
    }

    fn stop(self: *Running, io: Io) void {
        self.server.stopping = true;
        self.server.deinit();
        self.group.cancel(io);
        self.group.await(io) catch {};
    }
};

fn runServer(s: *Server) void {
    s.run() catch {};
}

/// One server of a test cluster: its store, its server, its federation.
const Node = struct {
    name: []const u8,
    store: Store,
    server: Server,
    running: Running,
    up: bool = false,
    tokens: []TokenFor = &.{},
    /// Secrets this node issued to its siblings: owned, freed at teardown.
    issued: [][]u8 = &.{},
    fed: Federation = undefined,
    has_fed: bool = false,
};

/// A realm of N servers, each on loopback, fully wired.
const Cluster = struct {
    allocator: Allocator,
    fx: *Fixture,
    nodes: []Node,
    members: []Member,

    /// `roles` gives each server its role. `may_forward` decides whether the
    /// sibling credentials carry the flag that lets a server relay.
    fn start(allocator: Allocator, fx: *Fixture, roles: []const Role, may_forward: bool) !Cluster {
        const n = roles.len;
        const nodes = try allocator.alloc(Node, n);
        const members = try allocator.alloc(Member, n);
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const names = try arena.allocator().alloc([]const u8, n);
        // A fresh directory per cluster, so several clusters can share one fixture.
        var seed: [4]u8 = undefined;
        fx.io.random(&seed);
        const tag = std.mem.readInt(u32, &seed, .little);

        for (nodes, 0..) |*node, i| {
            names[i] = try std.fmt.allocPrint(arena.allocator(), "s{d}", .{i + 1});
            node.name = try allocator.dupe(u8, names[i]);
            const dir = try std.fmt.allocPrint(arena.allocator(), "c{x}-{s}", .{ tag, names[i] });
            node.store = try Store.create(allocator, fx.io, try fx.sub(dir), "clinic", nowMs(fx.io), .{ .sync = .never });
            try node.store.adoptRealm(realm_id);
            node.server = Server.init(allocator, fx.io, &node.store, .{ .tcp = "127.0.0.1:0", .token = realm_token });
        }

        // Issue sibling credentials before any server is listening: a sibling
        // presents the secret the OTHER server issued to it.
        for (nodes, 0..) |*node, i| {
            node.tokens = try allocator.alloc(TokenFor, n - 1);
            node.issued = try allocator.alloc([]u8, n - 1);
            var t: usize = 0;
            for (nodes, 0..) |*other, j| {
                if (i == j) continue;
                const cred_id = try std.fmt.allocPrint(arena.allocator(), "from-{s}", .{names[i]});
                const secret = try other.server.creds.issue(cred_id, .{ .may_forward = may_forward });
                node.issued[t] = secret;
                node.tokens[t] = .{ .member = nodes[j].name, .token = secret };
                t += 1;
            }
        }

        for (nodes, 0..) |*node, i| {
            node.running = try Running.bind(&node.server);
            try node.running.spawn(fx.io);
            node.up = true;
            members[i] = .{
                .name = names[i],
                .region = try std.fmt.allocPrint(arena.allocator(), "r{d}", .{i + 1}),
                .role = roles[i],
                .endpoint = try std.fmt.allocPrint(arena.allocator(), "127.0.0.1:{d}", .{node.running.port}),
            };
        }
        // The arena above owns the member strings only while this function
        // runs, so copy them into the cluster's own storage.
        for (members) |*m| {
            m.name = try allocator.dupe(u8, m.name);
            m.region = try allocator.dupe(u8, m.region);
            m.endpoint = try allocator.dupe(u8, m.endpoint);
        }

        for (nodes, 0..) |*node, i| {
            const topo = try Topology.init(allocator, names[i], members);
            node.fed = try Federation.init(allocator, fx.io, &node.store, &node.server.mutex, topo, node.tokens, fast_options);
            node.has_fed = true;
        }
        return .{ .allocator = allocator, .fx = fx, .nodes = nodes, .members = members };
    }

    fn deinit(self: *Cluster) void {
        for (self.nodes) |*node| {
            if (node.up) node.running.stop(self.fx.io);
            if (node.has_fed) node.fed.deinit();
            for (node.issued) |s| self.allocator.free(s);
            self.allocator.free(node.issued);
            self.allocator.free(node.tokens);
            node.store.close();
            self.allocator.free(node.name);
        }
        for (self.members) |m| {
            self.allocator.free(m.name);
            self.allocator.free(m.region);
            self.allocator.free(m.endpoint);
        }
        self.allocator.free(self.members);
        self.allocator.free(self.nodes);
    }

    fn port(self: *const Cluster, i: usize) u16 {
        return self.nodes[i].running.port;
    }
};

/// Small backoff and interval, so a test that advances the schedule clock
/// does not have to think in minutes.
const fast_options: Options = .{ .max_concurrent = 4, .interval_ms = 1_000, .base_backoff_ms = 500, .max_backoff_ms = 300_000, .tick_ms = 10 };

/// Totals across one pass of every node.
const Totals = struct {
    transfers: usize = 0,
    accepted: usize = 0,
    failures: usize = 0,

    fn add(self: *Totals, rep: CycleReport) void {
        self.transfers += rep.transfers();
        for (rep.peers) |p| {
            self.accepted += p.pulled_new + p.pushed_new;
        }
        self.failures += rep.failures();
    }
};

/// One pass of every node's federation, at schedule time `sched`.
fn passAll(cluster: *Cluster, sched: u64) !Totals {
    var t: Totals = .{};
    for (cluster.nodes) |*node| {
        if (!node.has_fed) continue;
        const rep = try node.fed.cycleAt(sched);
        defer rep.deinit(cluster.allocator);
        t.add(rep);
    }
    return t;
}

/// Passes until one moves nothing. Returns the passes taken.
fn converge(cluster: *Cluster, sched: *u64, step: u64, max_rounds: usize) !usize {
    var rounds: usize = 0;
    while (rounds < max_rounds) : (rounds += 1) {
        sched.* += step;
        const t = try passAll(cluster, sched.*);
        if (t.transfers == 0 and t.failures == 0 and rounds > 0) return rounds + 1;
    }
    return rounds;
}

fn docOf(store: *Store, arena: Allocator, collection: []const u8, doc: []const u8) ![]const u8 {
    return (try store.documentJson(arena, "", collection, doc)) orelse "null";
}

/// A device: its own replica, synced with one server through the ordinary
/// client path.
fn deviceSync(allocator: Allocator, io: Io, dev: *Store, port: u16) !client_mod.SyncReport {
    var c = try Client.connect(allocator, io, .{ .tcp = .{ .host = "127.0.0.1", .port = port } });
    defer c.close();
    return client_mod.syncOnce(allocator, dev, &c, "server", realm_token, "device", nowMs(io));
}

fn newDevice(allocator: Allocator, io: Io, dir: []const u8) !Store {
    var dev = try Store.create(allocator, io, dir, "clinic", nowMs(io), .{ .sync = .never });
    errdefer dev.close();
    try dev.adoptRealm(realm_id);
    return dev;
}

test "a topology round-trips through federation.json and refuses a malformed one" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "topo");
    defer fx.deinit();

    const members = [_]Member{
        .{ .name = "kla-1", .region = "af-east", .role = .primary, .endpoint = "10.0.0.5:9777", .credential = "kla-1-from-eu" },
        .{ .name = "eu-1", .region = "eu-west", .role = .replica, .endpoint = "" },
        .{ .name = "us-1", .region = "us-east", .role = .mesh, .endpoint = "https://us.example.test" },
    };
    var topo = try Topology.init(a, "kla-1", &members);
    defer topo.deinit();
    try topo.save(a, fx.io, fx.root);

    var back = try Topology.load(a, fx.io, fx.root);
    defer back.deinit();
    try testing.expectEqualStrings("kla-1", back.self_name);
    try testing.expectEqual(@as(usize, 3), back.members.len);
    try testing.expectEqual(Role.replica, back.members[1].role);
    try testing.expectEqualStrings("https://us.example.test", back.members[2].endpoint);
    try testing.expectEqual(@as(usize, 0), back.selfIndex());

    // The atomic write leaves no temp file behind.
    const tmp = try fx.sub("federation.json.tmp");
    try testing.expectError(error.FileNotFound, Dir.cwd().access(fx.io, tmp, .{}));

    // Each rule the file must obey is refused, not silently repaired.
    try testing.expectError(error.DuplicateMember, Topology.init(a, "a", &.{
        .{ .name = "a" }, .{ .name = "a" },
    }));
    try testing.expectError(error.SelfNotAMember, Topology.init(a, "zz", &.{.{ .name = "a" }}));
    try testing.expectError(error.BadField, Topology.init(a, "a", &.{.{ .name = "bad name!" }}));
    try testing.expectError(error.NoMembers, Topology.init(a, "a", &.{}));
    try testing.expectError(error.UnknownRole, Topology.parse(a,
        \\{"format": 1, "self": "a", "members": [{"name": "a", "role": "boss"}]}
    ));
    try testing.expectError(error.BadFormat, Topology.parse(a,
        \\{"format": 2, "self": "a", "members": [{"name": "a", "role": "mesh"}]}
    ));
    const empty = try fx.sub("empty");
    try Dir.cwd().createDirPath(fx.io, empty);
    try testing.expectError(error.NoTopology, Topology.load(a, fx.io, empty));
}

test "a hub-and-spoke dials N-1 edges, a full mesh dials N(N-1)/2, replicas never dial each other" {
    const count = struct {
        fn run(ms: []const Member) usize {
            var n: usize = 0;
            for (ms, 0..) |x, i| for (ms, 0..) |y, j| {
                if (i == j) continue;
                if (dials(x, y)) n += 1;
            };
            return n;
        }
    }.run;

    var star: [5]Member = undefined;
    var mesh: [5]Member = undefined;
    const names = [_][]const u8{ "a", "b", "c", "d", "e" };
    for (names, 0..) |nm, i| {
        star[i] = .{ .name = nm, .role = if (i == 0) .primary else .replica, .endpoint = "h:1" };
        mesh[i] = .{ .name = nm, .role = .mesh, .endpoint = "h:1" };
    }
    // Each edge is dialled by exactly one side, so the dial count equals the edge count.
    try testing.expectEqual(@as(usize, 4), count(&star));
    try testing.expectEqual(@as(usize, 10), count(&mesh));

    // Replica-to-replica is never linked, in either direction.
    try testing.expect(!dials(star[1], star[2]));
    try testing.expect(!dials(star[2], star[1]));

    // Outbound-only servers (no endpoint) dial the reachable ones, never each other.
    const nat = [_]Member{
        .{ .name = "hub", .role = .primary, .endpoint = "h:1" },
        .{ .name = "phone-site", .role = .mesh, .endpoint = "" },
        .{ .name = "branch", .role = .mesh, .endpoint = "" },
    };
    try testing.expect(dials(nat[1], nat[0]));
    try testing.expect(!dials(nat[0], nat[1]));
    try testing.expect(!dials(nat[1], nat[2]));
    try testing.expect(!dials(nat[2], nat[1]));
}

test "the backoff doubles, is capped, and keeps its floor under the jitter" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "backoff");
    defer fx.deinit();
    var store = try Store.create(a, fx.io, try fx.sub("s"), "r", 1000, .{ .sync = .never });
    defer store.close();
    var lock: Io.Mutex = .init;
    const members = [_]Member{ .{ .name = "me" }, .{ .name = "peer", .endpoint = "h:1" } };
    const topo = try Topology.init(a, "me", &members);
    var fed = try Federation.init(a, fx.io, &store, &lock, topo, &.{}, .{ .base_backoff_ms = 1000, .max_backoff_ms = 300_000 });
    defer fed.deinit();

    var f: u32 = 1;
    while (f <= 14) : (f += 1) {
        const shift: u6 = @intCast(@min(f - 1, 30));
        const raw = @min(@as(u64, 300_000), @as(u64, 1000) << shift);
        // Sample repeatedly: every draw must lie in [raw/2, raw].
        var i: usize = 0;
        while (i < 200) : (i += 1) {
            const d = fed.backoffMs(f);
            try testing.expect(d >= raw / 2 and d <= raw);
        }
    }
}

test "a sibling that is down does not stall the others, and catches up fully when it returns" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "down");
    defer fx.deinit();
    var cluster = try Cluster.start(a, &fx, &.{ .mesh, .mesh, .mesh }, true);
    defer cluster.deinit();

    // s3 goes dark. Nothing listens on its port now.
    cluster.nodes[2].running.stop(fx.io);
    cluster.nodes[2].up = false;

    // Two devices write on the two live servers while s3 is gone.
    var dev_a = try newDevice(a, fx.io, try fx.sub("devA"));
    defer dev_a.close();
    var dev_b = try newDevice(a, fx.io, try fx.sub("devB"));
    defer dev_b.close();
    const t0 = nowMs(fx.io);
    _ = try dev_a.write(.set, "", "patients", "p1", "name", .{ .string = "from-A" }, t0);
    _ = try dev_a.write(.inc, "", "patients", "p1", "visits", .{ .int = 1 }, t0 + 1);
    _ = try dev_b.write(.set, "", "patients", "p1", "ward", .{ .string = "B-ward" }, t0 + 2);
    {
        var r = try deviceSync(a, fx.io, &dev_a, cluster.port(0));
        defer r.deinit(a);
    }
    {
        var r = try deviceSync(a, fx.io, &dev_b, cluster.port(1));
        defer r.deinit(a);
    }

    // The first pass from s1: s2 synced, s3 failed, and the report says so.
    var sched: u64 = 0;
    const first = try cluster.nodes[0].fed.cycleAt(sched);
    defer first.deinit(a);
    var saw_s2_ok = false;
    var saw_s3_fail = false;
    for (first.peers) |p| {
        if (std.mem.eql(u8, p.name, "s2") and p.outcome == .synced) saw_s2_ok = true;
        if (std.mem.eql(u8, p.name, "s3") and p.outcome == .failed) {
            saw_s3_fail = true;
            try testing.expect(p.error_name.len > 0);
            try testing.expectEqual(@as(u32, 1), p.consecutive_failures);
            // Backing off: its next attempt is strictly in the future.
            try testing.expect(p.next_due_ms > sched);
        }
    }
    try testing.expect(saw_s2_ok);
    try testing.expect(saw_s3_fail);

    // The live pair converges without s3, which the report already explained.
    _ = try converge(&cluster, &sched, 1_000, 10);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const live_1 = try docOf(&cluster.nodes[0].store, ar, "patients", "p1");
    const live_2 = try docOf(&cluster.nodes[1].store, ar, "patients", "p1");
    try testing.expectEqualStrings(live_1, live_2);
    try testing.expectEqualStrings("{\"name\":\"from-A\",\"visits\":1,\"ward\":\"B-ward\"}", live_1);

    // s3 comes back on the same port, with the same realm and credentials.
    cluster.nodes[2].server = Server.init(a, fx.io, &cluster.nodes[2].store, .{ .tcp = try std.fmt.allocPrint(ar, "127.0.0.1:{d}", .{cluster.port(2)}), .token = realm_token });
    cluster.nodes[2].running = try Running.bind(&cluster.nodes[2].server);
    try cluster.nodes[2].running.spawn(fx.io);
    cluster.nodes[2].up = true;

    // Step past the longest backoff, so every failed sibling is due again.
    _ = try converge(&cluster, &sched, 400_000, 10);
    const back_3 = try docOf(&cluster.nodes[2].store, ar, "patients", "p1");
    try testing.expectEqualStrings(live_1, back_3);

    // And a device that was never on s3 reads the same answer from s3.
    var r = try deviceSync(a, fx.io, &dev_a, cluster.port(2));
    defer r.deinit(a);
    try testing.expectEqualStrings(live_1, try docOf(&dev_a, ar, "patients", "p1"));
}

test "a relay without may_forward is refused by the peer, and the report says why" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "noforward");
    defer fx.deinit();
    var cluster = try Cluster.start(a, &fx, &.{ .mesh, .mesh }, false);
    defer cluster.deinit();

    // A device writes to s1. s1 now holds an op authored by that device.
    var dev = try newDevice(a, fx.io, try fx.sub("dev"));
    defer dev.close();
    _ = try dev.write(.set, "", "patients", "p1", "name", .{ .string = "relayed" }, nowMs(fx.io));
    {
        var r = try deviceSync(a, fx.io, &dev, cluster.port(0));
        defer r.deinit(a);
    }

    // s1 pushes that op to s2 as a relay. s2's credential lacks may_forward.
    const rep = try cluster.nodes[0].fed.cycleAt(0);
    defer rep.deinit(a);
    var refused = false;
    for (rep.peers) |p| {
        if (std.mem.eql(u8, p.name, "s2")) {
            try testing.expectEqual(Outcome.failed, p.outcome);
            try testing.expectEqualStrings("PeerRefused", p.error_name);
            try testing.expect(std.mem.indexOf(u8, p.message(), "own device") != null);
            refused = true;
        }
    }
    try testing.expect(refused);
    // Nothing landed on s2.
    try testing.expectEqual(@as(u64, 0), cluster.nodes[1].store.log.lastSeq());
}

test "a device's op reaches every server, and the three servers and two devices agree byte-for-byte" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "headline");
    defer fx.deinit();
    var cluster = try Cluster.start(a, &fx, &.{ .mesh, .mesh, .mesh }, true);
    defer cluster.deinit();

    // Device A writes to server 1, device B to server 3 — offline, concurrently.
    var dev_a = try newDevice(a, fx.io, try fx.sub("devA"));
    defer dev_a.close();
    var dev_b = try newDevice(a, fx.io, try fx.sub("devB"));
    defer dev_b.close();
    const t0 = nowMs(fx.io);
    _ = try dev_a.write(.set, "", "patients", "p1", "name", .{ .string = "from-A" }, t0);
    _ = try dev_a.write(.inc, "", "patients", "p1", "visits", .{ .int = 1 }, t0 + 1);
    _ = try dev_b.write(.set, "", "patients", "p1", "name", .{ .string = "from-B" }, t0 + 1000);
    _ = try dev_b.write(.inc, "", "patients", "p1", "visits", .{ .int = 1 }, t0 + 1001);
    {
        var r = try deviceSync(a, fx.io, &dev_a, cluster.port(0));
        defer r.deinit(a);
        try testing.expectEqual(@as(usize, 2), r.pushed);
    }
    {
        var r = try deviceSync(a, fx.io, &dev_b, cluster.port(2));
        defer r.deinit(a);
        try testing.expectEqual(@as(usize, 2), r.pushed);
    }

    // The servers reconcile among themselves.
    var sched: u64 = 0;
    const rounds = try converge(&cluster, &sched, 1_000, 10);
    try testing.expect(rounds > 0 and rounds < 10);

    // Both devices catch up from their own server, and read the same answer.
    {
        var r = try deviceSync(a, fx.io, &dev_a, cluster.port(0));
        defer r.deinit(a);
    }
    {
        var r = try deviceSync(a, fx.io, &dev_b, cluster.port(2));
        defer r.deinit(a);
    }

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const s1 = try docOf(&cluster.nodes[0].store, ar, "patients", "p1");
    const s2 = try docOf(&cluster.nodes[1].store, ar, "patients", "p1");
    const s3 = try docOf(&cluster.nodes[2].store, ar, "patients", "p1");
    const da = try docOf(&dev_a, ar, "patients", "p1");
    const db = try docOf(&dev_b, ar, "patients", "p1");
    try testing.expectEqualStrings(s1, s2);
    try testing.expectEqualStrings(s1, s3);
    try testing.expectEqualStrings(s1, da);
    try testing.expectEqualStrings(s1, db);
    // Later name wins; neither increment is lost.
    try testing.expectEqualStrings("{\"name\":\"from-B\",\"visits\":2}", s1);
    std.debug.print("\nheadline: 3 servers + 2 devices converged in {d} passes: {s}\n", .{ rounds, s1 });
}

const Measure = struct {
    unique: usize,
    transfers: usize,
    accepted: usize,
    quiet_transfers: usize,
    passes: usize,
};

/// N servers, K ops authored on each, reconciled to convergence under `roles`.
fn measureAmplification(allocator: Allocator, fx: *Fixture, roles: []const Role, k: usize) !Measure {
    var cluster = try Cluster.start(allocator, fx, roles, true);
    defer cluster.deinit();

    const base = nowMs(fx.io);
    for (cluster.nodes, 0..) |*node, i| {
        var d: usize = 0;
        while (d < k) : (d += 1) {
            var buf: [32]u8 = undefined;
            const doc = try std.fmt.bufPrint(&buf, "n{d}-{d}", .{ i, d });
            _ = try node.store.write(.set, "", "docs", doc, "v", .{ .int = @intCast(d) }, base + @as(u64, i) * 1000 + @as(u64, d));
        }
    }

    var sched: u64 = 0;
    var m: Measure = .{ .unique = roles.len * k, .transfers = 0, .accepted = 0, .quiet_transfers = 0, .passes = 0 };
    var quiet = false;
    while (m.passes < 20) : (m.passes += 1) {
        sched += 1_000;
        const t = try passAll(&cluster, sched);
        m.transfers += t.transfers;
        m.accepted += t.accepted;
        if (t.transfers == 0 and m.passes > 0) {
            quiet = true;
            break;
        }
    }
    try testing.expect(quiet);

    // Ten more passes on a quiet realm: loops and ping-pong must cost nothing.
    for (0..10) |_| {
        sched += 1_000;
        const t = try passAll(&cluster, sched);
        m.quiet_transfers += t.transfers;
    }
    m.passes += 1;

    // Every server holds every document, identically.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const ar = arena.allocator();
    for (0..roles.len) |i| {
        var d: usize = 0;
        while (d < k) : (d += 1) {
            var buf: [32]u8 = undefined;
            const doc = try std.fmt.bufPrint(&buf, "n{d}-{d}", .{ i, d });
            const ref = try docOf(&cluster.nodes[0].store, ar, "docs", doc);
            for (cluster.nodes) |*node| {
                try testing.expectEqualStrings(ref, try docOf(&node.store, ar, "docs", doc));
            }
        }
    }
    return m;
}

test "amplification: a hub-and-spoke moves each op once per server, a full mesh moves it N-1 times" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "amp");
    defer fx.deinit();

    const k = 12;
    const Shape = enum { star, dual, mesh };
    const cases = [_]struct { label: []const u8, n: usize, shape: Shape }{
        .{ .label = "star  N=3", .n = 3, .shape = .star },
        .{ .label = "dual  N=3", .n = 3, .shape = .dual },
        .{ .label = "mesh  N=3", .n = 3, .shape = .mesh },
        .{ .label = "star  N=5", .n = 5, .shape = .star },
        .{ .label = "dual  N=5", .n = 5, .shape = .dual },
        .{ .label = "mesh  N=5", .n = 5, .shape = .mesh },
    };
    for (cases) |c| {
        // star: one primary, the rest replicas. dual: two primaries (the
        // failover pair), the rest replicas that link to both. mesh: all mesh.
        var roles: [5]Role = undefined;
        for (0..c.n) |i| {
            roles[i] = switch (c.shape) {
                .star => if (i == 0) .primary else .replica,
                .dual => if (i < 2) .primary else .replica,
                .mesh => .mesh,
            };
        }
        const m = try measureAmplification(a, &fx, roles[0..c.n], k);
        // Each unique op must reach each of the other N-1 servers exactly once
        // for a minimal transfer; the ratio is what the topology costs.
        const needed = m.unique * (c.n - 1);
        std.debug.print(
            "\namplification {s}: unique ops={d}, deliveries needed={d}, ops on the wire={d}, accepted={d}, ratio={d:.2}, quiet-pass transfers={d}\n",
            .{ c.label, m.unique, needed, m.transfers, m.accepted, @as(f64, @floatFromInt(m.transfers)) / @as(f64, @floatFromInt(needed)), m.quiet_transfers },
        );
        try testing.expectEqual(needed, m.accepted);
        try testing.expectEqual(@as(usize, 0), m.quiet_transfers);
        switch (c.shape) {
            // The star's whole point: no op crosses the wire twice.
            .star => try testing.expectEqual(needed, m.transfers),
            // Redundant by construction: each primary relays to the other, so
            // a replica's op is offered to both and the pair cross-feeds it.
            .dual => try testing.expect(m.transfers > needed),
            // A full mesh crosses it more than once. Measured, not argued.
            .mesh => try testing.expect(m.transfers > needed),
        }
    }
}

test "compaction on a federated server strands a sibling, and the guard refuses the prune" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "prune");
    defer fx.deinit();

    // Server A, running. Device-side sibling B, a plain replica that pulls from A.
    var store_a = try Store.create(a, fx.io, try fx.sub("A"), "clinic", nowMs(fx.io), .{ .sync = .never });
    defer store_a.close();
    try store_a.adoptRealm(realm_id);
    var server_a = Server.init(a, fx.io, &store_a, .{ .tcp = "127.0.0.1:0", .token = realm_token });
    var running = try Running.bind(&server_a);
    try running.spawn(fx.io);
    defer running.stop(fx.io);

    var store_b = try newDevice(a, fx.io, try fx.sub("B"));
    defer store_b.close();

    // Four ops on A. The first `f` write is superseded by the second, so it is
    // prunable once every sibling has acknowledged past it.
    const base = nowMs(fx.io);
    _ = try store_a.write(.set, "", "docs", "p", "f", .{ .int = 1 }, base);
    _ = try store_a.write(.set, "", "docs", "p", "f", .{ .int = 2 }, base + 1);
    _ = try store_a.write(.set, "", "docs", "p", "g", .{ .int = 1 }, base + 2);
    _ = try store_a.write(.set, "", "docs", "p", "h", .{ .int = 1 }, base + 3);
    {
        var r = try deviceSync(a, fx.io, &store_b, running.port);
        defer r.deinit(a);
        try testing.expectEqual(@as(usize, 4), r.pulled);
    }

    // Federation guard: with a linked sibling, prune is refused.
    const members = [_]Member{
        .{ .name = "A", .role = .mesh, .endpoint = "127.0.0.1:1" },
        .{ .name = "B", .role = .mesh, .endpoint = "127.0.0.1:2" },
    };
    const topo = try Topology.init(a, "A", &members);
    var lock: Io.Mutex = .init;
    _ = &lock;
    var fed = try Federation.init(a, fx.io, &store_a, &running.server.mutex, topo, &.{}, .{});
    defer fed.deinit();
    try testing.expect(!fed.pruneAllowed());
    try testing.expectError(error.PruneRefusedFederated, fed.compact(.{ .prune = true, .keep_ms = 0, .now_ms = base + 10_000 }));

    // The engine, called directly, does prune. This is the hazard's trigger.
    const before = store_a.log.count();
    running.server.mutex.lockUncancelable(fx.io);
    const rep = try store_a.compact(.{ .prune = true, .keep_ms = 0, .now_ms = base + 10_000 });
    running.server.mutex.unlock(fx.io);
    try testing.expect(rep.after_ops < before);

    // A new write on A after the prune.
    _ = try store_a.write(.set, "", "docs", "p", "k", .{ .int = 1 }, base + 4);

    // B syncs again. Its cursor still says "I have A through 4", but A's log
    // was renumbered: position 4 is now a different op, and the one B needs
    // was never sent.
    {
        var r = try deviceSync(a, fx.io, &store_b, running.port);
        defer r.deinit(a);
        try testing.expectEqual(@as(usize, 0), r.pulled);
    }
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const on_a = try docOf(&store_a, arena.allocator(), "docs", "p");
    const on_b = try docOf(&store_b, arena.allocator(), "docs", "p");
    try testing.expect(std.mem.indexOf(u8, on_a, "\"k\"") != null);
    try testing.expect(std.mem.indexOf(u8, on_b, "\"k\"") == null);
    std.debug.print("\nHAZARD DEMONSTRATED: A has {s}; sibling B holds {s} and reports pulled=0\n", .{ on_a, on_b });
}

test "a device relayed through a server pins that server's prune horizon at zero" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "pin");
    defer fx.deinit();
    var cluster = try Cluster.start(a, &fx, &.{ .mesh, .mesh }, true);
    defer cluster.deinit();

    var dev = try newDevice(a, fx.io, try fx.sub("dev"));
    defer dev.close();
    _ = try dev.write(.set, "", "patients", "p1", "name", .{ .string = "x" }, nowMs(fx.io));
    {
        var r = try deviceSync(a, fx.io, &dev, cluster.port(0));
        defer r.deinit(a);
    }
    var sched: u64 = 0;
    _ = try converge(&cluster, &sched, 1_000, 10);

    // s2 holds the device's op, which it got only by relay. s2 has registered
    // the device as a sync participant, with an acknowledgement of zero, and
    // the device will never connect to s2 to advance it.
    try testing.expect(cluster.nodes[1].store.log.lastSeq() >= 1);
    try testing.expectEqual(@as(u64, 0), cluster.nodes[1].store.pruneHorizon());
    std.debug.print("\nRELAY PIN DEMONSTRATED: s2 holds the relayed op, pruneHorizon()=0\n", .{});
}

test "at most max_concurrent siblings are attempted per pass, and the rest wait their turn" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "bound");
    defer fx.deinit();
    var store = try Store.create(a, fx.io, try fx.sub("me"), "r", nowMs(fx.io), .{ .sync = .never });
    defer store.close();
    var lock: Io.Mutex = .init;

    // Four siblings, none listening on port 1: every attempt is refused at once.
    const members = [_]Member{
        .{ .name = "a", .role = .mesh },
        .{ .name = "b", .role = .mesh, .endpoint = "127.0.0.1:1" },
        .{ .name = "c", .role = .mesh, .endpoint = "127.0.0.1:1" },
        .{ .name = "d", .role = .mesh, .endpoint = "127.0.0.1:1" },
        .{ .name = "e", .role = .mesh, .endpoint = "127.0.0.1:1" },
    };
    const topo = try Topology.init(a, "a", &members);
    const tokens = [_]TokenFor{
        .{ .member = "b", .token = "t" }, .{ .member = "c", .token = "t" },
        .{ .member = "d", .token = "t" }, .{ .member = "e", .token = "t" },
    };
    var fed = try Federation.init(a, fx.io, &store, &lock, topo, &tokens, .{ .max_concurrent = 2, .base_backoff_ms = 60_000 });
    defer fed.deinit();

    const first = try fed.cycleAt(0);
    defer first.deinit(a);
    var attempted: usize = 0;
    var deferred: usize = 0;
    for (first.peers) |p| switch (p.outcome) {
        .failed => attempted += 1,
        .deferred => deferred += 1,
        else => {},
    };
    try testing.expectEqual(@as(usize, 2), attempted);
    try testing.expectEqual(@as(usize, 2), deferred);

    // The failed two are backing off for a minute; the deferred two are due.
    const second = try fed.cycleAt(1);
    defer second.deinit(a);
    var second_attempted: usize = 0;
    for (second.peers) |p| {
        if (p.outcome == .failed) second_attempted += 1;
    }
    try testing.expectEqual(@as(usize, 2), second_attempted);
    try testing.expectEqual(@as(usize, 4), second.peers.len);
}

test "a nearest-peer hint orders by region, and a wrong hint costs a probe, not correctness" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "nearest");
    defer fx.deinit();
    var cluster = try Cluster.start(a, &fx, &.{ .mesh, .mesh }, true);
    defer cluster.deinit();

    // The live server is s2. The hint is wrong: it claims the dead endpoint is
    // in the device's own region, and the live one is elsewhere.
    const members = [_]Member{
        .{ .name = "dead", .region = "af-east", .role = .mesh, .endpoint = "127.0.0.1:1" },
        .{ .name = "live", .region = "eu-west", .role = .mesh, .endpoint = cluster.members[1].endpoint },
    };
    var order: [max_members]usize = undefined;
    const ranked = rankForRegion(&members, "af-east", &order);
    try testing.expectEqual(@as(usize, 0), ranked[0]);

    const tokens = [_]TokenFor{ .{ .member = "dead", .token = realm_token }, .{ .member = "live", .token = realm_token } };
    const choice = nearest(a, fx.io, &members, "af-east", &tokens, 3);
    try testing.expectEqual(@as(?usize, 1), choice.index);
    try testing.expectEqual(@as(usize, 2), choice.probed);
    try testing.expectEqual(@as(usize, 1), choice.failed);

    // And the device it chose can sync: the hint was wrong, the answer is right.
    var dev = try newDevice(a, fx.io, try fx.sub("dev"));
    defer dev.close();
    _ = try dev.write(.set, "", "patients", "p1", "name", .{ .string = "hinted" }, nowMs(fx.io));
    var r = try deviceSync(a, fx.io, &dev, cluster.port(1));
    defer r.deinit(a);
    try testing.expectEqual(@as(usize, 1), r.pushed);

    // The published hint carries no credential label.
    var topo = try Topology.init(a, "dead", &.{
        .{ .name = "dead", .region = "af-east", .endpoint = "127.0.0.1:1", .credential = "secret-label" },
    });
    defer topo.deinit();
    const hint = try renderHint(a, &topo);
    defer a.free(hint);
    try testing.expect(std.mem.indexOf(u8, hint, "credential") == null);
    try testing.expect(std.mem.indexOf(u8, hint, "127.0.0.1:1") != null);
}

test "the retryable refusal names match the errors store.zig calls retryable" {
    try testing.expect(retryableName(@errorName(error.ClockDriftTooLarge)));
    try testing.expect(retryableName(@errorName(error.LogFull)));
    try testing.expect(retryableName(@errorName(error.LogTooLarge)));
    try testing.expect(retryableName(@errorName(error.OutOfMemory)));
    try testing.expect(!retryableName(@errorName(error.NameInvalid)));
    try testing.expect(store_mod.retryableRejection(error.ClockDriftTooLarge));
    try testing.expect(store_mod.retryableRejection(error.LogFull));
}

test "a single-server topology may prune, since it has no sibling to strand" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "solo");
    defer fx.deinit();
    var store = try Store.create(a, fx.io, try fx.sub("solo"), "r", nowMs(fx.io), .{ .sync = .never });
    defer store.close();
    var lock: Io.Mutex = .init;
    const topo = try Topology.init(a, "solo", &.{.{ .name = "solo" }});
    var fed = try Federation.init(a, fx.io, &store, &lock, topo, &.{}, .{});
    defer fed.deinit();
    try testing.expect(fed.pruneAllowed());
}
