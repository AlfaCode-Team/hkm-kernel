//! The sync server: one realm, served over TCP and/or a unix socket, speaking
//! the line protocol directly and the same protocol inside WebSocket frames.
//!
//! ONE PROCESS, ONE REALM
//! ----------------------
//! Deliberately. A realm is the unit of isolation — a tenant, a clinic, a
//! branch — and a process per realm means a crash, a compaction or a bad
//! client affects exactly one of them. Serving fifty realms from one process
//! would mean one lock, one memory ceiling and one failure domain for fifty
//! customers. `hkm sync serve` is cheap to run many times over; the kernel's
//! own `servers[]` surface exists to supervise exactly this shape.
//!
//! HOW LIVE UPDATES WORK
//! ---------------------
//! A long poll (`pull` with `wait_ms`), not a push channel. The connection
//! task reads a request, answers it, and reads the next — one direction at a
//! time, so there is no second writer task per connection, no fan-out registry
//! to keep in step with connection lifetimes, and no half-closed socket that
//! holds a subscription nobody is reading. A write bumps a generation counter;
//! waiting pulls notice within `poll_interval_ms` and answer immediately.
//!
//! The cost is honest: a change is delivered in up to one poll interval (50 ms
//! by default), not instantly. The benefit is that the whole concurrency story
//! is "one task per connection, one mutex around the store", which is small
//! enough to be read and trusted.

const std = @import("std");
const proto = @import("proto.zig");
const store_mod = @import("store.zig");
const log_mod = @import("log.zig");
const op_mod = @import("op.zig");
const ids = @import("ids.zig");
const ws = @import("ws.zig");
const http = @import("http.zig");
const scope_mod = @import("scope.zig");
const directory = @import("directory.zig");
const creds_mod = @import("creds.zig");

const Io = std.Io;
const net = std.Io.net;
const Store = store_mod.Store;
const DeviceId = ids.DeviceId;

pub const Level = enum { info, warn };
pub const LogFn = *const fn (Level, []const u8) void;

/// A token that grants ONE partition instead of the whole realm.
///
/// Scoping a document by partition stops two tenants' writes folding into each
/// other, but on its own it is not an access control: a client chooses the
/// partition it asks for, so "only ask for your own" is a convention, not a
/// boundary. Possession of a partition token is the boundary — it is the only
/// thing in the protocol a device cannot simply assert about itself.
///
/// A realm with no partition tokens behaves as before: the realm token grants
/// everything, which is the right default for a single-tenant realm and is
/// what `hkm sync clone` and server-to-server sync use.
pub const PartitionToken = struct {
    partition: []const u8,
    token: []const u8,
};

pub const Options = struct {
    /// Shared secret every client must present in `hello`.
    ///
    /// Empty means no token, and then a non-loopback TCP bind is REFUSED. An
    /// unauthenticated sync endpoint on a public interface is a database with
    /// write access and no password; refusing to start is the only honest
    /// response to being asked for one by accident.
    token: []const u8 = "",
    /// `host:port`, or null for no TCP listener.
    tcp: ?[]const u8 = null,
    /// Filesystem path, or null for no unix listener.
    socket_path: ?[]const u8 = null,
    poll_interval_ms: u64 = 50,
    /// Longest a long poll may be held open. Kept below the usual proxy and
    /// load-balancer idle timeouts so the server, not the middlebox, decides
    /// when a connection goes quiet.
    max_wait_ms: u64 = 50_000,
    max_connections: u32 = 512,
    /// How long a connection may sit without sending anything before it is
    /// closed. Zero disables it, which is not a setting to use on a public
    /// port.
    ///
    /// Connections are counted at ACCEPT, before any authentication, and
    /// nothing used to bound how long one could stay silent. Opening
    /// `max_connections` sockets and sending zero bytes — no token, no hello —
    /// locked every real device out of the realm indefinitely, and cost the
    /// attacker one short script. This is the bound.
    ///
    /// Comfortably above `max_wait_ms`, so a client that long-polls and then
    /// immediately asks again is never mistaken for a dead one.
    idle_ms: u64 = 120_000,
    /// The tighter deadline that applies BEFORE `hello` succeeds. An
    /// unauthenticated connection has no business holding a slot for minutes.
    handshake_ms: u64 = 10_000,
    /// Tokens that grant a single partition each.
    partition_tokens: []const PartitionToken = &.{},
    /// Browser origins allowed to upgrade to a WebSocket. `"*"` allows any.
    ///
    /// Empty refuses every upgrade request that carries an `Origin` header at
    /// all, which is the safe default: a browser always sends one and a native
    /// client never does. WebSocket is not subject to the same-origin policy,
    /// so without this check any page a user visited could connect to a
    /// loopback realm — where the token is optional by design — become a
    /// replica, and read and write everything in it.
    allowed_origins: []const []const u8 = &.{},
    /// Serve the HTTP/1.1 bridge on the same port as everything else.
    ///
    /// On by default, because it is the transport that works when the others
    /// are blocked, and because reconciling after an outage is request/response
    /// work that does not want a long-lived socket. `--no-http` turns it off
    /// for an operator who wants exactly one way in.
    http: bool = true,
    /// Acknowledge that a non-loopback TCP port carries CLEARTEXT.
    ///
    /// This server speaks no TLS. It never has: the token travels in the
    /// `hello` as plain bytes, and so does every op after it. That is a sound
    /// design only because the intended production shape puts a TLS
    /// terminator in front — nginx, Caddy, a service mesh — and binds this
    /// server to loopback, where `isLoopback` already lets it start with no
    /// ceremony.
    ///
    /// A bind to `0.0.0.0` is the shape that goes wrong. It is right when the
    /// only route to the port is a VPN, a private subnet or a pod network
    /// whose sidecar does the encryption, and it is a disaster when the
    /// operator believed the token was protecting them. The two cases are
    /// indistinguishable from inside the process, so the server refuses
    /// unless someone states which one it is. The flag is spelled
    /// `--insecure-cleartext` so that it has to survive a deployment review.
    cleartext_ok: bool = false,
    /// Refuse a scope unless the connecting device is a member of it, or of a
    /// scope above it, in the directory.
    ///
    /// Off by default, and that default is deliberate: turning it on in a
    /// realm with no directory rows locks out every device at once. A holder
    /// of the REALM token always passes — it is the operator's credential, it
    /// already grants everything, and something has to be able to create the
    /// first group.
    require_membership: bool = false,
    log: ?LogFn = null,
};

pub const ListenError = error{
    /// A TCP bind to something other than loopback, with no token set.
    RefusingOpenBind,
    /// A TCP bind to something other than loopback without `cleartext_ok`.
    ///
    /// Distinct from `RefusingOpenBind` because the fix is different: that one
    /// wants a credential, this one wants TLS in front of the port or an
    /// explicit statement that the network already provides it.
    RefusingCleartextBind,
    /// A token short enough to guess, on a port reachable from off the host.
    ///
    /// `min_public_token_len` bytes is not a cryptographic threshold, it is a
    /// floor under the accidents: `--token dev`, `--token test`, a project
    /// name. A realm on loopback may use any token it likes; one that answers
    /// the network may not be guarded by a word.
    RefusingWeakToken,
    BadListenAddress,
    NoListener,
} || std.mem.Allocator.Error;

/// How often an open connection re-reads `creds.json` to notice a revocation.
///
/// `reloadIfChanged` stats a file, so doing it per operation would put a
/// syscall in front of every pull of a busy sync. One second is short enough
/// that "revoke now" means now to an operator, and long enough that the cost
/// disappears into the noise.
pub const cred_recheck_ms: u64 = 1000;

/// Shortest token accepted on a non-loopback bind. 16 bytes of anything is
/// past the reach of an online guessing attack against a server that has no
/// rate limiter; it is also short enough that an operator pasting a UUID or
/// `openssl rand -hex 16` clears it without thinking.
pub const min_public_token_len: usize = 16;

/// Kept in step with the client's default so `hkm sync serve` and
/// `hkm sync push` agree about where a server lives without either repeating
/// the number.
pub const client_default_port = @import("client.zig").default_port;

pub fn nowMs(io: Io) u64 {
    const ms = Io.Timestamp.now(io, .real).toMilliseconds();
    return if (ms < 0) 0 else @intCast(ms);
}

pub const Server = struct {
    allocator: std.mem.Allocator,
    io: Io,
    store: *Store,
    options: Options,
    /// Per-device credentials, read from the realm directory and re-read when
    /// the file changes. Guarded by `mutex`, like the store: `verify` walks a
    /// list that `reloadIfChanged` can replace.
    creds: creds_mod.Set,
    /// Guards `store`. One lock for the whole realm: the ops are small, the
    /// critical sections are microseconds, and a finer-grained scheme would
    /// have to reason about two writers interleaving in one document's merge
    /// order — which is exactly the bug class this engine exists to remove.
    mutex: Io.Mutex = .init,
    tcp: ?net.Server = null,
    unix: ?net.Server = null,
    connections: u32 = 0,
    stopping: bool = false,
    /// Who is connected right now. Guarded by `mutex`, like the store.
    ///
    /// This is the one piece of server state that is NOT in the log, and it
    /// should not be: presence is true for as long as a socket is open and
    /// false the instant it is not, so writing it to an append-only history
    /// would mean a permanent record of every connection a phone ever made,
    /// and a realm whose log is mostly noise about connectivity.
    presence: std.ArrayList(Presence) = .empty,
    next_conn_id: u64 = 1,
    /// Set by `deinit`. A connection task can still be unwinding when the
    /// server is torn down — in a test that is the common case — and it will
    /// try to withdraw its presence from a list that no longer exists.
    presence_closed: bool = false,

    /// One live connection, as the presence registry holds it.
    ///
    /// EVERYTHING IN HERE IS INLINE, and that is a correctness decision, not a
    /// performance one. The first version owned heap copies of the device name
    /// and the room list, which gave every entry TWO owners — the connection
    /// that announced it and the server that holds the registry — and the
    /// ordinary shutdown path, where the server is torn down while a
    /// connection task is still unwinding, freed both of them. Fixed buffers
    /// have one owner, cannot be freed twice and cannot dangle. The cost is a
    /// ceiling on how many rooms `who` reports per connection, which is a
    /// display limit rather than a limit on what a device may join.
    pub const Presence = struct {
        /// Connection id, not device id: one device may hold two sockets (a
        /// phone with the app open twice, a reconcile and a live channel side
        /// by side) and removing the wrong one on disconnect would leave a
        /// ghost in `who` for ever.
        id: u64,
        device: DeviceId,
        name_buf: [ids.max_name_len]u8 = @splat(0),
        name_len: usize = 0,
        /// The declared rooms, newline-joined. Newline is safe as the
        /// separator because the scope grammar cannot contain one.
        rooms_buf: [rooms_text_bytes]u8 = @splat(0),
        rooms_len: usize = 0,
        /// Static: "line", "ws" or "http".
        transport: []const u8 = "line",
        since_ms: u64 = 0,

        /// Room for eight full-length scopes, and far more real ones.
        pub const rooms_text_bytes: usize = 1024;

        pub fn name(self: *const Presence) []const u8 {
            return self.name_buf[0..self.name_len];
        }

        pub fn roomsText(self: *const Presence) []const u8 {
            return self.rooms_buf[0..self.rooms_len];
        }

        /// Does this connection declare a room under `prefix`?
        pub fn inScope(self: *const Presence, prefix: []const u8, deep: bool) bool {
            if (self.rooms_len == 0) return false;
            var it = std.mem.splitScalar(u8, self.roomsText(), '\n');
            while (it.next()) |r| {
                if (r.len == 0) continue;
                if (deep) {
                    if (scope_mod.covers(prefix, r)) return true;
                } else if (std.mem.eql(u8, prefix, r)) return true;
            }
            return false;
        }

        fn setRooms(self: *Presence, list: []const []const u8) void {
            self.rooms_len = 0;
            for (list) |r| {
                // Silently stops at the buffer's end rather than truncating a
                // scope in half: a partial scope would match the wrong
                // subtree, and a missing one only under-reports.
                const need = r.len + @as(usize, if (self.rooms_len == 0) 0 else 1);
                if (self.rooms_len + need > self.rooms_buf.len) return;
                if (self.rooms_len != 0) {
                    self.rooms_buf[self.rooms_len] = '\n';
                    self.rooms_len += 1;
                }
                @memcpy(self.rooms_buf[self.rooms_len..][0..r.len], r);
                self.rooms_len += r.len;
            }
        }
    };

    /// Announce a connection. Caller holds `mutex`.
    ///
    /// A connection that said hello as device ZERO is NOT announced. That is
    /// the anonymous read probe — `hkm sync who`, `hkm sync clone`'s
    /// pre-flight, `hkm sync consume`, the C API's reader and the edge
    /// liveness check all hand `.zero` to `hello` on purpose, because a
    /// registered device id pins the prune horizon for ever. They are readers,
    /// not replicas, so they are not devices and cannot be present.
    ///
    /// Announcing them anyway had two visible costs. `hkm sync who` listed
    /// ITSELF, as `0000000000000000`, so an idle server answered "1 device(s)
    /// connected" when the honest answer was none and the command's own
    /// "nobody is connected" line could never print. And `--live-above N`
    /// counted probes towards the threshold that decides whether a room is
    /// busy enough to hold a socket open for, so a monitoring script polling
    /// `who` could keep every watcher live by itself.
    fn presenceAdd(self: *Server, id: u64, device: DeviceId, name: []const u8, transport: []const u8, now: u64) void {
        if (self.presence_closed) return;
        if (device.raw == 0) return;
        var entry: Presence = .{ .id = id, .device = device, .transport = transport, .since_ms = now };
        entry.name_len = @min(name.len, entry.name_buf.len);
        @memcpy(entry.name_buf[0..entry.name_len], name[0..entry.name_len]);
        // A failed announcement is not a failed connection: presence is a
        // convenience, and refusing to sync because the registry could not
        // grow would be the wrong trade in the wrong direction.
        self.presence.append(self.allocator, entry) catch {};
    }

    /// Caller holds `mutex`.
    fn presenceRemove(self: *Server, id: u64) void {
        if (self.presence_closed) return;
        for (self.presence.items, 0..) |p, i| {
            if (p.id != id) continue;
            _ = self.presence.swapRemove(i);
            return;
        }
    }

    /// Replace a connection's declared rooms. Caller holds `mutex`.
    fn presenceSetRooms(self: *Server, id: u64, list: []const []const u8) void {
        if (self.presence_closed) return;
        for (self.presence.items) |*p| {
            if (p.id != id) continue;
            p.setRooms(list);
            return;
        }
    }

    /// Caller holds `mutex`. Connections declaring a room under `prefix`; an
    /// empty prefix is every connection, declared rooms or not.
    fn presenceCount(self: *const Server, prefix: []const u8) usize {
        if (prefix.len == 0) return self.presence.items.len;
        var n: usize = 0;
        for (self.presence.items) |p| {
            if (p.inScope(prefix, true)) n += 1;
        }
        return n;
    }

    /// How many connections share a room with `mine`, counting the caller.
    /// Caller holds `mutex`. This is the number a client uses to decide
    /// whether a room is busy enough to be worth a live socket.
    fn presenceNeighbours(self: *const Server, mine: []const []const u8) usize {
        if (mine.len == 0) return self.presence.items.len;
        var n: usize = 0;
        for (self.presence.items) |p| {
            var shares = false;
            var it = std.mem.splitScalar(u8, p.roomsText(), '\n');
            outer: while (it.next()) |theirs| {
                if (theirs.len == 0) continue;
                for (mine) |ours| {
                    // Either direction: a device in the whole project shares a
                    // room with a device in one of its rooms.
                    if (scope_mod.covers(ours, theirs) or scope_mod.covers(theirs, ours)) {
                        shares = true;
                        break :outer;
                    }
                }
            }
            if (shares) n += 1;
        }
        return n;
    }

    /// Stop accepting and let `run` return.
    ///
    /// Closing the listeners is what unblocks the accept call; the flag stops
    /// the loop going back for another. Safe to call more than once, and safe
    /// to call from a different task — which is the point, because the only
    /// way the flag was ever set before was from a test.
    pub fn stop(self: *Server) void {
        self.stopping = true;
        if (self.tcp) |*srv| srv.deinit(self.io);
        self.tcp = null;
        if (self.unix) |*srv| srv.deinit(self.io);
        self.unix = null;
    }

    /// What this build offers a client, so the client need not probe for it.
    /// Caller holds `mutex` (it reads the presence count).
    fn capabilities(self: *const Server) proto.Capabilities {
        const transports: []const []const u8 = if (self.options.http)
            &.{ "line", "ws", "http" }
        else
            &.{ "line", "ws" };
        const with_membership: []const []const u8 = &.{
            proto.feature_rooms,
            proto.feature_presence,
            proto.feature_consumer_groups,
            proto.feature_deep_subscriptions,
            proto.feature_membership,
        };
        const without: []const []const u8 = &.{
            proto.feature_rooms,
            proto.feature_presence,
            proto.feature_consumer_groups,
            proto.feature_deep_subscriptions,
        };
        return .{
            .transports = transports,
            .online = self.presence.items.len,
            .features = if (self.options.require_membership) with_membership else without,
        };
    }

    /// Which SCOPE SUBTREE a presented token grants, or null for the whole
    /// realm. A token for `acme` grants every project and room under it —
    /// matched through `scope.covers`, so `acme-corp` is not one of them.
    fn scopeFor(self: *const Server, token: []const u8) ?[]const u8 {
        for (self.options.partition_tokens) |pt| {
            if (constantTimeEql(pt.token, token)) return pt.partition;
        }
        return null;
    }

    fn originAllowed(self: *const Server, origin: []const u8) bool {
        for (self.options.allowed_origins) |allowed| {
            if (std.mem.eql(u8, allowed, "*")) return true;
            if (std.mem.eql(u8, allowed, origin)) return true;
        }
        return false;
    }

    pub fn init(allocator: std.mem.Allocator, io: Io, store: *Store, options: Options) Server {
        return .{
            .allocator = allocator,
            .io = io,
            .store = store,
            .options = options,
            .creds = creds_mod.Set.init(allocator, io, store.dir),
        };
    }

    /// How many credentials can authenticate right now. For the startup
    /// report, and so a test can assert the file was read.
    pub fn credentialCount(self: *const Server) usize {
        return self.creds.liveCount();
    }

    /// Bind the listeners. Separate from `run` so a caller can learn the bound
    /// port (and so a test can) before anything is accepted.
    pub fn listen(self: *Server) !void {
        if (self.options.tcp) |spec| {
            const addr = parseListenAddress(spec) catch return error.BadListenAddress;
            if (!isLoopback(addr)) {
                // Order matters only for which message the operator reads
                // first; all three have to hold before a public bind is safe.
                if (self.options.token.len == 0 and self.options.partition_tokens.len == 0) {
                    return error.RefusingOpenBind;
                }
                if (self.options.token.len != 0 and
                    self.options.token.len < min_public_token_len)
                {
                    return error.RefusingWeakToken;
                }
                for (self.options.partition_tokens) |pt| {
                    if (pt.token.len < min_public_token_len) return error.RefusingWeakToken;
                }
                if (!self.options.cleartext_ok) return error.RefusingCleartextBind;
            }
            self.tcp = try addr.listen(self.io, .{ .reuse_address = true });
            self.report(.info, "listening on tcp {s}", .{spec});
            // Said at every start, not only the first: the line an operator
            // greps for when they want to know what is actually in front of
            // this port.
            if (!isLoopback(addr)) {
                self.report(
                    .warn,
                    "tcp {s} is NOT loopback and this server speaks no TLS — " ++
                        "every token and every op on it is cleartext. " ++
                        "Terminate TLS upstream and bind loopback instead unless " ++
                        "the only route here is already encrypted.",
                    .{spec},
                );
            }
        }
        if (self.options.socket_path) |path| {
            // A stale socket file from a killed process would make the bind
            // fail with AddressInUse forever; removing it is what every unix
            // daemon does, and the alternative is a server that cannot restart.
            Io.Dir.cwd().deleteFile(self.io, path) catch {};
            const ua = try net.UnixAddress.init(path);
            self.unix = try ua.listen(self.io, .{});
            self.report(.info, "listening on unix {s}", .{path});
        }
        if (self.tcp == null and self.unix == null) return error.NoListener;

        // Read once here so the startup report can state the count, rather
        // than leaving it to the first hello. A missing file is not an error:
        // a realm with only a realm token has none.
        self.creds.load() catch {};
        if (self.creds.liveCount() > 0) {
            self.report(.info, "{d} device credential(s) loaded", .{self.creds.liveCount()});
        }
        // Said on every start, both ways round. An operator who believes a
        // realm is encrypted and whose logs never said so has no way to find
        // out before somebody else does.
        if (self.store.log.encrypted()) {
            self.report(.info, "oplog encrypted at rest (xchacha20-poly1305)", .{});
        } else {
            self.report(.warn, "oplog is NOT encrypted at rest — every op is readable from the realm directory", .{});
        }
        const lapsed = self.creds.expiredCount(nowMs(self.io));
        if (lapsed > 0) {
            self.report(
                .warn,
                "{d} device credential(s) have expired and will be refused",
                .{lapsed},
            );
        }
    }

    /// The port actually bound, once `listen` has run. Useful when the request
    /// was port 0.
    pub fn boundPort(self: *const Server) ?u16 {
        const s = self.tcp orelse return null;
        return s.socket.address.getPort();
    }

    pub fn deinit(self: *Server) void {
        self.mutex.lockUncancelable(self.io);
        self.presence_closed = true;
        self.presence.deinit(self.allocator);
        self.presence = .empty;
        self.creds.deinit();
        self.mutex.unlock(self.io);
        if (self.tcp) |*s| s.deinit(self.io);
        if (self.unix) |*s| s.deinit(self.io);
        if (self.options.socket_path) |path| Io.Dir.cwd().deleteFile(self.io, path) catch {};
        self.tcp = null;
        self.unix = null;
    }

    /// Serve until the listeners are closed. Closing them (from `deinit`, or
    /// from another task) is how this returns.
    pub fn run(self: *Server) !void {
        var group: Io.Group = .init;
        defer group.await(self.io) catch {};
        errdefer group.cancel(self.io);

        if (self.tcp != null and self.unix != null) {
            try group.concurrent(self.io, acceptLoop, .{ self, true });
            self.acceptLoop(false);
        } else if (self.tcp != null) {
            self.acceptLoop(true);
        } else {
            self.acceptLoop(false);
        }
    }

    fn acceptLoop(self: *Server, use_tcp: bool) void {
        var group: Io.Group = .init;
        defer group.await(self.io) catch {};

        while (!self.stopping) {
            const listener = if (use_tcp) &(self.tcp orelse return) else &(self.unix orelse return);
            const stream = listener.accept(self.io) catch |e| switch (e) {
                // The ordinary shutdown path: the listener was closed.
                error.SocketNotListening, error.Canceled => return,
                // A client that vanished between connect and accept is not an
                // event; anything else is worth a line but not a crash — a
                // server that exits because one accept failed takes every
                // other device's sync down with it.
                error.ConnectionAborted => continue,
                else => {
                    self.report(.warn, "accept failed: {t}", .{e});
                    continue;
                },
            };

            var too_many = false;
            self.mutex.lockUncancelable(self.io);
            if (self.connections >= self.options.max_connections) {
                too_many = true;
            } else {
                self.connections += 1;
            }
            self.mutex.unlock(self.io);

            if (too_many) {
                self.report(.warn, "refusing connection: at the {d}-connection ceiling", .{self.options.max_connections});
                stream.close(self.io);
                continue;
            }

            group.concurrent(self.io, serveConnection, .{ self, stream }) catch {
                // Out of task capacity: serve it on this task instead of
                // dropping it. Slower under load, never lossy.
                self.serveConnection(stream);
            };
        }
    }

    fn serveConnection(self: *Server, stream: net.Stream) void {
        defer {
            stream.close(self.io);
            self.mutex.lockUncancelable(self.io);
            self.connections -= 1;
            self.mutex.unlock(self.io);
        }

        var conn: Conn = .{
            .server = self,
            .stream = stream,
            .arena = std.heap.ArenaAllocator.init(self.allocator),
        };
        defer conn.deinit();
        conn.run() catch |e| switch (e) {
            // All three are ordinary endings, and under an attack they are the
            // common ones — logging each would turn the defence into a second
            // denial of service against the operator's disk.
            error.ConnectionClosed, error.IdleTimeout, error.OriginRefused => {},
            else => self.report(.warn, "connection ended: {t}", .{e}),
        };
    }

    fn report(self: *const Server, level: Level, comptime fmt: []const u8, args: anytype) void {
        const f = self.options.log orelse return;
        var buf: [512]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, fmt, args) catch "…";
        f(level, msg);
    }
};

/// Above this, a per-connection buffer is given back to the allocator instead
/// of being kept for the next message.
///
/// A connection's buffers otherwise settle at its LARGEST message and stay
/// there for as long as it is open: one 8 MiB push on a device that then idles
/// for a day costs 8 MiB for the day. Ordinary traffic is a few hundred bytes
/// and never reaches this, so the common path still reuses its capacity.
pub const big_buffer_bytes: usize = 256 * 1024;

pub const ConnError = error{
    ConnectionClosed,
    LineTooLong,
    ProtocolViolation,
    /// The peer held the connection open without sending anything.
    IdleTimeout,
    /// A browser tried to upgrade from an origin that is not allowed.
    OriginRefused,
} || std.mem.Allocator.Error;

const Mode = enum { undecided, line, websocket, http };

/// Why a scope was refused: a stable code for the client to branch on and a
/// sentence for a person reading a log.
pub const Refusal = struct {
    code: []const u8,
    message: []const u8,
};

/// What a transport is called on the wire and in `who`.
fn transportName(m: Mode) []const u8 {
    return switch (m) {
        .websocket => "ws",
        .http => "http",
        else => "line",
    };
}

/// One connection's state machine.
const Conn = struct {
    server: *Server,
    stream: net.Stream,
    arena: std.heap.ArenaAllocator,
    inbuf: std.ArrayList(u8) = .empty,
    /// Reassembly buffer for a fragmented WebSocket message.
    frag: std.ArrayList(u8) = .empty,
    mode: Mode = .undecided,
    authed: bool = false,
    /// Said hello with the all-zero device id: may read, may not write.
    anonymous: bool = false,
    /// The single partition this connection may touch, when it authenticated
    /// with a partition token. Null means the whole realm.
    scope: ?[]const u8 = null,
    device: DeviceId = .zero,
    /// The device name from `hello`, COPIED.
    ///
    /// It arrives in a message parsed into the per-message arena, which is
    /// reset the moment that message has been answered — so keeping the slice
    /// would leave a pointer into memory the next message is about to reuse.
    /// A name is validated to 128 bytes, so an inline buffer costs nothing and
    /// cannot dangle.
    name_buf: [ids.max_name_len]u8 = @splat(0),
    name_len: usize = 0,
    /// Identifies this connection in the presence registry.
    id: u64 = 0,
    /// Set when a per-device credential authenticated this connection, and
    /// it refuses writes. Independent of `require_membership`: a read-only
    /// credential is read-only in a realm with no directory at all.
    cred_read_only: bool = false,
    /// The expiry of the credential that authenticated this connection, zero
    /// when there is none.
    ///
    /// Kept on the connection and re-checked per operation, because a
    /// WebSocket says hello once and may then stay up for days. An expiry
    /// enforced only at hello would be an expiry a device could outlive by
    /// simply not reconnecting — which is precisely what a device whose
    /// access has been withdrawn would do.
    cred_expires_ms: u64 = 0,
    /// Whether this credential may push ops attributed to other devices. See
    /// `creds.Entry.may_forward`.
    cred_may_forward: bool = false,
    /// Set when a per-device credential authenticated this connection, so the
    /// attribution rule applies. A realm or partition token leaves it false:
    /// neither carries a device identity to confine writes to.
    cred_authed: bool = false,
    /// The credential's id, owned inline, so a REVOCATION can be noticed on a
    /// connection that is already up.
    ///
    /// Expiry was already re-checked per operation; revocation was not, so a
    /// credential revoked BECAUSE IT LEAKED stayed usable until the socket
    /// happened to drop — and a long-lived WebSocket need never drop. The id
    /// is not secret (see `creds.Entry.id`), so holding it costs nothing.
    /// 128 bytes because `creds.issue` puts every id through
    /// `ids.validateName`, and so does the loader — so an id can never be
    /// longer than `ids.max_name_len` and this buffer can never be the thing
    /// that truncates one. A truncated id would COMPARE UNEQUAL and look like
    /// a revocation, which is the one failure mode worth designing out.
    cred_id_buf: [ids.max_name_len]u8 = undefined,
    cred_id_len: usize = 0,
    /// When the credential set was last re-read for this connection.
    /// `reloadIfChanged` stats a file, which is too much to do on every
    /// operation of a busy sync, so it is throttled to `cred_recheck_ms`.
    last_cred_check_ms: u64 = 0,
    /// True when the REALM token was presented rather than a scope token. The
    /// operator's credential: it bypasses the membership check, because
    /// something has to be able to create the first group.
    realm_token: bool = false,
    /// Declared rooms, owned, inline so a join cannot allocate on the hot
    /// path and cannot dangle into the per-message arena.
    rooms_buf: [proto.max_rooms][scope_mod.max_len]u8 = undefined,
    rooms_len: [proto.max_rooms]usize = @splat(0),
    room_count: usize = 0,
    /// When set, replies go HERE instead of to the socket: one HTTP request
    /// carries several protocol lines and answers with one response body.
    http_out: ?*std.ArrayList(u8) = null,
    /// Whether this HTTP caller's `Origin` passed the allow-list, so the
    /// response can carry the one CORS header that lets a browser read it.
    http_origin: ?[]const u8 = null,
    authed_ms: u64 = 0,

    fn deinit(self: *Conn) void {
        const a = self.server.allocator;
        if (self.id != 0) {
            self.server.mutex.lockUncancelable(self.server.io);
            self.server.presenceRemove(self.id);
            self.server.mutex.unlock(self.server.io);
        }
        self.inbuf.deinit(a);
        self.frag.deinit(a);
        self.arena.deinit();
    }

    /// This connection's declared rooms, as slices into its own buffers.
    fn rooms(self: *Conn, out: [][]const u8) [][]const u8 {
        var n: usize = 0;
        while (n < self.room_count and n < out.len) : (n += 1) {
            out[n] = self.rooms_buf[n][0..self.rooms_len[n]];
        }
        return out[0..n];
    }

    fn run(self: *Conn) !void {
        while (true) {
            if (self.mode == .undecided) {
                try self.decideMode();
                continue;
            }
            if (self.mode == .http) {
                // One request at a time, replies collected into the response
                // body rather than written as they are produced.
                if (!try self.serveHttpRequest()) return;
                self.trimBuffers();
                continue;
            }
            const line = (try self.nextMessage()) orelse return;
            const keep_open = self.dispatch(line) catch |e| switch (e) {
                error.ConnectionClosed => return,
                else => return e,
            };
            self.trimBuffers();
            if (!keep_open) return;
        }
    }

    /// Decide which of the three protocols this connection speaks.
    ///
    /// ONE PORT, THREE PROTOCOLS, NO FLAG. A protocol line starts with `{`
    /// and an HTTP request never does, so the first byte separates the line
    /// protocol from the rest. Among the HTTP requests, a WebSocket handshake
    /// is the one that names the upgrade — checked on the header's VALUE, not
    /// its presence, so a proxy that adds `Connection: Upgrade` to an ordinary
    /// POST does not get a 101 nobody asked for.
    fn decideMode(self: *Conn) !void {
        while (self.inbuf.items.len == 0) {
            if (!try self.fill()) return error.ConnectionClosed;
        }
        if (!ws.looksLikeHttp(self.inbuf.items)) {
            self.mode = .line;
            return;
        }
        const head = try self.readHead();
        if (http.isWebSocketUpgrade(head)) {
            self.mode = .websocket;
            try self.doHandshake(head);
            return;
        }
        if (!self.server.options.http) {
            try self.writeRaw("HTTP/1.1 400 Bad Request\r\nContent-Type: text/plain\r\nConnection: close\r\nContent-Length: 44\r\n\r\nhkm sync: expected a WebSocket upgrade here\n");
            return error.ConnectionClosed;
        }
        self.mode = .http;
    }

    /// Read until the end of a request head and return it, without consuming.
    fn readHead(self: *Conn) ![]const u8 {
        while (true) {
            if (std.mem.indexOf(u8, self.inbuf.items, "\r\n\r\n")) |i| {
                return self.inbuf.items[0 .. i + 4];
            }
            if (self.inbuf.items.len > http.max_head_bytes) return error.ProtocolViolation;
            if (!try self.fill()) return error.ConnectionClosed;
        }
    }

    /// Pull more bytes from the socket. Returns false at end of stream.
    ///
    /// Bounded by a deadline: the shorter `handshake_ms` until the connection
    /// has authenticated, then `idle_ms`. A blocking read with no deadline is
    /// what made a silent socket free to hold a connection slot for ever.
    fn fill(self: *Conn) !bool {
        var chunk: [32 * 1024]u8 = undefined;
        var data: [1][]u8 = .{&chunk};
        const io = self.server.io;

        const budget_ms = if (self.authed)
            self.server.options.idle_ms
        else
            @min(self.server.options.handshake_ms, if (self.server.options.idle_ms == 0)
                self.server.options.handshake_ms
            else
                self.server.options.idle_ms);

        const n = if (budget_ms == 0)
            self.stream.read(io, &data) catch |e| return self.readFailure(e)
        else n: {
            const result = io.operateTimeout(.{ .net_read = .{
                .socket_handle = self.stream.socket.handle,
                .data = &data,
            } }, .{ .duration = .{
                .raw = .{ .nanoseconds = @intCast(budget_ms * std.time.ns_per_ms) },
                .clock = .awake,
            } }) catch |e| switch (e) {
                error.Timeout => return error.IdleTimeout,
                else => return false,
            };
            break :n (result.net_read catch |e| return self.readFailure(e)).data_len;
        };

        if (n == 0) return false;
        try self.inbuf.appendSlice(self.server.allocator, chunk[0..n]);
        return true;
    }

    /// A read that failed. An ordinary disconnect is end of stream; anything
    /// else is reported, because reporting every failure as a clean close hid
    /// real transport errors behind "the client went away".
    fn readFailure(self: *Conn, e: anyerror) bool {
        switch (e) {
            error.ConnectionResetByPeer, error.SocketUnconnected, error.Canceled => {},
            else => self.server.report(.warn, "read failed: {t}", .{e}),
        }
        return false;
    }

    fn consume(self: *Conn, n: usize) void {
        const rest = self.inbuf.items[n..];
        std.mem.copyForwards(u8, self.inbuf.items[0..rest.len], rest);
        self.inbuf.shrinkRetainingCapacity(rest.len);
    }

    /// Hand back a buffer that one big message grew and nothing since has
    /// needed. Called after every message, so a connection's footprint
    /// follows its CURRENT traffic rather than its worst moment.
    fn trimBuffers(self: *Conn) void {
        const a = self.server.allocator;
        if (self.inbuf.capacity > big_buffer_bytes and self.inbuf.items.len * 4 < self.inbuf.capacity) {
            // shrinkAndFree takes a LENGTH, not a capacity, and asserts it is
            // not above the current length. Whatever is left here is the start
            // of the next pipelined message — a few bytes — and `fill` grows
            // the buffer again in one allocation.
            self.inbuf.shrinkAndFree(a, self.inbuf.items.len);
        }
        if (self.frag.capacity > big_buffer_bytes and self.frag.items.len == 0) {
            self.frag.clearAndFree(a);
        }
    }

    /// The next protocol line, whichever transport it arrived in. Null at end
    /// of stream.
    fn nextMessage(self: *Conn) !?[]const u8 {
        while (true) {
            switch (self.mode) {
                .undecided => try self.decideMode(),
                // `run` serves an HTTP request itself, because one request
                // carries several protocol lines and answers with one body.
                .http => return null,
                .line => {
                    if (std.mem.indexOfScalar(u8, self.inbuf.items, '\n')) |i| {
                        const line = try self.arena.allocator().dupe(u8, std.mem.trimEnd(u8, self.inbuf.items[0..i], "\r"));
                        self.consume(i + 1);
                        return line;
                    }
                    if (self.inbuf.items.len > proto.max_line_len) return error.LineTooLong;
                    if (!try self.fill()) return null;
                },
                .websocket => return self.nextFrameMessage(),
            }
        }
    }

    fn doHandshake(self: *Conn, head: []const u8) !void {
        const head_end = head.len;

        // A browser ALWAYS sends Origin and a native client never does, so an
        // Origin header means "this request came from a page" and the page has
        // to be one the operator named.
        if (ws.header(head, "Origin")) |origin| {
            if (!self.server.originAllowed(origin)) {
                self.server.report(.warn, "refused a websocket upgrade from origin {s}", .{origin});
                try self.writeRaw("HTTP/1.1 403 Forbidden\r\nContent-Type: text/plain\r\nConnection: close\r\nContent-Length: 52\r\n\r\nhkm sync: this origin is not allowed to upgrade here\n");
                return error.OriginRefused;
            }
        }

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.server.allocator);
        ws.writeHandshake(self.server.allocator, &out, head) catch {
            // Not an upgrade: answer as HTTP rather than hanging. A health
            // checker hitting the sync port should get a readable answer.
            try self.writeRaw("HTTP/1.1 400 Bad Request\r\nContent-Type: text/plain\r\nConnection: close\r\nContent-Length: 44\r\n\r\nhkm sync: expected a WebSocket upgrade here\n");
            return error.ConnectionClosed;
        };
        self.consume(head_end);
        try self.writeRaw(out.items);
    }

    fn nextFrameMessage(self: *Conn) !?[]const u8 {
        while (true) {
            const frame = ws.parseHeader(self.inbuf.items) catch |e| {
                var out: std.ArrayList(u8) = .empty;
                defer out.deinit(self.server.allocator);
                ws.writeClose(self.server.allocator, &out, 1002, @errorName(e)) catch {};
                self.writeRaw(out.items) catch {};
                return null;
            };
            if (frame == null or self.inbuf.items.len < frame.?.totalLen()) {
                if (!try self.fill()) return null;
                continue;
            }
            const f = frame.?;
            const total: usize = @intCast(f.totalLen());
            const payload = self.inbuf.items[f.header_len..total];
            ws.unmask(payload, f.mask, 0);

            switch (f.opcode) {
                .close => {
                    var out: std.ArrayList(u8) = .empty;
                    defer out.deinit(self.server.allocator);
                    ws.writeClose(self.server.allocator, &out, 1000, "bye") catch {};
                    self.writeRaw(out.items) catch {};
                    return null;
                },
                .ping => {
                    var out: std.ArrayList(u8) = .empty;
                    defer out.deinit(self.server.allocator);
                    try ws.writeFrame(self.server.allocator, &out, .pong, payload);
                    try self.writeRaw(out.items);
                    self.consume(total);
                },
                .pong => self.consume(total),
                .text, .binary, .continuation => {
                    // A SINGLE frame is capped by ws.parseHeader; a MESSAGE
                    // split across continuation frames was not capped at all,
                    // so one client could make the server buffer without
                    // limit. The line ceiling is the same one the TCP path
                    // enforces, so both transports refuse the same message.
                    if (self.frag.items.len + payload.len > proto.max_line_len) {
                        var out: std.ArrayList(u8) = .empty;
                        defer out.deinit(self.server.allocator);
                        ws.writeClose(self.server.allocator, &out, 1009, "message too big") catch {};
                        self.writeRaw(out.items) catch {};
                        return null;
                    }
                    try self.frag.appendSlice(self.server.allocator, payload);
                    self.consume(total);
                    if (!f.fin) continue; // more fragments to come
                    const msg = try self.arena.allocator().dupe(u8, self.frag.items);
                    self.frag.clearRetainingCapacity();
                    return msg;
                },
                else => {
                    var out: std.ArrayList(u8) = .empty;
                    defer out.deinit(self.server.allocator);
                    ws.writeClose(self.server.allocator, &out, 1003, "unsupported opcode") catch {};
                    self.writeRaw(out.items) catch {};
                    return null;
                },
            }
        }
    }

    fn writeRaw(self: *Conn, bytes: []const u8) !void {
        var buf: [16 * 1024]u8 = undefined;
        var w = self.stream.writer(self.server.io, &buf);
        w.interface.writeAll(bytes) catch return error.ConnectionClosed;
        w.interface.flush() catch return error.ConnectionClosed;
    }

    /// Send a protocol line, framed for whichever transport this is.
    fn send(self: *Conn, line: []const u8) !void {
        // An HTTP reply is not written when it is produced: the handlers for
        // one request body all append here, and the response goes out once,
        // with a length, which is what makes it an HTTP response at all.
        if (self.http_out) |buf| {
            try buf.appendSlice(self.server.allocator, line);
            return;
        }
        switch (self.mode) {
            .websocket => {
                var out: std.ArrayList(u8) = .empty;
                defer out.deinit(self.server.allocator);
                // One line per frame; the newline is the line protocol's
                // framing and a frame already has its own.
                try ws.writeFrame(self.server.allocator, &out, .text, std.mem.trimEnd(u8, line, "\n"));
                try self.writeRaw(out.items);
            },
            else => try self.writeRaw(line),
        }
    }

    fn sendError(self: *Conn, code: []const u8, message: []const u8) !void {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.server.allocator);
        try proto.writeError(self.server.allocator, &out, code, message);
        try self.send(out.items);
    }

    /// Serve one HTTP request. Returns false when the connection is done.
    fn serveHttpRequest(self: *Conn) !bool {
        const a = self.server.allocator;

        // Buffer the whole request — head AND body — before anything borrows
        // a slice of it. `fill` can reallocate `inbuf`, so a `Request` parsed
        // before the body arrived would be left pointing into freed memory;
        // that is the shape of bug that reads one connection's secret out of
        // another's buffer.
        var head_len: usize = 0;
        var want: usize = 0;
        while (true) {
            if (std.mem.indexOf(u8, self.inbuf.items, "\r\n\r\n")) |i| {
                const parsed = http.parse(self.inbuf.items[0 .. i + 4]) catch |e| {
                    try self.httpFail(e);
                    return false;
                };
                const r = parsed orelse return false;
                head_len = r.head_len;
                want = r.totalLen();
                if (self.inbuf.items.len >= want) break;
            } else if (self.inbuf.items.len > http.max_head_bytes) {
                try self.httpFail(error.HeadTooLarge);
                return false;
            }
            if (!try self.fill()) return false;
        }

        const req = ((http.parse(self.inbuf.items[0..head_len]) catch unreachable) orelse unreachable);
        const keep_alive = req.keep_alive;

        // The body is copied out before the buffer is consumed, so a handler
        // that long-polls for fifty seconds is not holding a slice of a buffer
        // the next request will overwrite.
        const body = try a.dupe(u8, self.inbuf.items[head_len..want]);
        defer a.free(body);
        const method = try a.dupe(u8, req.method);
        defer a.free(method);
        const path = try a.dupe(u8, req.path());
        defer a.free(path);

        // A browser sends `Origin` and a native client does not, so the same
        // rule that guards the WebSocket upgrade guards this: a page may only
        // talk to a realm whose operator named it. Without it, any site a user
        // visits could read a loopback realm through fetch().
        var allow_origin: ?[]const u8 = null;
        if (req.origin) |origin| {
            if (!self.server.originAllowed(origin)) {
                self.server.report(.warn, "refused an http request from origin {s}", .{origin});
                try self.httpSend(.{
                    .status = 403,
                    .reason = "Forbidden",
                    .content_type = "text/plain",
                    .body = "hkm sync: this origin is not allowed here\n",
                    .keep_alive = false,
                });
                return false;
            }
            allow_origin = try a.dupe(u8, origin);
        }
        defer if (allow_origin) |o| a.free(o);
        self.http_origin = allow_origin;
        self.consume(want);

        if (std.mem.eql(u8, method, "OPTIONS")) {
            try self.httpSend(.{
                .status = 204,
                .reason = "No Content",
                .content_type = "text/plain",
                .keep_alive = keep_alive,
                .allow_origin = allow_origin,
            });
            return keep_alive;
        }

        if (std.mem.eql(u8, method, "GET") and std.mem.eql(u8, path, "/healthz")) {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(a);
            self.server.mutex.lockUncancelable(self.server.io);
            const st = self.server.store.stats();
            const online = self.server.presence.items.len;
            self.server.mutex.unlock(self.server.io);
            // Deliberately says nothing about the realm's name or contents: a
            // health endpoint is the one thing on this port that answers
            // before a token is presented.
            try out.print(a, "{{\"ok\":true,\"ops\":{d},\"cursor\":{d},\"online\":{d},\"proto\":{d}}}\n", .{
                st.ops, st.last_seq, online, proto.protocol_version,
            });
            try self.httpSend(.{
                .content_type = "application/json",
                .body = out.items,
                .keep_alive = keep_alive,
                .allow_origin = allow_origin,
            });
            return keep_alive;
        }

        if (std.mem.eql(u8, method, "GET") and std.mem.eql(u8, path, "/")) {
            try self.httpSend(.{
                .content_type = "text/plain",
                .body = "hkm sync: POST protocol lines to /sync, or upgrade to a WebSocket here.\n",
                .keep_alive = keep_alive,
                .allow_origin = allow_origin,
            });
            return keep_alive;
        }

        if (!std.mem.eql(u8, method, "POST") or !std.mem.eql(u8, path, "/sync")) {
            try self.httpSend(.{
                .status = 404,
                .reason = "Not Found",
                .content_type = "text/plain",
                .body = "hkm sync: try POST /sync or GET /healthz\n",
                .keep_alive = keep_alive,
                .allow_origin = allow_origin,
            });
            return keep_alive;
        }

        // Run every line in the body, collecting the replies.
        var replies: std.ArrayList(u8) = .empty;
        defer replies.deinit(a);
        self.http_out = &replies;
        defer self.http_out = null;

        var close_after = false;
        var lines = std.mem.splitScalar(u8, body, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            if (line.len == 0) continue;
            const keep_open = self.dispatch(line) catch |e| switch (e) {
                error.ConnectionClosed => {
                    close_after = true;
                    break;
                },
                else => return e,
            };
            if (!keep_open) {
                close_after = true;
                break;
            }
        }

        try self.httpSend(.{
            .body = replies.items,
            .keep_alive = keep_alive and !close_after,
            .allow_origin = allow_origin,
        });
        return keep_alive and !close_after;
    }

    /// A response written straight to the socket, bypassing `http_out`.
    fn httpSend(self: *Conn, r: http.Response) !void {
        const a = self.server.allocator;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(a);
        try http.writeResponse(a, &out, r);
        try self.writeRaw(out.items);
    }

    fn httpFail(self: *Conn, e: anyerror) !void {
        const status: u16, const reason: []const u8 = switch (e) {
            error.BodyTooLarge => .{ 413, "Payload Too Large" },
            error.HeadTooLarge => .{ 431, "Request Header Fields Too Large" },
            error.UnsupportedVersion => .{ 505, "HTTP Version Not Supported" },
            else => .{ 400, "Bad Request" },
        };
        try self.httpSend(.{
            .status = status,
            .reason = reason,
            .content_type = "text/plain",
            .body = "hkm sync: that request could not be read\n",
            .keep_alive = false,
        });
    }

    /// Handle one message. Returns false to close the connection.
    fn dispatch(self: *Conn, line: []const u8) !bool {
        const a = self.arena.allocator();
        defer {
            // Retaining capacity is right for the ordinary message and wrong
            // for a large one; `queryCapacity` is what tells the two apart.
            if (self.arena.queryCapacity() > big_buffer_bytes) {
                _ = self.arena.reset(.free_all);
            } else {
                _ = self.arena.reset(.retain_capacity);
            }
        }

        const msg = proto.parseClient(a, line) catch |e| {
            try self.sendError("bad_message", @errorName(e));
            // A malformed line is not fatal: a client with one bad field
            // should be told, not disconnected mid-sync.
            return true;
        };

        if (!self.authed and msg != .hello) {
            try self.sendError("expected_hello", "the first message must be hello");
            return false;
        }

        switch (msg) {
            .hello => |h| return self.onHello(a, h),
            .push => |p| return self.onPush(a, p),
            .pull => |p| return self.onPull(a, p),
            .ack => |k| return self.onAck(a, k),
            .doc => |d| return self.onDoc(a, d),
            .join => |j| return self.onJoin(a, j),
            .who => |w| return self.onWho(a, w),
            .consume => |c| return self.onConsume(a, c),
            .commit => |c| return self.onCommit(a, c),
            .ping => {
                var out: std.ArrayList(u8) = .empty;
                try proto.writePong(a, &out);
                try self.send(out.items);
                return true;
            },
        }
    }

    fn onHello(self: *Conn, a: std.mem.Allocator, h: proto.Hello) !bool {
        if (h.proto != proto.protocol_version) {
            try self.sendError("bad_protocol", "unsupported protocol version");
            return false;
        }
        const want = self.server.options.token;
        const realm_token_ok = want.len != 0 and constantTimeEql(want, h.token);
        var scope: ?[]const u8 = null;
        var cred_read_only = false;
        var cred_expires_ms: u64 = 0;
        var cred_may_forward = false;
        var cred_authed = false;

        // The credential list is shared state, so the lock is taken before it
        // is touched rather than after the token checks. It also has to cover
        // `reloadIfChanged`, which can replace the list another connection is
        // in the middle of reading.
        self.server.mutex.lockUncancelable(self.server.io);
        defer self.server.mutex.unlock(self.server.io);
        const store = self.server.store;
        const now_for_creds = nowMs(self.server.io);

        if (!realm_token_ok) {
            // Cheapest first, and the shared secrets are compared before the
            // file is even stat'ed: a realm that uses no credentials pays
            // nothing for their existence.
            if (self.server.scopeFor(h.token)) |granted| {
                // A partition token: everything this connection does is
                // confined to `granted` from here on.
                scope = granted;
            } else blk: {
                // A credential issued or revoked while this server has been
                // running must take effect now, not at the next restart.
                self.server.creds.reloadIfChanged();
                switch (self.server.creds.verify(h.token, h.device, now_for_creds)) {
                    .ok => |cred| {
                        // Empty scope means the whole realm's DATA. It never
                        // means realm authority — see
                        // `Entry.grantsRealmAuthority`.
                        scope = if (cred.scope.len > 0) cred.scope else null;
                        cred_read_only = cred.read_only;
                        cred_expires_ms = cred.expires_ms;
                        cred_may_forward = cred.may_forward;
                        cred_authed = true;
                        // Copied, not borrowed: `reloadIfChanged` frees and
                        // replaces the entry list, so a slice into it would
                        // dangle on the first reload after this hello.
                        self.cred_id_len = @min(cred.id.len, self.cred_id_buf.len);
                        @memcpy(self.cred_id_buf[0..self.cred_id_len], cred.id[0..self.cred_id_len]);
                        self.last_cred_check_ms = now_for_creds;
                        self.server.creds.touch(cred, now_for_creds);
                        break :blk;
                    },
                    .expired => {
                        // Named, unlike every other refusal here. The secret
                        // is right and the date is not, and a device that is
                        // told "token rejected" sends somebody looking for a
                        // network fault instead of asking for a new
                        // credential. Nothing is said about its scope, its
                        // label or its device.
                        try self.sendError("credential_expired", "this credential has expired");
                        return false;
                    },
                    .no_match => {},
                }
                if (want.len != 0 or
                    self.server.options.partition_tokens.len != 0 or
                    self.server.creds.count() > 0)
                {
                    // No detail: a message that distinguishes "no token" from
                    // "wrong token" is a message that helps someone guess.
                    try self.sendError("unauthorised", "token rejected");
                    return false;
                }
            }
        }

        if (h.realm.len != 0) {
            var hex: [16]u8 = undefined;
            const ours = (DeviceId{ .raw = store.meta.realm_id }).text(&hex);
            if (!std.mem.eql(u8, ours, h.realm)) {
                try self.sendError("realm_mismatch", "this server serves a different realm");
                return false;
            }
        }

        self.authed = true;
        self.scope = scope;
        self.device = h.device;
        // Realm-wide authority: the realm token, or a realm with no
        // authentication configured at all (loopback, single user). It is what
        // bypasses the membership check and what a consumer group requires.
        self.realm_token = realm_token_ok or
            (want.len == 0 and
                self.server.options.partition_tokens.len == 0 and
                self.server.creds.count() == 0);
        self.cred_read_only = cred_read_only;
        self.cred_expires_ms = cred_expires_ms;
        self.cred_may_forward = cred_may_forward;
        self.cred_authed = cred_authed;
        self.name_len = @min(h.name.len, self.name_buf.len);
        @memcpy(self.name_buf[0..self.name_len], h.name[0..self.name_len]);

        // THE ANONYMOUS PROBE. A device id of all zeroes is "I am not a
        // replica, I am only asking" — what `hkm sync clone` uses to learn
        // which realm this server serves, and what a read-only dashboard uses.
        //
        // It is NOT registered, because a registered device's acknowledgement
        // cursor vetoes compaction: every probe that ever connected would pin
        // the prune horizon at zero for good, and a realm whose log can never
        // be reclaimed is the kind of problem that shows up as a full disk
        // months later. Anonymous sessions may read; `push` and `ack` are
        // refused, since there is no identity to attribute them to.
        self.anonymous = h.device.eql(.zero);

        if (!self.anonymous) {
            // Registers the device so compaction knows it exists and must not
            // prune past what it has acknowledged — which, for a device that
            // has just said hello for the first time, is nothing.
            store.ack(h.device, 0, h.name, nowMs(self.server.io)) catch {};
        }
        const your_cursor = if (store.deviceRecord(h.device)) |r| r.acked else 0;

        // Announce the connection, replacing an earlier announcement if this
        // socket said hello twice.
        const now = nowMs(self.server.io);
        if (self.id == 0) {
            self.id = self.server.next_conn_id;
            self.server.next_conn_id += 1;
        } else {
            self.server.presenceRemove(self.id);
        }
        self.authed_ms = now;
        self.server.presenceAdd(
            self.id,
            h.device,
            self.name_buf[0..self.name_len],
            transportName(self.mode),
            now,
        );

        var out: std.ArrayList(u8) = .empty;
        try proto.writeWelcome(
            a,
            &out,
            store.meta.realm_id,
            store.meta.name,
            store.meta.device,
            store.log.lastSeq(),
            your_cursor,
            self.server.capabilities(),
        );
        try self.send(out.items);
        return true;
    }

    /// Refuse a scope this connection's token does not cover.
    ///
    /// A token for `acme` covers `acme` and everything under it — so adding a
    /// room to a project does not mean reissuing the tenant's credential —
    /// and covers nothing beside it: `acme-corp` is a different tenant, and
    /// a byte-prefix test would have handed it over.
    fn outOfScope(self: *const Conn, partition: []const u8) bool {
        const granted = self.scope orelse return false;
        return !scope_mod.covers(granted, partition);
    }

    /// May this connection reach `path`, and write there?
    ///
    /// Two independent gates, in this order, because they answer different
    /// questions and conflating them is how an authorisation hole gets
    /// written: the TOKEN says which subtree the caller was issued, and
    /// MEMBERSHIP says whether this device was let into that part of it. The
    /// realm token is the operator's, and skips the second.
    ///
    /// Caller holds `mutex` — `roleOf` reads documents out of the store.
    fn refusalFor(self: *Conn, path: []const u8, for_write: bool) ?Refusal {
        // FIRST, and for reads as well as writes. A credential that has run
        // out grants nothing, and a connection that has been up since before
        // it lapsed must not keep reading on it — the whole value of an expiry
        // is that it applies to the device that never reconnects.
        if (self.credentialLapsed()) {
            return .{ .code = "credential_expired", .message = "this credential has expired" };
        }
        // And whether it still EXISTS. Same reasoning as the expiry above, and
        // the more urgent of the two: an expiry is a date the operator chose in
        // advance, while a revocation is what they reach for when a device is
        // lost or a secret has leaked, and it should not wait for a socket to
        // close. Deliberately NOT applied to the realm or partition tokens —
        // those live in the server's options, not in `creds.json`, and are
        // changed by restarting the server.
        if (self.credentialRevoked()) {
            return .{ .code = "credential_revoked", .message = "this credential has been revoked" };
        }
        if (self.outOfScope(path)) {
            return .{ .code = "out_of_scope", .message = "this token does not grant that scope" };
        }
        // Before the membership gate and outside its `require_membership`
        // condition: a credential issued read-only is read-only everywhere,
        // including in a realm that keeps no directory at all. Making this
        // conditional on membership being enforced would turn a deliberate
        // viewer credential into a writer the moment the flag came off.
        if (for_write and self.cred_read_only) {
            return .{ .code = "read_only_credential", .message = "this credential may only read" };
        }
        if (!self.server.options.require_membership) return null;
        if (self.realm_token) return null;
        if (self.anonymous) {
            return .{ .code = "not_a_member", .message = "membership is per device; say hello with a device id" };
        }
        const role = directory.roleOf(self.server.store, path, self.device) orelse {
            return .{ .code = "not_a_member", .message = "this device is not a member of that room" };
        };
        if (for_write and !role.mayWrite()) {
            return .{ .code = "read_only_member", .message = "this device is a viewer of that room" };
        }
        return null;
    }

    /// Whether the credential behind this connection has expired SINCE the
    /// hello that opened it.
    fn credentialLapsed(self: *Conn) bool {
        if (self.cred_expires_ms == 0) return false;
        return nowMs(self.server.io) >= self.cred_expires_ms;
    }

    /// Whether the credential behind this connection has been revoked SINCE
    /// the hello that opened it.
    ///
    /// Caller holds `mutex`, which is what makes touching the shared
    /// credential set here safe — `reloadIfChanged` replaces the list.
    fn credentialRevoked(self: *Conn) bool {
        if (!self.cred_authed or self.cred_id_len == 0) return false;
        const now = nowMs(self.server.io);
        if (now -% self.last_cred_check_ms >= cred_recheck_ms) {
            self.last_cred_check_ms = now;
            self.server.creds.reloadIfChanged();
        }
        // `revoke` sets a FLAG and keeps the entry — `liveCount` skips it but
        // `find` still returns it — so testing for absence alone would never
        // have fired. Absence still counts: a credential can also leave by the
        // file being deleted, which `reloadIfChanged` treats as revoking the
        // lot.
        const e = self.server.creds.find(self.cred_id_buf[0..self.cred_id_len]) orelse return true;
        return e.revoked;
    }

    /// An op attributed to a device other than the one that authenticated.
    ///
    /// Legitimate for a relay — transitive replication means a device forwards
    /// ops it did not write, and `syncOnce` offers the whole range it has,
    /// including what arrived from a third replica. Not legitimate for an
    /// ordinary device credential, where it is forged authorship, and where it
    /// is also a quiet denial of service: op identity is (device, dev_seq), so
    /// writing in another device's name consumes sequence numbers that
    /// device's own writes will later be de-duplicated against and dropped as
    /// "already seen", with a success reported to it each time.
    ///
    /// Only credentials are held to this. A realm or partition token is a
    /// shared secret with no device identity, so there is nothing to confine
    /// it to — and the realm token is what a server-to-server replica
    /// presents, which is the case that must keep working.
    fn forwardRefused(self: *Conn, o: op_mod.Op) bool {
        if (!self.cred_authed or self.cred_may_forward) return false;
        return !o.device.eql(self.device);
    }

    fn sendRefusal(self: *Conn, r: Refusal) !void {
        try self.sendError(r.code, r.message);
    }

    /// A write to one of the directory's own collections, by a device that
    /// does not own the scope it describes.
    ///
    /// Only consulted when membership is enforced: with the check off, nothing
    /// reads these documents for authorisation, so guarding them would buy
    /// nothing. With it on, an ungated `_member` write is self-promotion —
    /// a device declaring itself into a room it was never given.
    ///
    /// Caller holds `mutex`.
    fn directoryWriteRefused(self: *Conn, o: op_mod.Op) bool {
        if (!self.server.options.require_membership) return false;
        if (!directory.isReserved(o.collection)) return false;
        if (self.realm_token) return false;
        const target = if (std.mem.eql(u8, o.collection, directory.member_collection))
            directory.memberDocScope(o.doc) orelse return true
        else
            o.doc;
        const role = directory.roleOf(self.server.store, target, self.device) orelse return true;
        return role != .owner;
    }

    fn onPush(self: *Conn, a: std.mem.Allocator, p: proto.Push) !bool {
        if (self.anonymous) {
            try self.sendError("anonymous_readonly", "say hello with a device id to write");
            return true;
        }
        self.server.mutex.lockUncancelable(self.server.io);
        // Checked BEFORE anything is appended: one op outside the scope
        // rejects the whole push, rather than leaving the sender to work out
        // which of its ops landed. Under the lock because the membership half
        // of the check reads documents out of the store.
        for (p.ops) |o| {
            if (self.refusalFor(o.partition, true)) |r| {
                self.server.mutex.unlock(self.server.io);
                try self.sendRefusal(r);
                return true;
            }
            if (self.directoryWriteRefused(o)) {
                self.server.mutex.unlock(self.server.io);
                try self.sendError("not_an_owner", "only an owner of that scope may change the directory");
                return true;
            }
            if (self.forwardRefused(o)) {
                self.server.mutex.unlock(self.server.io);
                try self.sendError(
                    "not_your_op",
                    "this credential may only write ops from its own device",
                );
                return true;
            }
        }
        const outcome = self.server.store.applyRemote(p.ops, nowMs(self.server.io));
        self.server.mutex.unlock(self.server.io);

        var out: std.ArrayList(u8) = .empty;
        try proto.writePushed(a, &out, outcome.accepted, outcome.duplicates, outcome.rejected, outcome.cursor, outcome.first_error);
        try self.send(out.items);
        return true;
    }

    fn onPull(self: *Conn, a: std.mem.Allocator, p: proto.Pull) !bool {
        // An empty scope means "everywhere I am allowed to look", exactly as
        // it does in `onWho`, and for the same reason.
        //
        // THE BUG THIS CLOSES: a partition token could not sync at all.
        // `syncOnce` and its one-way halves pull with no partition — the whole
        // realm — so a connection holding a scope token was refused
        // `out_of_scope` on its first pull and `hkm sync now/push/pull` was
        // unusable with `--partition-token`, the very feature that exists to
        // give one tenant one secret. Nothing is widened here: the granted
        // subtree is the ceiling whether the client names it or leaves it
        // empty, so this can only ever return a subset of the realm.
        var req = p;
        if (req.partition.len == 0) {
            if (self.scope) |granted| {
                req.partition = granted;
                // ...and every scope beneath it. `proto.Pull.deep` defaults to
                // FALSE, so substituting the granted scope without this would
                // have matched only the subtree's root — `acme` exactly, never
                // `acme.web.lobby` — and a tenant would have synced zero ops
                // instead of being refused, which is the worse of the two
                // failures because nothing says so.
                req.deep = true;
            }
        }
        self.server.mutex.lockUncancelable(self.server.io);
        const refusal = self.refusalFor(req.partition, false);
        self.server.mutex.unlock(self.server.io);
        if (refusal) |r| {
            try self.sendRefusal(r);
            return true;
        }
        const io = self.server.io;
        const wait_ms = @min(req.wait_ms, self.server.options.max_wait_ms);
        const started = nowMs(io);
        // The generation counter is what makes a long poll cheap: it changes
        // only when a write lands, so a poll that sees the same value has
        // nothing to look for and skips the scan entirely. Without this the
        // server re-scanned the log every 50 ms per waiting device — the one
        // cost a long poll is supposed to avoid.
        var gen_seen: ?u32 = null;

        while (true) {
            self.server.mutex.lockUncancelable(io);
            const store = self.server.store;
            const gen = store.change_generation;
            const nothing_written = if (gen_seen) |g| g == gen else false;
            const ops = if (nothing_written)
                &[_]op_mod.Op{}
            else
                store.changesSince(a, req.since, req.limit, .{
                    .partition = req.partition,
                    .deep = req.deep,
                    .collection = req.collection,
                    .exclude_device = if (req.exclude_self) self.device else null,
                }) catch &[_]op_mod.Op{};
            const last = store.log.lastSeq();
            self.server.mutex.unlock(io);
            gen_seen = gen;

            const elapsed = nowMs(io) -| started;
            if (ops.len > 0 or elapsed >= wait_ms) {
                const cursor = if (ops.len > 0) ops[ops.len - 1].seq else @max(req.since, last);
                // `more` is the client's signal to come straight back rather
                // than wait: a device catching up after a week offline should
                // page through at full speed, not one poll interval at a time.
                const more = ops.len >= req.limit and cursor < last;
                var out: std.ArrayList(u8) = .empty;
                try proto.writeBatch(a, &out, ops, cursor, more);
                try self.send(out.items);
                return true;
            }

            const remaining = wait_ms - elapsed;
            const nap = @min(self.server.options.poll_interval_ms, remaining);
            io.sleep(.{ .nanoseconds = @intCast(nap * std.time.ns_per_ms) }, .awake) catch return false;
        }
    }

    fn onAck(self: *Conn, a: std.mem.Allocator, k: proto.Ack) !bool {
        if (self.anonymous) {
            try self.sendError("anonymous_readonly", "say hello with a device id to acknowledge");
            return true;
        }
        self.server.mutex.lockUncancelable(self.server.io);
        const store = self.server.store;
        // Clamped to our own end: a client acknowledging a cursor beyond our
        // log would raise the prune horizon past ops we still hold.
        const cursor = @min(k.cursor, store.log.lastSeq());
        store.ack(self.device, cursor, self.name_buf[0..self.name_len], nowMs(self.server.io)) catch {};
        const stored = if (store.deviceRecord(self.device)) |r| r.acked else cursor;
        self.server.mutex.unlock(self.server.io);

        var out: std.ArrayList(u8) = .empty;
        try proto.writeAcked(a, &out, stored);
        try self.send(out.items);
        return true;
    }

    fn onDoc(self: *Conn, a: std.mem.Allocator, d: proto.DocReq) !bool {
        self.server.mutex.lockUncancelable(self.server.io);
        if (self.refusalFor(d.partition, false)) |r| {
            self.server.mutex.unlock(self.server.io);
            try self.sendRefusal(r);
            return true;
        }
        const json = self.server.store.documentJson(a, d.partition, d.collection, d.doc) catch null;
        self.server.mutex.unlock(self.server.io);

        var out: std.ArrayList(u8) = .empty;
        try proto.writeDoc(a, &out, d.partition, d.collection, d.doc, json);
        try self.send(out.items);
        return true;
    }

    // ── rooms and presence ───────────────────────────────────────────────

    /// Declare which rooms this connection is live in.
    ///
    /// Every room is checked against the token AND the directory before it is
    /// accepted, and ONE refused room refuses the whole join: a client that
    /// learns it is in four of the five rooms it asked for has to work out
    /// which, and will usually assume it got all five.
    fn onJoin(self: *Conn, a: std.mem.Allocator, j: proto.Join) !bool {
        if (j.rooms.len > proto.max_rooms) {
            try self.sendError("too_many_rooms", "more rooms than one connection may declare");
            return true;
        }
        for (j.rooms) |r| scope_mod.validate(r) catch |e| {
            try self.sendError("bad_scope", @errorName(e));
            return true;
        };

        self.server.mutex.lockUncancelable(self.server.io);
        for (j.rooms) |r| {
            if (self.refusalFor(r, false)) |refusal| {
                self.server.mutex.unlock(self.server.io);
                try self.sendRefusal(refusal);
                return true;
            }
        }

        self.room_count = 0;
        for (j.rooms) |r| {
            if (self.room_count >= proto.max_rooms) break;
            const n = @min(r.len, scope_mod.max_len);
            @memcpy(self.rooms_buf[self.room_count][0..n], r[0..n]);
            self.rooms_len[self.room_count] = n;
            self.room_count += 1;
        }
        var buf: [proto.max_rooms][]const u8 = undefined;
        const mine = self.rooms(&buf);
        self.server.presenceSetRooms(self.id, mine);
        const online = self.server.presenceNeighbours(mine);
        self.server.mutex.unlock(self.server.io);

        var out: std.ArrayList(u8) = .empty;
        try proto.writeJoined(a, &out, mine, online);
        try self.send(out.items);
        return true;
    }

    /// Who else is connected, and where.
    ///
    /// Filtered twice: by what the caller ASKED for, and by what the caller
    /// may SEE. A connection scoped to one tenant must not learn the device
    /// ids of another's — a device id is the write identity in this protocol,
    /// so a list of them is a list of who to impersonate if a token ever
    /// leaks.
    fn onWho(self: *Conn, a: std.mem.Allocator, w: proto.Who) !bool {
        // An empty scope means "everywhere I am allowed to look", which for a
        // scope-token connection is its own subtree and not the realm.
        // Refusing it instead would make the obvious call — "who is here?" —
        // fail for exactly the clients that have a tenant token.
        var asked = w;
        if (asked.scope.len == 0) {
            if (self.scope) |granted| asked.scope = granted;
        }
        self.server.mutex.lockUncancelable(self.server.io);
        const refusal = self.refusalFor(asked.scope, false);
        if (refusal) |r| {
            self.server.mutex.unlock(self.server.io);
            try self.sendRefusal(r);
            return true;
        }

        var entries: std.ArrayList(proto.PresenceEntry) = .empty;
        for (self.server.presence.items) |*pres| {
            if (!self.presenceVisible(pres, asked)) continue;
            var room_list: std.ArrayList([]const u8) = .empty;
            var it = std.mem.splitScalar(u8, pres.roomsText(), '\n');
            while (it.next()) |r| {
                if (r.len == 0) continue;
                try room_list.append(a, try a.dupe(u8, r));
            }
            try entries.append(a, .{
                .device = pres.device,
                .name = try a.dupe(u8, pres.name()),
                .rooms = room_list.items,
                .transport = pres.transport,
                .connected_ms = nowMs(self.server.io) -| pres.since_ms,
            });
        }
        self.server.mutex.unlock(self.server.io);

        var out: std.ArrayList(u8) = .empty;
        try proto.writeWho(a, &out, entries.items);
        try self.send(out.items);
        return true;
    }

    /// Caller holds `mutex`.
    fn presenceVisible(self: *const Conn, pres: *const Server.Presence, w: proto.Who) bool {
        // What the caller is allowed to see at all. A scoped connection sees
        // only connections that declared a room inside its own subtree —
        // including, deliberately, not seeing a connection that declared no
        // rooms, because there is nothing to place it inside the subtree with.
        if (self.scope) |granted| {
            if (!pres.inScope(granted, true)) return false;
        }
        if (w.scope.len == 0) return true;
        return pres.inScope(w.scope, w.deep);
    }

    // ── consumer groups ──────────────────────────────────────────────────

    /// A page of the durable stream for a named group.
    ///
    /// REQUIRES THE REALM TOKEN, and that is not an oversight. A consumer
    /// group holds the prune horizon down until it commits, so being able to
    /// create one is being able to stop a realm's log from ever shrinking.
    /// Pipelines are infrastructure the operator runs; devices use `pull`.
    fn onConsume(self: *Conn, a: std.mem.Allocator, c: proto.Consume) !bool {
        if (!self.realm_token) {
            try self.sendError("not_permitted", "a consumer group needs the realm token");
            return true;
        }
        const io = self.server.io;
        const wait_ms = @min(c.wait_ms, self.server.options.max_wait_ms);
        const started = nowMs(io);
        var gen_seen: ?u32 = null;
        var committed: u64 = 0;
        var from: u64 = 0;
        var first = true;

        while (true) {
            self.server.mutex.lockUncancelable(io);
            const store = self.server.store;
            if (first) {
                committed = store.joinConsumer(c.group, nowMs(io)) catch |e| {
                    self.server.mutex.unlock(io);
                    try self.sendError("consume_refused", @errorName(e));
                    return true;
                };
                from = if (c.resume_committed) committed else c.from;
                first = false;
            }
            const gen = store.change_generation;
            const nothing_written = if (gen_seen) |g| g == gen else false;
            const ops = if (nothing_written)
                &[_]op_mod.Op{}
            else
                store.changesSince(a, from, c.limit, .{
                    .partition = c.partition,
                    .deep = c.deep,
                    .collection = c.collection,
                }) catch &[_]op_mod.Op{};
            const last = store.log.lastSeq();
            self.server.mutex.unlock(io);
            gen_seen = gen;

            const elapsed = nowMs(io) -| started;
            if (ops.len > 0 or elapsed >= wait_ms) {
                const next_offset = if (ops.len > 0) ops[ops.len - 1].seq else @max(from, last);
                const more = ops.len >= c.limit and next_offset < last;
                var out: std.ArrayList(u8) = .empty;
                try proto.writeRecords(a, &out, c.group, ops, next_offset, committed, last -| next_offset, more);
                try self.send(out.items);
                return true;
            }

            const remaining = wait_ms - elapsed;
            const nap = @min(self.server.options.poll_interval_ms, remaining);
            io.sleep(.{ .nanoseconds = @intCast(nap * std.time.ns_per_ms) }, .awake) catch return false;
        }
    }

    fn onCommit(self: *Conn, a: std.mem.Allocator, c: proto.Commit) !bool {
        if (!self.realm_token) {
            try self.sendError("not_permitted", "a consumer group needs the realm token");
            return true;
        }
        self.server.mutex.lockUncancelable(self.server.io);
        const store = self.server.store;
        const stored = store.commitConsumer(c.group, c.offset, nowMs(self.server.io)) catch |e| {
            self.server.mutex.unlock(self.server.io);
            try self.sendError("commit_refused", @errorName(e));
            return true;
        };
        const lag = store.log.lastSeq() -| stored;
        self.server.mutex.unlock(self.server.io);

        var out: std.ArrayList(u8) = .empty;
        try proto.writeCommitted(a, &out, c.group, stored, lag);
        try self.send(out.items);
        return true;
    }
};

/// Compare two secrets without leaking their length relationship through
/// timing. The length check is unavoidable and is itself not secret.
pub fn constantTimeEql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var diff: u8 = 0;
    for (a, b) |x, y| diff |= x ^ y;
    return diff == 0;
}

/// `host:port`, `:port`, `[v6]:port`, or a bare host.
///
/// IPv6 has to be bracketed, and the brackets have to come OFF before the
/// address is parsed: `[::1]:9777` splits at the last colon into `[::1]` and
/// `9777`, and `[::1]` is not an address any parser accepts. Without this the
/// only way to bind a v6 loopback was to leave the port off.
fn parseListenAddress(spec: []const u8) !net.IpAddress {
    if (std.mem.startsWith(u8, spec, "[")) {
        const close = std.mem.indexOfScalar(u8, spec, ']') orelse return error.InvalidAddress;
        const host = spec[1..close];
        const rest = spec[close + 1 ..];
        const port: u16 = if (rest.len > 1 and rest[0] == ':')
            try std.fmt.parseInt(u16, rest[1..], 10)
        else
            client_default_port;
        return net.IpAddress.parse(host, port);
    }

    const i = std.mem.lastIndexOfScalar(u8, spec, ':') orelse
        return net.IpAddress.parse(spec, client_default_port);
    const port = try std.fmt.parseInt(u16, spec[i + 1 ..], 10);
    const host = spec[0..i];
    // `:9777` means every interface — the spelling every server takes.
    if (host.len == 0) return net.IpAddress.parse("0.0.0.0", port);
    return net.IpAddress.parse(host, port);
}

fn isLoopback(addr: net.IpAddress) bool {
    return switch (addr) {
        .ip4 => |v4| v4.bytes[0] == 127,
        .ip6 => |v6| blk: {
            for (v6.bytes[0..15]) |b| if (b != 0) break :blk false;
            break :blk v6.bytes[15] == 1;
        },
    };
}

// ───────────────────────────── tests ─────────────────────────────

const testing = std.testing;
const client_mod = @import("client.zig");
const Dir = std.Io.Dir;

const Fixture = struct {
    allocator: std.mem.Allocator,
    threaded: *Io.Threaded,
    io: Io,
    root: []const u8,

    fn create(allocator: std.mem.Allocator, tag: []const u8) !Fixture {
        const threaded = try allocator.create(Io.Threaded);
        threaded.* = .init(allocator, .{});
        const io = threaded.io();
        var seed: [8]u8 = undefined;
        io.random(&seed);
        const root = try std.fmt.allocPrint(allocator, "/tmp/hkm-sync-srv-{s}-{x}", .{
            tag, std.mem.readInt(u64, &seed, .little),
        });
        try Dir.cwd().createDirPath(io, root);
        return .{ .allocator = allocator, .threaded = threaded, .io = io, .root = root };
    }

    fn sub(self: Fixture, name: []const u8) ![]const u8 {
        return std.fs.path.join(self.allocator, &.{ self.root, name });
    }

    fn deinit(self: *Fixture) void {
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

/// A server bound to an ephemeral loopback port, running in its own task.
///
/// TWO-PHASE ON PURPOSE. `Io.Group` is referenced BY POINTER by every task it
/// starts, so a group that is copied after a task has begun leaves that task
/// decrementing a counter in a dead frame — which shows up as an `unreachable`
/// deep inside the Io implementation, blaming nothing in particular. `bind`
/// returns the value; `spawn` is called once it is at its final address.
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

fn connectLocal(a: std.mem.Allocator, io: Io, port: u16) !client_mod.Client {
    return client_mod.Client.connect(a, io, .{ .tcp = .{ .host = "127.0.0.1", .port = port } });
}

test "a client says hello, pushes, and the ops land in the server's log" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "push");
    defer fx.deinit();

    const dir = try fx.sub("server");
    defer a.free(dir);
    var store = try Store.create(a, fx.io, dir, "clinic", 1000, .{ .sync = .never });
    defer store.close();

    var server = Server.init(a, fx.io, &store, .{ .tcp = "127.0.0.1:0", .token = "s3cret" });
    var running = try Running.bind(&server);
    try running.spawn(fx.io);
    defer running.stop(fx.io);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    var c = try connectLocal(a, fx.io, running.port);
    defer c.close();

    const w = try c.hello(ar, .{ .raw = 0xAA }, "phone", "s3cret", "");
    try testing.expectEqual(store.meta.realm_id, w.realm_id);
    try testing.expectEqualStrings("clinic", w.realm_name);
    try testing.expectEqual(@as(u64, 0), w.cursor);

    const ops = [_]op_mod.Op{
        .{
            .device = .{ .raw = 0xAA },
            .dev_seq = 1,
            .hlc = .{ .wall = 1000, .counter = 0 },
            .kind = .set,
            .collection = "patients",
            .doc = "p1",
            .path = "name",
            .value = .{ .string = "Ada" },
        },
        .{
            .device = .{ .raw = 0xAA },
            .dev_seq = 2,
            .hlc = .{ .wall = 1001, .counter = 0 },
            .kind = .inc,
            .collection = "patients",
            .doc = "p1",
            .path = "visits",
            .value = .{ .int = 2 },
        },
    };
    const pushed = try c.push(ar, &ops);
    try testing.expectEqual(@as(usize, 2), pushed.accepted);
    try testing.expectEqual(@as(usize, 0), pushed.rejected);

    // A repeat push is recognised, not duplicated.
    const again = try c.push(ar, &ops);
    try testing.expectEqual(@as(usize, 0), again.accepted);
    try testing.expectEqual(@as(usize, 2), again.duplicates);

    const doc = (try c.document(ar, "", "patients", "p1")).?;
    try testing.expectEqualStrings("{\"name\":\"Ada\",\"visits\":2}", doc);

    // And the server's own view agrees.
    try testing.expectEqual(@as(usize, 2), store.log.count());
}

test "the wrong token is refused, and so is a missing one" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "auth");
    defer fx.deinit();

    const dir = try fx.sub("server");
    defer a.free(dir);
    var store = try Store.create(a, fx.io, dir, "r", 1000, .{ .sync = .never });
    defer store.close();

    var server = Server.init(a, fx.io, &store, .{ .tcp = "127.0.0.1:0", .token = "right" });
    var running = try Running.bind(&server);
    try running.spawn(fx.io);
    defer running.stop(fx.io);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();

    for ([_][]const u8{ "wrong", "" }) |token| {
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        var c = try connectLocal(a, fx.io, running.port);
        defer c.close();
        const r = c.hello(scratch.allocator(), .{ .raw = 1 }, "x", token, "");
        try testing.expectError(error.PeerRefused, r);
        try testing.expectEqualStrings("token rejected", c.last_error);
    }
}

test "a request before hello is refused" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "order");
    defer fx.deinit();
    const dir = try fx.sub("server");
    defer a.free(dir);
    var store = try Store.create(a, fx.io, dir, "r", 1000, .{ .sync = .never });
    defer store.close();

    var server = Server.init(a, fx.io, &store, .{ .tcp = "127.0.0.1:0" });
    var running = try Running.bind(&server);
    try running.spawn(fx.io);
    defer running.stop(fx.io);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var c = try connectLocal(a, fx.io, running.port);
    defer c.close();
    try testing.expectError(error.PeerRefused, c.pull(arena.allocator(), .{}));
}

test "an anonymous probe may read but never registers or writes" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "probe");
    defer fx.deinit();
    const dir = try fx.sub("server");
    defer a.free(dir);
    var store = try Store.create(a, fx.io, dir, "clinic", 1000, .{ .sync = .never });
    defer store.close();
    _ = try store.write(.set, "", "c", "d", "f", .{ .int = 4 }, 1000);

    var server = Server.init(a, fx.io, &store, .{ .tcp = "127.0.0.1:0" });
    var running = try Running.bind(&server);
    try running.spawn(fx.io);
    defer running.stop(fx.io);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    var c = try connectLocal(a, fx.io, running.port);
    defer c.close();

    const devices_before = store.devices.items.len;
    const w = try c.hello(ar, .zero, "clone-probe", "", "");
    try testing.expectEqual(store.meta.realm_id, w.realm_id);
    try testing.expectEqualStrings("clinic", w.realm_name);

    // Reading is allowed...
    const doc = (try c.document(ar, "", "c", "d")).?;
    try testing.expectEqualStrings("{\"f\":4}", doc);
    const batch = try c.pull(ar, .{ .since = 0 });
    try testing.expectEqual(@as(usize, 1), batch.ops.len);

    // ...writing is not.
    try testing.expectError(error.PeerRefused, c.push(ar, &.{}));
    try testing.expectError(error.PeerRefused, c.ack(ar, 1));

    // And nothing was registered, so the prune horizon is untouched.
    try testing.expectEqual(devices_before, store.devices.items.len);
    try testing.expectEqual(@as(?DeviceRecordType, null), store.deviceRecord(.zero));
}

const DeviceRecordType = store_mod.DeviceRecord;

test "a wrong realm is refused before anything merges" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "realm");
    defer fx.deinit();
    const dir = try fx.sub("server");
    defer a.free(dir);
    var store = try Store.create(a, fx.io, dir, "r", 1000, .{ .sync = .never });
    defer store.close();

    var server = Server.init(a, fx.io, &store, .{ .tcp = "127.0.0.1:0" });
    var running = try Running.bind(&server);
    try running.spawn(fx.io);
    defer running.stop(fx.io);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var c = try connectLocal(a, fx.io, running.port);
    defer c.close();
    try testing.expectError(error.PeerRefused, c.hello(arena.allocator(), .{ .raw = 1 }, "x", "", "dead0000dead0000"));
    try testing.expectEqualStrings("this server serves a different realm", c.last_error);
}

test "an open TCP bind without a token is refused at listen" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "openbind");
    defer fx.deinit();
    const dir = try fx.sub("server");
    defer a.free(dir);
    var store = try Store.create(a, fx.io, dir, "r", 1000, .{ .sync = .never });
    defer store.close();

    var server = Server.init(a, fx.io, &store, .{ .tcp = "0.0.0.0:0" });
    try testing.expectError(error.RefusingOpenBind, server.listen());

    // Loopback without a token is allowed — that is a developer's machine.
    var loopback = Server.init(a, fx.io, &store, .{ .tcp = "127.0.0.1:0" });
    try loopback.listen();
    loopback.deinit();
}

test "a long poll returns as soon as a write lands" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "longpoll");
    defer fx.deinit();
    const dir = try fx.sub("server");
    defer a.free(dir);
    var store = try Store.create(a, fx.io, dir, "r", 1000, .{ .sync = .never });
    defer store.close();

    var server = Server.init(a, fx.io, &store, .{ .tcp = "127.0.0.1:0", .poll_interval_ms = 10 });
    var running = try Running.bind(&server);
    try running.spawn(fx.io);
    defer running.stop(fx.io);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    var c = try connectLocal(a, fx.io, running.port);
    defer c.close();
    _ = try c.hello(ar, .{ .raw = 5 }, "phone", "", "");

    // Nothing to send yet: the poll waits rather than answering empty.
    const started = nowMs(fx.io);
    var writer = try fx.io.concurrent(delayedWrite, .{ &server, fx.io });
    const batch = try c.pull(ar, .{ .since = 0, .wait_ms = 4000, .exclude_self = true });
    writer.await(fx.io);
    const elapsed = nowMs(fx.io) -| started;

    try testing.expectEqual(@as(usize, 1), batch.ops.len);
    try testing.expectEqualStrings("late", batch.ops[0].path);
    // It came back when the write happened, not when the wait expired.
    try testing.expect(elapsed < 3000);

    // An empty poll with no wait answers at once, with the cursor.
    const empty = try c.pull(ar, .{ .since = batch.cursor, .wait_ms = 0 });
    try testing.expectEqual(@as(usize, 0), empty.ops.len);
    try testing.expectEqual(batch.cursor, empty.cursor);
}

fn delayedWrite(server: *Server, io: Io) void {
    io.sleep(.{ .nanoseconds = 150 * std.time.ns_per_ms }, .awake) catch {};
    server.mutex.lockUncancelable(io);
    defer server.mutex.unlock(io);
    _ = server.store.write(.set, "", "c", "d", "late", .{ .int = 1 }, nowMs(io)) catch {};
}

test "a device's ack is recorded and clamped to the server's own log" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "ack");
    defer fx.deinit();
    const dir = try fx.sub("server");
    defer a.free(dir);
    var store = try Store.create(a, fx.io, dir, "r", 1000, .{ .sync = .never });
    defer store.close();
    _ = try store.write(.set, "", "c", "d", "f", .{ .int = 1 }, 1000);

    var server = Server.init(a, fx.io, &store, .{ .tcp = "127.0.0.1:0" });
    var running = try Running.bind(&server);
    try running.spawn(fx.io);
    defer running.stop(fx.io);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    var c = try connectLocal(a, fx.io, running.port);
    defer c.close();
    _ = try c.hello(ar, .{ .raw = 9 }, "phone", "", "");

    try testing.expectEqual(@as(u64, 1), try c.ack(ar, 1));
    // A cursor past our end is clamped, not stored.
    try testing.expectEqual(@as(u64, 1), try c.ack(ar, 9999));
    try testing.expectEqual(@as(u64, 1), store.deviceRecord(.{ .raw = 9 }).?.acked);
    try testing.expectEqualStrings("phone", store.deviceRecord(.{ .raw = 9 }).?.name);
}

test "two realms converge through the server with syncOnce" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "syncnow");
    defer fx.deinit();

    const hub_dir = try fx.sub("hub");
    defer a.free(hub_dir);
    const phone_dir = try fx.sub("phone");
    defer a.free(phone_dir);
    const tablet_dir = try fx.sub("tablet");
    defer a.free(tablet_dir);

    var hub = try Store.create(a, fx.io, hub_dir, "clinic", 1000, .{ .sync = .never });
    defer hub.close();

    // A device realm must share the hub's realm id, which is what `hkm sync
    // clone` does for real; here it is forged directly.
    var phone = try Store.create(a, fx.io, phone_dir, "clinic", 1000, .{ .sync = .never });
    defer phone.close();
    phone.meta.realm_id = hub.meta.realm_id;
    var tablet = try Store.create(a, fx.io, tablet_dir, "clinic", 1000, .{ .sync = .never });
    defer tablet.close();
    tablet.meta.realm_id = hub.meta.realm_id;

    var server = Server.init(a, fx.io, &hub, .{ .tcp = "127.0.0.1:0", .token = "t" });
    var running = try Running.bind(&server);
    try running.spawn(fx.io);
    defer running.stop(fx.io);

    // Both devices write offline, to the same field and to a shared counter.
    _ = try phone.write(.set, "", "patients", "p1", "name", .{ .string = "from-phone" }, 2000);
    _ = try phone.write(.inc, "", "patients", "p1", "visits", .{ .int = 1 }, 2001);
    _ = try tablet.write(.set, "", "patients", "p1", "name", .{ .string = "from-tablet" }, 3000);
    _ = try tablet.write(.inc, "", "patients", "p1", "visits", .{ .int = 1 }, 3001);

    // Phone syncs, then tablet, then phone again.
    {
        var c = try connectLocal(a, fx.io, running.port);
        defer c.close();
        const r = try client_mod.syncOnce(a, &phone, &c, "hub", "t", "phone", 4000);
        try testing.expectEqual(@as(usize, 2), r.pushed);
        try testing.expectEqual(@as(usize, 0), r.pulled);
    }
    {
        var c = try connectLocal(a, fx.io, running.port);
        defer c.close();
        const r = try client_mod.syncOnce(a, &tablet, &c, "hub", "t", "tablet", 5000);
        try testing.expectEqual(@as(usize, 2), r.pushed);
        try testing.expectEqual(@as(usize, 2), r.pulled);
    }
    {
        var c = try connectLocal(a, fx.io, running.port);
        defer c.close();
        const r = try client_mod.syncOnce(a, &phone, &c, "hub", "t", "phone", 6000);
        try testing.expectEqual(@as(usize, 0), r.pushed);
        try testing.expectEqual(@as(usize, 2), r.pulled);
    }

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const on_hub = (try hub.documentJson(ar, "", "patients", "p1")).?;
    const on_phone = (try phone.documentJson(ar, "", "patients", "p1")).?;
    const on_tablet = (try tablet.documentJson(ar, "", "patients", "p1")).?;

    // All three agree; the later name won; NEITHER increment was lost.
    try testing.expectEqualStrings(on_hub, on_phone);
    try testing.expectEqualStrings(on_hub, on_tablet);
    try testing.expectEqualStrings("{\"name\":\"from-tablet\",\"visits\":2}", on_hub);

    // A second sync is a TRUE no-op: nothing sent, nothing received, and
    // nothing re-offered as a duplicate either. The duplicate count is the
    // part that matters — a sync that keeps re-uploading what it last pulled
    // still converges, and still costs the whole log in bandwidth every time.
    {
        var c = try connectLocal(a, fx.io, running.port);
        defer c.close();
        const r = try client_mod.syncOnce(a, &phone, &c, "hub", "t", "phone", 7000);
        try testing.expectEqual(@as(usize, 0), r.pushed);
        try testing.expectEqual(@as(usize, 0), r.pulled);
        try testing.expectEqual(@as(usize, 0), r.push_duplicates);
    }
}

test "an ordinary sync moves the server's prune horizon" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "horizon");
    defer fx.deinit();
    const hub_dir = try fx.sub("hub");
    defer a.free(hub_dir);
    const dev_dir = try fx.sub("dev");
    defer a.free(dev_dir);

    var hub = try Store.create(a, fx.io, hub_dir, "r", 1000, .{ .sync = .never });
    defer hub.close();
    var dev = try Store.create(a, fx.io, dev_dir, "r", 1000, .{ .sync = .never });
    defer dev.close();
    try dev.adoptRealm(hub.meta.realm_id);

    var server = Server.init(a, fx.io, &hub, .{ .tcp = "127.0.0.1:0" });
    var running = try Running.bind(&server);
    try running.spawn(fx.io);
    defer running.stop(fx.io);

    // The device pushes and has nothing to pull — the case where a client that
    // only acknowledges non-empty batches leaves the horizon at zero for ever.
    _ = try dev.write(.set, "", "c", "d", "f", .{ .int = 1 }, 2000);
    {
        var c = try connectLocal(a, fx.io, running.port);
        defer c.close();
        _ = try client_mod.syncOnce(a, &dev, &c, "hub", "", "dev", 3000);
    }
    try testing.expectEqual(hub.log.lastSeq(), hub.pruneHorizon());
    try testing.expect(hub.pruneHorizon() > 0);
}

test "a device pointed at the wrong realm refuses to merge" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "wrongrealm");
    defer fx.deinit();
    const hub_dir = try fx.sub("hub");
    defer a.free(hub_dir);
    const dev_dir = try fx.sub("dev");
    defer a.free(dev_dir);

    var hub = try Store.create(a, fx.io, hub_dir, "one", 1000, .{ .sync = .never });
    defer hub.close();
    var dev = try Store.create(a, fx.io, dev_dir, "two", 1000, .{ .sync = .never });
    defer dev.close();
    _ = try dev.write(.set, "", "c", "d", "f", .{ .int = 1 }, 2000);

    var server = Server.init(a, fx.io, &hub, .{ .tcp = "127.0.0.1:0" });
    var running = try Running.bind(&server);
    try running.spawn(fx.io);
    defer running.stop(fx.io);

    var c = try connectLocal(a, fx.io, running.port);
    defer c.close();
    try testing.expectError(error.RealmMismatch, client_mod.syncOnce(a, &dev, &c, "hub", "", "dev", 3000));
    // Nothing crossed over.
    try testing.expectEqual(@as(usize, 0), hub.log.count());
}

test "the same protocol works over a WebSocket" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "ws");
    defer fx.deinit();
    const dir = try fx.sub("server");
    defer a.free(dir);
    var store = try Store.create(a, fx.io, dir, "r", 1000, .{ .sync = .never });
    defer store.close();
    _ = try store.write(.set, "", "c", "d", "f", .{ .int = 7 }, 1000);

    var server = Server.init(a, fx.io, &store, .{ .tcp = "127.0.0.1:0" });
    var running = try Running.bind(&server);
    try running.spawn(fx.io);
    defer running.stop(fx.io);

    const addr = try net.IpAddress.parse("127.0.0.1", running.port);
    const stream = try addr.connect(fx.io, .{ .mode = .stream });
    defer stream.close(fx.io);

    var wbuf: [4096]u8 = undefined;
    var w = stream.writer(fx.io, &wbuf);
    try w.interface.writeAll(
        "GET /sync HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\n" ++
            "Connection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" ++
            "Sec-WebSocket-Version: 13\r\n\r\n",
    );
    try w.interface.flush();

    var inbuf: std.ArrayList(u8) = .empty;
    defer inbuf.deinit(a);

    // The 101, then the protocol inside frames.
    while (std.mem.indexOf(u8, inbuf.items, "\r\n\r\n") == null) {
        var chunk: [4096]u8 = undefined;
        var data: [1][]u8 = .{&chunk};
        const n = try stream.read(fx.io, &data);
        try testing.expect(n > 0);
        try inbuf.appendSlice(a, chunk[0..n]);
    }
    try testing.expect(std.mem.startsWith(u8, inbuf.items, "HTTP/1.1 101 "));
    try testing.expect(std.mem.indexOf(u8, inbuf.items, "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=") != null);
    const head_end = std.mem.indexOf(u8, inbuf.items, "\r\n\r\n").? + 4;
    const rest = inbuf.items[head_end..];
    std.mem.copyForwards(u8, inbuf.items[0..rest.len], rest);
    inbuf.shrinkRetainingCapacity(rest.len);

    // A masked text frame per message, as a browser would send.
    try sendMaskedText(a, fx.io, stream, "{\"t\":\"hello\",\"device\":\"00000000000000ab\",\"name\":\"browser\"}");
    const welcome = try readFrameText(a, fx.io, stream, &inbuf);
    defer a.free(welcome);
    try testing.expect(std.mem.indexOf(u8, welcome, "\"t\":\"welcome\"") != null);

    try sendMaskedText(a, fx.io, stream, "{\"t\":\"doc\",\"collection\":\"c\",\"doc\":\"d\"}");
    const docval = try readFrameText(a, fx.io, stream, &inbuf);
    defer a.free(docval);
    try testing.expect(std.mem.indexOf(u8, docval, "\"f\":7") != null);

    // A ping is answered with a pong frame, not with protocol.
    try sendFrame(a, fx.io, stream, .ping, "hi");
    const pong = try readFrame(a, fx.io, stream, &inbuf);
    defer a.free(pong.payload);
    try testing.expectEqual(ws.Opcode.pong, pong.opcode);
    try testing.expectEqualStrings("hi", pong.payload);
}

fn sendMaskedText(a: std.mem.Allocator, io: Io, stream: net.Stream, text: []const u8) !void {
    return sendFrame(a, io, stream, .text, text);
}

fn sendFrame(a: std.mem.Allocator, io: Io, stream: net.Stream, opcode: ws.Opcode, payload: []const u8) !void {
    var frame: std.ArrayList(u8) = .empty;
    defer frame.deinit(a);
    const mask = [4]u8{ 0xA1, 0xB2, 0xC3, 0xD4 };
    try frame.append(a, 0x80 | @as(u8, @backingInt(opcode)));
    if (payload.len < 126) {
        try frame.append(a, 0x80 | @as(u8, @intCast(payload.len)));
    } else {
        try frame.append(a, 0x80 | 126);
        var b: [2]u8 = undefined;
        std.mem.writeInt(u16, &b, @intCast(payload.len), .big);
        try frame.appendSlice(a, &b);
    }
    try frame.appendSlice(a, &mask);
    for (payload, 0..) |ch, i| try frame.append(a, ch ^ mask[i % 4]);

    var wbuf: [64 * 1024]u8 = undefined;
    var w = stream.writer(io, &wbuf);
    try w.interface.writeAll(frame.items);
    try w.interface.flush();
}

const ReadFrame = struct { opcode: ws.Opcode, payload: []u8 };

fn readFrame(a: std.mem.Allocator, io: Io, stream: net.Stream, buf: *std.ArrayList(u8)) !ReadFrame {
    while (true) {
        if (buf.items.len >= 2) {
            const b1 = buf.items[1];
            // Server frames are never masked, so the length is where it looks.
            var len: usize = b1 & 0x7f;
            var at: usize = 2;
            if (len == 126) {
                if (buf.items.len < 4) {
                    _ = try fillFrom(a, io, stream, buf);
                    continue;
                }
                len = std.mem.readInt(u16, buf.items[2..4], .big);
                at = 4;
            }
            if (buf.items.len >= at + len) {
                const opcode: ws.Opcode = @fromBackingInt(@intCast(buf.items[0] & 0x0f));
                const payload = try a.dupe(u8, buf.items[at .. at + len]);
                const rest = buf.items[at + len ..];
                std.mem.copyForwards(u8, buf.items[0..rest.len], rest);
                buf.shrinkRetainingCapacity(rest.len);
                return .{ .opcode = opcode, .payload = payload };
            }
        }
        _ = try fillFrom(a, io, stream, buf);
    }
}

fn readFrameText(a: std.mem.Allocator, io: Io, stream: net.Stream, buf: *std.ArrayList(u8)) ![]u8 {
    const f = try readFrame(a, io, stream, buf);
    return f.payload;
}

fn fillFrom(a: std.mem.Allocator, io: Io, stream: net.Stream, buf: *std.ArrayList(u8)) !usize {
    var chunk: [16 * 1024]u8 = undefined;
    var data: [1][]u8 = .{&chunk};
    const n = try stream.read(io, &data);
    if (n == 0) return error.ConnectionClosed;
    try buf.appendSlice(a, chunk[0..n]);
    return n;
}

test "a unix socket serves the same protocol" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "unix");
    defer fx.deinit();
    const dir = try fx.sub("server");
    defer a.free(dir);
    const sock = try fx.sub("s.sock");
    defer a.free(sock);

    var store = try Store.create(a, fx.io, dir, "r", 1000, .{ .sync = .never });
    defer store.close();
    _ = try store.write(.set, "", "c", "d", "f", .{ .int = 3 }, 1000);

    var server = Server.init(a, fx.io, &store, .{ .socket_path = sock });
    try server.listen();
    var group: Io.Group = .init;
    try group.concurrent(fx.io, runServer, .{&server});
    defer {
        server.stopping = true;
        server.deinit();
        group.cancel(fx.io);
        group.await(fx.io) catch {};
    }

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    var c = try client_mod.Client.connect(a, fx.io, .{ .unix = sock });
    defer c.close();
    _ = try c.hello(ar, .{ .raw = 1 }, "local", "", "");
    try c.ping(ar);
    const doc = (try c.document(ar, "", "c", "d")).?;
    try testing.expectEqualStrings("{\"f\":3}", doc);
}

test "a connection survives a message larger than its buffer ceiling" {
    // The oversized path is its own branch: the per-connection buffers are
    // handed back rather than retained, and the first attempt at that called
    // shrinkAndFree with a capacity where it wanted a length — which asserts,
    // and took the whole server down on the first big push. A message safely
    // over `big_buffer_bytes`, followed by an ordinary one on the SAME
    // connection, is what distinguishes a connection that trimmed its buffers
    // from one that died doing it.
    const a = testing.allocator;
    var fx = try Fixture.create(a, "bigmsg");
    defer fx.deinit();
    const dir = try fx.sub("server");
    defer a.free(dir);
    var store = try Store.create(a, fx.io, dir, "r", 1000, .{ .sync = .never });
    defer store.close();

    var server = Server.init(a, fx.io, &store, .{ .tcp = "127.0.0.1:0" });
    var running = try Running.bind(&server);
    try running.spawn(fx.io);
    defer running.stop(fx.io);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    var c = try connectLocal(a, fx.io, running.port);
    defer c.close();
    _ = try c.hello(ar, .{ .raw = 1 }, "x", "", "");

    // A pull whose partition name alone is four times the trim ceiling.
    const blob = try a.alloc(u8, 4 * big_buffer_bytes);
    defer a.free(blob);
    @memset(blob, 'a');
    const batch = try c.pull(ar, .{ .since = 0, .limit = 1, .partition = blob });
    try testing.expectEqual(@as(usize, 0), batch.ops.len);

    // Still alive, still answering, on the same connection.
    try c.ping(ar);
}

test "a malformed line is answered, not fatal" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "malformed");
    defer fx.deinit();
    const dir = try fx.sub("server");
    defer a.free(dir);
    var store = try Store.create(a, fx.io, dir, "r", 1000, .{ .sync = .never });
    defer store.close();

    var server = Server.init(a, fx.io, &store, .{ .tcp = "127.0.0.1:0" });
    var running = try Running.bind(&server);
    try running.spawn(fx.io);
    defer running.stop(fx.io);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    var c = try connectLocal(a, fx.io, running.port);
    defer c.close();
    _ = try c.hello(ar, .{ .raw = 1 }, "x", "", "");

    try c.sendLine("}{ this is not json\n");
    // The error comes back...
    try testing.expectError(error.PeerRefused, c.ping(ar));
    // ...and the connection still works.
    try c.ping(ar);
}

test "a crafted logical counter is rejected and the server lives" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "crafted-ctr");
    defer fx.deinit();
    const dir = try fx.sub("server");
    defer a.free(dir);
    var store = try Store.create(a, fx.io, dir, "r", 1000, .{ .sync = .never });
    defer store.close();

    var server = Server.init(a, fx.io, &store, .{ .tcp = "127.0.0.1:0" });
    var running = try Running.bind(&server);
    try running.spawn(fx.io);
    defer running.stop(fx.io);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    var c = try connectLocal(a, fx.io, running.port);
    defer c.close();
    _ = try c.hello(ar, .{ .raw = 1 }, "x", "", "");

    // `ctr` at the top of a u32, with a wall inside the drift ceiling. The
    // merge arithmetic did `counter + 1` on it and the process died with
    // `panic: integer overflow`, taking every other device's sync with it.
    const crafted: op_mod.Op = .{
        .device = .{ .raw = 1 },
        .dev_seq = 1,
        .hlc = .{ .wall = nowMs(fx.io), .counter = std.math.maxInt(u32) },
        .kind = .set,
        .collection = "c",
        .doc = "d",
        .path = "f",
        .value = .{ .int = 1 },
    };
    const pushed = try c.push(ar, &.{crafted});
    try testing.expectEqual(@as(usize, 0), pushed.accepted);
    try testing.expectEqual(@as(usize, 1), pushed.rejected);
    // Still answering, and nothing reached the log.
    try c.ping(ar);
    try testing.expectEqual(@as(usize, 0), store.log.count());
}

test "a partition token grants exactly one partition" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "scoped-token");
    defer fx.deinit();
    const dir = try fx.sub("server");
    defer a.free(dir);
    var store = try Store.create(a, fx.io, dir, "r", 1000, .{ .sync = .never });
    defer store.close();
    _ = try store.write(.set, "tenantA", "patients", "p1", "ssn", .{ .string = "AAA" }, 1001);
    _ = try store.write(.set, "tenantB", "patients", "p1", "ssn", .{ .string = "BBB" }, 1002);

    var server = Server.init(a, fx.io, &store, .{
        .tcp = "127.0.0.1:0",
        .partition_tokens = &.{
            .{ .partition = "tenantA", .token = "secretA" },
            .{ .partition = "tenantB", .token = "secretB" },
        },
    });
    var running = try Running.bind(&server);
    try running.spawn(fx.io);
    defer running.stop(fx.io);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    var c = try connectLocal(a, fx.io, running.port);
    defer c.close();
    _ = try c.hello(ar, .{ .raw = 7 }, "tenantA-device", "secretA", "");

    // Its own partition: served.
    const mine = (try c.document(ar, "tenantA", "patients", "p1")).?;
    try testing.expectEqualStrings("{\"ssn\":\"AAA\"}", mine);

    // Another tenant's: refused. Scoping the fold stopped the two documents
    // mixing, but only the token stops a device simply ASKING for the other
    // one — a client picks the partition it names.
    try testing.expectError(error.PeerRefused, c.document(ar, "tenantB", "patients", "p1"));
    try testing.expectError(error.PeerRefused, c.pull(ar, .{ .since = 0, .partition = "tenantB" }));

    // Writing outside the scope is refused too, and refused as a whole: one
    // op out of place rejects the push rather than half-applying it.
    const trespass: op_mod.Op = .{
        .device = .{ .raw = 7 },
        .dev_seq = 1,
        .hlc = .{ .wall = nowMs(fx.io), .counter = 0 },
        .kind = .set,
        .partition = "tenantB",
        .collection = "patients",
        .doc = "p9",
        .path = "f",
        .value = .{ .int = 1 },
    };
    try testing.expectError(error.PeerRefused, c.push(ar, &.{trespass}));

    // A wrong token gets nothing at all.
    var intruder = try connectLocal(a, fx.io, running.port);
    defer intruder.close();
    try testing.expectError(error.PeerRefused, intruder.hello(ar, .{ .raw = 8 }, "x", "guess", ""));
}

test "constant-time comparison still compares" {
    try testing.expect(constantTimeEql("abc", "abc"));
    try testing.expect(!constantTimeEql("abc", "abd"));
    try testing.expect(!constantTimeEql("abc", "ab"));
    try testing.expect(constantTimeEql("", ""));
}

test "listen addresses parse the shapes an operator types" {
    try testing.expectEqual(@as(u16, 9777), (try parseListenAddress("127.0.0.1:9777")).getPort());
    try testing.expectEqual(@as(u16, 1234), (try parseListenAddress(":1234")).getPort());
    try testing.expect(isLoopback(try parseListenAddress("127.0.0.1:1")));
    try testing.expect(isLoopback(try parseListenAddress("[::1]:1")));
    try testing.expect(!isLoopback(try parseListenAddress("0.0.0.0:1")));
    try testing.expect(!isLoopback(try parseListenAddress("10.1.2.3:1")));
}

// ─────────────────── rooms, transports and consumer groups ───────────────────

fn connectAs(
    a: std.mem.Allocator,
    io: Io,
    port: u16,
    transport: client_mod.Transport,
) !client_mod.Client {
    return client_mod.Client.connectWith(
        a,
        io,
        .{ .tcp = .{ .host = "127.0.0.1", .port = port } },
        .{ .transport = transport },
    );
}

/// One raw HTTP request/response exchange, for the cases a typed client
/// cannot express — a wrong path, a refused origin, a 404.
fn httpExchange(
    a: std.mem.Allocator,
    io: Io,
    port: u16,
    request: []const u8,
) ![]u8 {
    var stream = try (try net.IpAddress.parse("127.0.0.1", port)).connect(io, .{ .mode = .stream });
    defer stream.close(io);
    {
        var wbuf: [8 * 1024]u8 = undefined;
        var w = stream.writer(io, &wbuf);
        try w.interface.writeAll(request);
        try w.interface.flush();
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    while (true) {
        var chunk: [8 * 1024]u8 = undefined;
        var data: [1][]u8 = .{&chunk};
        const n = stream.read(io, &data) catch break;
        if (n == 0) break;
        try out.appendSlice(a, chunk[0..n]);
        if (http.parseResponse(out.items) catch null) |r| {
            if (out.items.len >= r.totalLen()) break;
        }
    }
    return out.toOwnedSlice(a);
}

test "a device reconciles over HTTP and goes live over a WebSocket" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "transports");
    defer fx.deinit();
    const hub_dir = try fx.sub("hub");
    defer a.free(hub_dir);
    const dev_dir = try fx.sub("dev");
    defer a.free(dev_dir);

    var hub = try Store.create(a, fx.io, hub_dir, "r", 1000, .{ .sync = .never });
    defer hub.close();
    var dev = try Store.create(a, fx.io, dev_dir, "r", 1000, .{ .sync = .never });
    defer dev.close();
    try dev.adoptRealm(hub.meta.realm_id);

    // What the device missed while it was offline, and what it wrote offline.
    _ = try hub.write(.set, "acme.clinic.triage", "patients", "p-1", "bp", .{ .int = 128 }, 2000);
    _ = try dev.write(.set, "acme.clinic.triage", "patients", "p-2", "bp", .{ .int = 90 }, 2000);

    var server = Server.init(a, fx.io, &hub, .{ .tcp = "127.0.0.1:0" });
    var running = try Running.bind(&server);
    try running.spawn(fx.io);
    defer running.stop(fx.io);

    const rooms = [_][]const u8{"acme.clinic.triage"};
    var report = try client_mod.syncAndFollow(a, fx.io, &dev, .{
        .tcp = .{ .host = "127.0.0.1", .port = running.port },
    }, "hub", .{
        .name = "handset",
        .rooms = &rooms,
        .scope = "acme.clinic",
        .deep = true,
        .wait_ms = 0,
        // One live pull, so the loop ends on its own.
        .max_cycles = 1,
    });
    defer report.deinit(a);

    // Phase one really moved both directions.
    try testing.expectEqual(@as(usize, 1), report.reconcile.pushed);
    try testing.expectEqual(@as(usize, 1), report.reconcile.pulled);
    // Phase two really upgraded — not fell back.
    try testing.expectEqual(client_mod.Transport.websocket, report.live_transport);
    try testing.expect(report.went_live);
    try testing.expectEqual(@as(usize, 1), report.cycles);

    // And the device holds the hub's write, in the right room.
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const json = (try dev.documentJson(arena.allocator(), "acme.clinic.triage", "patients", "p-1")).?;
    try testing.expect(std.mem.indexOf(u8, json, "128") != null);
}

test "the HTTP bridge answers one request with every reply, and nothing else" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "httpbridge");
    defer fx.deinit();
    const dir = try fx.sub("realm");
    defer a.free(dir);

    var store = try Store.create(a, fx.io, dir, "r", 1000, .{ .sync = .never });
    defer store.close();
    _ = try store.write(.set, "", "c", "d", "f", .{ .int = 7 }, 2000);

    var server = Server.init(a, fx.io, &store, .{ .tcp = "127.0.0.1:0" });
    var running = try Running.bind(&server);
    try running.spawn(fx.io);
    defer running.stop(fx.io);

    // Three messages, one POST, three reply lines in order.
    const body =
        "{\"t\":\"hello\",\"device\":\"00000000000000a1\"}\n" ++
        "{\"t\":\"pull\",\"since\":0,\"limit\":10}\n" ++
        "{\"t\":\"ping\"}\n";
    const request = try std.fmt.allocPrint(
        a,
        "POST /sync HTTP/1.1\r\nHost: x\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}",
        .{ body.len, body },
    );
    defer a.free(request);

    const raw = try httpExchange(a, fx.io, running.port, request);
    defer a.free(raw);
    const head = (try http.parseResponse(raw)).?;
    try testing.expectEqual(@as(u16, 200), head.status);
    const reply = raw[head.head_len..head.totalLen()];

    var lines = std.mem.tokenizeScalar(u8, reply, '\n');
    try testing.expect(std.mem.indexOf(u8, lines.next().?, "\"t\":\"welcome\"") != null);
    const batch = lines.next().?;
    try testing.expect(std.mem.indexOf(u8, batch, "\"t\":\"batch\"") != null);
    try testing.expect(std.mem.indexOf(u8, batch, "\"f\"") != null);
    try testing.expect(std.mem.indexOf(u8, lines.next().?, "\"t\":\"pong\"") != null);
    try testing.expect(lines.next() == null);

    // The health endpoint answers before any token, and says nothing about
    // what is in the realm.
    const health = try httpExchange(
        a,
        fx.io,
        running.port,
        "GET /healthz HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n",
    );
    defer a.free(health);
    try testing.expect(std.mem.indexOf(u8, health, "\"ok\":true") != null);
    try testing.expect(std.mem.indexOf(u8, health, "\"ops\":1") != null);

    // An unknown path is a 404, not a hang and not a protocol error.
    const missing = try httpExchange(
        a,
        fx.io,
        running.port,
        "GET /admin HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n",
    );
    defer a.free(missing);
    try testing.expect(std.mem.startsWith(u8, missing, "HTTP/1.1 404"));
}

test "a page cannot reach the HTTP bridge from an origin the operator did not name" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "httporigin");
    defer fx.deinit();
    const dir = try fx.sub("realm");
    defer a.free(dir);

    var store = try Store.create(a, fx.io, dir, "r", 1000, .{ .sync = .never });
    defer store.close();

    const allowed = [_][]const u8{"https://app.example.com"};
    var server = Server.init(a, fx.io, &store, .{
        .tcp = "127.0.0.1:0",
        .allowed_origins = &allowed,
    });
    var running = try Running.bind(&server);
    try running.spawn(fx.io);
    defer running.stop(fx.io);

    const refused = try httpExchange(
        a,
        fx.io,
        running.port,
        "GET /healthz HTTP/1.1\r\nHost: x\r\nOrigin: https://evil.example.com\r\nConnection: close\r\n\r\n",
    );
    defer a.free(refused);
    try testing.expect(std.mem.startsWith(u8, refused, "HTTP/1.1 403"));

    // The named origin gets through, and gets the one header that lets a
    // browser actually read the answer.
    const ok = try httpExchange(
        a,
        fx.io,
        running.port,
        "GET /healthz HTTP/1.1\r\nHost: x\r\nOrigin: https://app.example.com\r\nConnection: close\r\n\r\n",
    );
    defer a.free(ok);
    try testing.expect(std.mem.startsWith(u8, ok, "HTTP/1.1 200"));
    try testing.expect(std.mem.indexOf(u8, ok, "Access-Control-Allow-Origin: https://app.example.com") != null);
}

test "one deep subscription covers every room in a project" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "deepsub");
    defer fx.deinit();
    const dir = try fx.sub("realm");
    defer a.free(dir);

    var store = try Store.create(a, fx.io, dir, "r", 1000, .{ .sync = .never });
    defer store.close();
    _ = try store.write(.set, "acme.clinic.triage", "c", "d1", "f", .{ .int = 1 }, 2000);
    _ = try store.write(.set, "acme.clinic.waiting", "c", "d2", "f", .{ .int = 2 }, 2000);
    _ = try store.write(.set, "acme.billing.queue", "c", "d3", "f", .{ .int = 3 }, 2000);
    // The near miss: a different group whose name starts with the same bytes.
    _ = try store.write(.set, "acme-corp.clinic.triage", "c", "d4", "f", .{ .int = 4 }, 2000);

    var server = Server.init(a, fx.io, &store, .{ .tcp = "127.0.0.1:0" });
    var running = try Running.bind(&server);
    try running.spawn(fx.io);
    defer running.stop(fx.io);

    var c = try connectLocal(a, fx.io, running.port);
    defer c.close();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    _ = try c.hello(ar, .{ .raw = 0xb1 }, "r", "", "");

    // Deep: both rooms of the project, and neither of the other two scopes.
    const deep = try c.pull(ar, .{ .since = 0, .limit = 100, .partition = "acme.clinic", .deep = true });
    try testing.expectEqual(@as(usize, 2), deep.ops.len);

    // Shallow: the project scope itself holds nothing.
    const shallow = try c.pull(ar, .{ .since = 0, .limit = 100, .partition = "acme.clinic", .deep = false });
    try testing.expectEqual(@as(usize, 0), shallow.ops.len);

    // One room exactly.
    const one = try c.pull(ar, .{ .since = 0, .limit = 100, .partition = "acme.clinic.triage" });
    try testing.expectEqual(@as(usize, 1), one.ops.len);

    // The whole group — three rooms, and NOT `acme-corp`.
    const group = try c.pull(ar, .{ .since = 0, .limit = 100, .partition = "acme", .deep = true });
    try testing.expectEqual(@as(usize, 3), group.ops.len);
}

test "a group token reaches every room beneath it and none beside it" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "grouptoken");
    defer fx.deinit();
    const dir = try fx.sub("realm");
    defer a.free(dir);

    var store = try Store.create(a, fx.io, dir, "r", 1000, .{ .sync = .never });
    defer store.close();
    _ = try store.write(.set, "acme.clinic.triage", "c", "mine", "f", .{ .string = "ours" }, 2000);
    _ = try store.write(.set, "acme-corp.clinic.triage", "c", "theirs", "f", .{ .string = "not ours" }, 2000);

    const tokens = [_]PartitionToken{.{ .partition = "acme", .token = "acme-secret" }};
    var server = Server.init(a, fx.io, &store, .{
        .tcp = "127.0.0.1:0",
        .token = "realm-secret",
        .partition_tokens = &tokens,
    });
    var running = try Running.bind(&server);
    try running.spawn(fx.io);
    defer running.stop(fx.io);

    var c = try connectLocal(a, fx.io, running.port);
    defer c.close();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    _ = try c.hello(ar, .{ .raw = 0xb2 }, "r", "acme-secret", "");

    // A room three levels down, granted by a token one level up.
    const mine = try c.document(ar, "acme.clinic.triage", "c", "mine");
    try testing.expect(mine != null);

    // The lookalike group is refused — the whole point of matching on segment
    // boundaries rather than on bytes.
    try testing.expectError(error.PeerRefused, c.document(ar, "acme-corp.clinic.triage", "c", "theirs"));
    try testing.expect(std.mem.indexOf(u8, c.last_error, "scope") != null);
}

test "who reports the devices in a room, and only the ones a token may see" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "presence");
    defer fx.deinit();
    const dir = try fx.sub("realm");
    defer a.free(dir);

    var store = try Store.create(a, fx.io, dir, "r", 1000, .{ .sync = .never });
    defer store.close();

    const tokens = [_]PartitionToken{.{ .partition = "acme", .token = "acme-secret" }};
    var server = Server.init(a, fx.io, &store, .{
        .tcp = "127.0.0.1:0",
        .token = "realm-secret",
        .partition_tokens = &tokens,
    });
    var running = try Running.bind(&server);
    try running.spawn(fx.io);
    defer running.stop(fx.io);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    // Two handsets in one room, over two different transports.
    var one = try connectAs(a, fx.io, running.port, .line);
    defer one.close();
    _ = try one.hello(ar, .{ .raw = 0xaa1 }, "nurse", "realm-secret", "");
    const j1 = try one.join(ar, &[_][]const u8{"acme.clinic.triage"});
    try testing.expectEqual(@as(usize, 1), j1.online);

    var two = try connectAs(a, fx.io, running.port, .websocket);
    defer two.close();
    _ = try two.hello(ar, .{ .raw = 0xaa2 }, "doctor", "realm-secret", "");
    const j2 = try two.join(ar, &[_][]const u8{"acme.clinic.triage"});
    try testing.expectEqual(@as(usize, 2), j2.online);

    // A third, in a different tenant entirely.
    var three = try connectAs(a, fx.io, running.port, .line);
    defer three.close();
    _ = try three.hello(ar, .{ .raw = 0xaa3 }, "other", "realm-secret", "");
    _ = try three.join(ar, &[_][]const u8{"beta.clinic.triage"});

    const in_room = try one.who(ar, "acme.clinic.triage", true);
    try testing.expectEqual(@as(usize, 2), in_room.len);
    var saw_ws = false;
    for (in_room) |p| {
        if (std.mem.eql(u8, p.transport, "ws")) saw_ws = true;
    }
    try testing.expect(saw_ws);

    // The whole realm, from a realm-token connection: all three.
    const everywhere = try one.who(ar, "", true);
    try testing.expectEqual(@as(usize, 3), everywhere.len);

    // A tenant-scoped connection asking the same question sees only its own
    // tenant's devices — a device id is a write identity, so a cross-tenant
    // roster is a list of who to impersonate.
    var scoped = try connectAs(a, fx.io, running.port, .line);
    defer scoped.close();
    _ = try scoped.hello(ar, .{ .raw = 0xaa4 }, "tenant-app", "acme-secret", "");
    _ = try scoped.join(ar, &[_][]const u8{"acme.clinic.triage"});
    const theirs = try scoped.who(ar, "", true);
    try testing.expectEqual(@as(usize, 3), theirs.len);
    for (theirs) |p| try testing.expect(p.device.raw != 0xaa3);

    // And a disconnect withdraws the presence rather than leaving a ghost.
    three.close();
    var settle: usize = 0;
    while (settle < 50) : (settle += 1) {
        const now = try one.who(ar, "", true);
        if (now.len == 3) break;
        fx.io.sleep(.{ .nanoseconds = 10 * std.time.ns_per_ms }, .awake) catch {};
    }
    const after = try one.who(ar, "", true);
    try testing.expectEqual(@as(usize, 3), after.len);
}

test "a partition token can actually SYNC, and only its own subtree" {
    // THE REGRESSION THIS GUARDS
    //
    // `--partition-token acme:secret` exists so one tenant can hold one
    // secret. It could not be used to sync: `syncOnce` and its one-way halves
    // pull with no partition at all — meaning the whole realm — and a scoped
    // connection asking for the whole realm was refused `out_of_scope` on its
    // first pull. `hkm sync now`, `push` and `pull` all failed with "this
    // token does not grant that scope", and the CLI had no flag that would
    // have named the scope for them. `onWho` already mapped an empty scope to
    // the granted subtree; `onPull` did not.
    const a = testing.allocator;
    var fx = try Fixture.create(a, "scopedsync");
    defer fx.deinit();

    const hub_dir = try fx.sub("hub");
    defer a.free(hub_dir);
    const tenant_dir = try fx.sub("tenant");
    defer a.free(tenant_dir);

    var hub = try Store.create(a, fx.io, hub_dir, "clinic", 1000, .{ .sync = .never });
    defer hub.close();
    var tenant = try Store.create(a, fx.io, tenant_dir, "clinic", 1000, .{ .sync = .never });
    defer tenant.close();
    tenant.meta.realm_id = hub.meta.realm_id;

    // One document in acme's subtree, one in beta's, one with no scope at all.
    _ = try hub.write(.set, "acme.web.lobby", "notes", "n1", "body", .{ .string = "ours" }, 2000);
    _ = try hub.write(.set, "beta.web.lobby", "notes", "n2", "body", .{ .string = "theirs" }, 2001);
    _ = try hub.write(.set, "", "app", "settings", "theme", .{ .string = "dark" }, 2002);

    const tokens = [_]PartitionToken{.{ .partition = "acme", .token = "acme-secret" }};
    var server = Server.init(a, fx.io, &hub, .{
        .tcp = "127.0.0.1:0",
        .token = "realm-secret",
        .partition_tokens = &tokens,
    });
    var running = try Running.bind(&server);
    try running.spawn(fx.io);
    defer running.stop(fx.io);

    {
        var c = try connectLocal(a, fx.io, running.port);
        defer c.close();
        var r = try client_mod.syncOnce(a, &tenant, &c, "hub", "acme-secret", "tenant", 3000);
        defer r.deinit(a);
        // It synced at all — this is the assertion that used to fail outright.
        try testing.expectEqual(@as(usize, 0), r.pull_rejected);
        try testing.expectEqual(@as(usize, 1), r.pulled);
    }

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    // Its own subtree arrived.
    const ours = (try tenant.documentJson(ar, "acme.web.lobby", "notes", "n1")).?;
    try testing.expectEqualStrings("{\"body\":\"ours\"}", ours);
    // The other tenant's did not, and neither did the unscoped realm data:
    // an empty scope means "my subtree", never "everything".
    try testing.expectEqual(@as(?[]const u8, null), try tenant.documentJson(ar, "beta.web.lobby", "notes", "n2"));
    try testing.expectEqual(@as(?[]const u8, null), try tenant.documentJson(ar, "", "app", "settings"));

    // And the realm token still gets the whole realm.
    const whole_dir = try fx.sub("whole");
    defer a.free(whole_dir);
    var whole = try Store.create(a, fx.io, whole_dir, "clinic", 1000, .{ .sync = .never });
    defer whole.close();
    whole.meta.realm_id = hub.meta.realm_id;
    {
        var c = try connectLocal(a, fx.io, running.port);
        defer c.close();
        var r = try client_mod.syncOnce(a, &whole, &c, "hub", "realm-secret", "admin", 3000);
        defer r.deinit(a);
        try testing.expectEqual(@as(usize, 3), r.pulled);
    }
}

test "an anonymous reader is not a device, and does not show up in who" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "anonpresence");
    defer fx.deinit();
    const dir = try fx.sub("realm");
    defer a.free(dir);

    var store = try Store.create(a, fx.io, dir, "r", 1000, .{ .sync = .never });
    defer store.close();

    var server = Server.init(a, fx.io, &store, .{ .tcp = "127.0.0.1:0", .token = "realm-secret" });
    var running = try Running.bind(&server);
    try running.spawn(fx.io);
    defer running.stop(fx.io);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    // The anonymous probe — exactly what `hkm sync who` itself sends.
    var probe = try connectAs(a, fx.io, running.port, .line);
    defer probe.close();
    const w = try probe.hello(ar, .zero, "who", "realm-secret", "");

    // It does not see itself, and the server does not count it as online.
    try testing.expectEqual(@as(usize, 0), w.online);
    const empty = try probe.who(ar, "", true);
    try testing.expectEqual(@as(usize, 0), empty.len);

    // A real device IS present, and the probe can see it.
    var real = try connectAs(a, fx.io, running.port, .line);
    defer real.close();
    _ = try real.hello(ar, .{ .raw = 0xbb1 }, "phone", "realm-secret", "");

    const one = try probe.who(ar, "", true);
    try testing.expectEqual(@as(usize, 1), one.len);
    try testing.expectEqual(@as(u64, 0xbb1), one[0].device.raw);
}

test "with membership enforced a stranger is refused and an owner is not" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "membership");
    defer fx.deinit();
    const dir = try fx.sub("realm");
    defer a.free(dir);

    var store = try Store.create(a, fx.io, dir, "r", 1000, .{ .sync = .never });
    defer store.close();

    // The realm's own device creates the structure, and is its owner.
    try directory.create(&store, .group, "acme", "Acme Health", 2000);
    try directory.create(&store, .project, "acme.clinic", "Clinic UI", 2000);
    try directory.create(&store, .room, "acme.clinic.triage", "Triage", 2000);

    const member: DeviceId = .{ .raw = 0xc1 };
    const viewer: DeviceId = .{ .raw = 0xc2 };
    const stranger: DeviceId = .{ .raw = 0xc3 };
    // An editor of the GROUP: may write the scope the directory rows live in,
    // which is what makes it the right device to test the ownership gate with.
    const forger: DeviceId = .{ .raw = 0xc4 };
    try directory.addMember(&store, "acme.clinic.triage", member, .editor, "nurse", 2000);
    try directory.addMember(&store, "acme.clinic", viewer, .viewer, "auditor", 2000);
    try directory.addMember(&store, "acme", forger, .editor, "deputy", 2000);

    const tokens = [_]PartitionToken{.{ .partition = "acme", .token = "acme-secret" }};
    var server = Server.init(a, fx.io, &store, .{
        .tcp = "127.0.0.1:0",
        .token = "realm-secret",
        .partition_tokens = &tokens,
        .require_membership = true,
    });
    var running = try Running.bind(&server);
    try running.spawn(fx.io);
    defer running.stop(fx.io);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    const one_op = [_]op_mod.Op{.{
        .device = member,
        .dev_seq = 1,
        .hlc = .{ .wall = 3000, .counter = 1 },
        .kind = .set,
        .partition = "acme.clinic.triage",
        .collection = "patients",
        .doc = "p-1",
        .path = "bp",
        .value = .{ .int = 120 },
    }};

    // A member of the room may write it.
    {
        var c = try connectLocal(a, fx.io, running.port);
        defer c.close();
        _ = try c.hello(ar, member, "nurse", "acme-secret", "");
        const r = try c.push(ar, &one_op);
        try testing.expectEqual(@as(usize, 1), r.accepted);
    }

    // A device the token covers but the directory does not know is refused,
    // which is the whole difference between a scope and a boundary.
    {
        var c = try connectLocal(a, fx.io, running.port);
        defer c.close();
        _ = try c.hello(ar, stranger, "stranger", "acme-secret", "");
        try testing.expectError(error.PeerRefused, c.document(ar, "acme.clinic.triage", "patients", "p-1"));
        try testing.expect(std.mem.indexOf(u8, c.last_error, "not a member") != null);
    }

    // A viewer declared one level UP inherits read access and no more.
    {
        var c = try connectLocal(a, fx.io, running.port);
        defer c.close();
        _ = try c.hello(ar, viewer, "auditor", "acme-secret", "");
        const doc = try c.document(ar, "acme.clinic.triage", "patients", "p-1");
        try testing.expect(doc != null);

        var forged = one_op;
        forged[0].device = viewer;
        forged[0].dev_seq = 9;
        forged[0].value = .{ .int = 999 };
        try testing.expectError(error.PeerRefused, c.push(ar, &forged));
        try testing.expect(std.mem.indexOf(u8, c.last_error, "viewer") != null);
    }

    // And a device that may WRITE the group still cannot write itself into a
    // room: the directory's own collections need OWNERSHIP of the scope they
    // describe, or membership is a thing devices grant themselves.
    {
        var c = try connectLocal(a, fx.io, running.port);
        defer c.close();
        _ = try c.hello(ar, forger, "deputy", "acme-secret", "");

        // An ordinary write in the same scope is allowed, so the refusal
        // below is about the collection and not about the scope.
        const ordinary = [_]op_mod.Op{.{
            .device = forger,
            .dev_seq = 1,
            .hlc = .{ .wall = 3000, .counter = 3 },
            .kind = .set,
            .partition = "acme",
            .collection = "audit",
            .doc = "a-1",
            .path = "note",
            .value = .{ .string = "seen" },
        }};
        try testing.expectEqual(@as(usize, 1), (try c.push(ar, &ordinary)).accepted);

        var hex: [16]u8 = undefined;
        const forged_doc = try std.fmt.allocPrint(ar, "acme.clinic.triage:{s}", .{forger.text(&hex)});
        const self_grant = [_]op_mod.Op{.{
            .device = forger,
            .dev_seq = 2,
            .hlc = .{ .wall = 3000, .counter = 4 },
            .kind = .set,
            .partition = "acme",
            .collection = directory.member_collection,
            .doc = forged_doc,
            .path = "role",
            .value = .{ .string = "owner" },
        }};
        try testing.expectError(error.PeerRefused, c.push(ar, &self_grant));
        try testing.expect(std.mem.indexOf(u8, c.last_error, "owner") != null);
        try testing.expectEqual(directory.Role.editor, directory.roleOf(&store, "acme.clinic.triage", forger).?);
    }

    // A device the token covers but the directory does not know is refused
    // before the directory gate is even reached.
    {
        var c = try connectLocal(a, fx.io, running.port);
        defer c.close();
        _ = try c.hello(ar, stranger, "stranger", "acme-secret", "");
        try testing.expectError(error.PeerRefused, c.document(ar, "acme", directory.member_collection, "x"));
        try testing.expect(std.mem.indexOf(u8, c.last_error, "not a member") != null);
    }
}

test "a consumer group holds the log until it commits" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "consumer");
    defer fx.deinit();
    const dir = try fx.sub("realm");
    defer a.free(dir);

    var store = try Store.create(a, fx.io, dir, "r", 1000, .{ .sync = .never });
    defer store.close();
    var i: usize = 0;
    while (i < 5) : (i += 1) {
        _ = try store.write(.set, "acme.clinic.triage", "c", "d", "f", .{ .int = @intCast(i) }, 2000);
    }

    const tokens = [_]PartitionToken{.{ .partition = "acme", .token = "acme-secret" }};
    var server = Server.init(a, fx.io, &store, .{
        .tcp = "127.0.0.1:0",
        .token = "realm-secret",
        .partition_tokens = &tokens,
    });
    var running = try Running.bind(&server);
    try running.spawn(fx.io);
    defer running.stop(fx.io);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    // Nothing is holding the log yet: this replica wrote every op, so it has
    // them all, and the horizon is at the end.
    try testing.expectEqual(store.log.lastSeq(), store.pruneHorizon());

    var c = try connectLocal(a, fx.io, running.port);
    defer c.close();
    // A pipeline says hello with the all-zero device id: it is a READER of the
    // realm, not a replica of it, so it must not be registered as a device —
    // a registered device's cursor would pin the horizon at zero for ever and
    // the group's own committed offset is the floor that matters.
    _ = try c.hello(ar, .zero, "indexer", "realm-secret", "");

    const page = try c.consume(ar, .{ .group = "search", .limit = 3, .deep = true });
    try testing.expectEqual(@as(usize, 3), page.ops.len);
    try testing.expectEqual(@as(u64, 0), page.committed);
    try testing.expect(page.more);

    // Merely READING pinned the horizon at zero — the window where a brand-new
    // pipeline's backlog could be compacted away before it had read it.
    try testing.expectEqual(@as(u64, 0), store.pruneHorizon());

    const stored = try c.commit(ar, "search", page.next_offset);
    try testing.expectEqual(page.next_offset, stored);
    try testing.expectEqual(stored, store.pruneHorizon());

    // A restarted worker resumes where it committed, without being told.
    const rest = try c.consume(ar, .{ .group = "search", .limit = 10, .deep = true });
    try testing.expectEqual(@as(usize, 2), rest.ops.len);
    try testing.expectEqual(stored, rest.committed);
    _ = try c.commit(ar, "search", rest.next_offset);
    try testing.expectEqual(store.log.lastSeq(), store.pruneHorizon());
    try testing.expectEqual(@as(u64, 0), store.consumerLag("search"));

    // A commit that goes backwards is ignored rather than lowering a floor
    // other readers are relying on.
    const back = try c.commit(ar, "search", 1);
    try testing.expectEqual(store.log.lastSeq(), back);

    // And a scope token cannot create one at all: a consumer group is a hold
    // on the whole realm's disk, so it is the operator's to create.
    var scoped = try connectLocal(a, fx.io, running.port);
    defer scoped.close();
    _ = try scoped.hello(ar, .zero, "tenant", "acme-secret", "");
    try testing.expectError(error.PeerRefused, scoped.consume(ar, .{ .group = "sneaky" }));
    try testing.expect(store.consumerGroup("sneaky") == null);
}

test "the directory refuses a room under a project nobody created" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "directory");
    defer fx.deinit();
    const dir = try fx.sub("realm");
    defer a.free(dir);

    var store = try Store.create(a, fx.io, dir, "r", 1000, .{ .sync = .never });
    defer store.close();

    try testing.expectError(
        error.ParentMissing,
        directory.create(&store, .room, "acme.clinic.triage", "Triage", 2000),
    );
    try testing.expectError(
        error.WrongDepthForKind,
        directory.create(&store, .group, "acme.clinic", "", 2000),
    );

    try directory.create(&store, .group, "acme", "Acme Health", 2000);
    try testing.expectError(error.AlreadyExists, directory.create(&store, .group, "acme", "", 2000));
    try directory.create(&store, .project, "acme.clinic", "Clinic UI", 2000);
    try directory.create(&store, .room, "acme.clinic.triage", "Triage", 2000);
    try directory.create(&store, .room, "acme.clinic.waiting", "Waiting", 2000);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    const rooms = try directory.list(&store, ar, .room, "acme.clinic");
    try testing.expectEqual(@as(usize, 2), rooms.len);
    try testing.expectEqualStrings("acme.clinic.triage", rooms[0].scope);
    try testing.expectEqualStrings("Triage", rooms[0].name);
    try testing.expectEqual(store.meta.device.raw, rooms[0].created_by.raw);

    const projects = try directory.list(&store, ar, .project, "acme");
    try testing.expectEqual(@as(usize, 1), projects.len);
    const groups = try directory.list(&store, ar, .group, "");
    try testing.expectEqual(@as(usize, 1), groups.len);

    // The creating device is an owner, inherited all the way down.
    try testing.expectEqual(directory.Role.owner, directory.roleOf(&store, "acme.clinic.waiting", store.meta.device).?);

    // Revoking a membership is a tombstone, so who granted it and when is
    // still in the log afterwards.
    const guest: DeviceId = .{ .raw = 0xe1 };
    try directory.addMember(&store, "acme.clinic.triage", guest, .editor, "guest", 2000);
    try testing.expect(directory.isMember(&store, "acme.clinic.triage", guest));
    try testing.expect(try directory.removeMember(&store, "acme.clinic.triage", guest, 3000));
    try testing.expect(!directory.isMember(&store, "acme.clinic.triage", guest));
    try testing.expect(!(try directory.removeMember(&store, "acme.clinic.triage", guest, 3000)));

    var found = false;
    const all = try store.changesSince(ar, 0, 10_000, .{});
    for (all) |o| {
        if (std.mem.eql(u8, o.collection, directory.member_collection) and o.kind == .set) found = true;
    }
    try testing.expect(found);
}

test "a room is a scope, so two rooms holding one document id stay separate" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "roomidentity");
    defer fx.deinit();
    const dir = try fx.sub("realm");
    defer a.free(dir);

    var store = try Store.create(a, fx.io, dir, "r", 1000, .{ .sync = .never });
    defer store.close();
    _ = try store.write(.set, "acme.clinic.triage", "notes", "shared", "body", .{ .string = "triage" }, 2000);
    _ = try store.write(.set, "acme.clinic.waiting", "notes", "shared", "body", .{ .string = "waiting" }, 2000);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    const one = (try store.documentJson(ar, "acme.clinic.triage", "notes", "shared")).?;
    const two = (try store.documentJson(ar, "acme.clinic.waiting", "notes", "shared")).?;
    try testing.expect(std.mem.indexOf(u8, one, "triage") != null);
    try testing.expect(std.mem.indexOf(u8, one, "waiting") == null);
    try testing.expect(std.mem.indexOf(u8, two, "waiting") != null);

    // And the rooms of a project are listable without a scan of the log.
    const rooms = try store.scopesUnder(ar, "acme.clinic", 3);
    try testing.expectEqual(@as(usize, 2), rooms.len);
    try testing.expectEqualStrings("acme.clinic.triage", rooms[0]);
    try testing.expectEqualStrings("acme.clinic.waiting", rooms[1]);
}

/// One `set` op attributed to `device`, for the credential tests below.
fn credOp(device: DeviceId, seq: u64, partition: []const u8, io: Io, n: i64) op_mod.Op {
    return .{
        .device = device,
        .dev_seq = seq,
        .hlc = .{ .wall = nowMs(io), .counter = 0 },
        .kind = .set,
        .partition = partition,
        .collection = "c",
        .doc = "d",
        .path = "f",
        .value = .{ .int = n },
    };
}

test "a device credential authenticates, and is confined to its own scope" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "cred-scope");
    defer fx.deinit();
    const dir = try fx.sub("realm");
    defer a.free(dir);

    var store = try Store.create(a, fx.io, dir, "r", 1000, .{ .sync = .never });
    defer store.close();

    var server = Server.init(a, fx.io, &store, .{
        .tcp = "127.0.0.1:0",
        .token = "realm-secret",
    });
    // Issued before `listen`, so the startup read is what picks it up.
    const secret = try server.creds.issue("ward-tablet", .{
        .scope = "acme.clinic",
        .label = "ward tablet 3",
    });
    defer a.free(secret);
    try testing.expectEqual(creds_mod.secret_hex_len, secret.len);

    var running = try Running.bind(&server);
    try running.spawn(fx.io);
    defer running.stop(fx.io);
    try testing.expectEqual(@as(usize, 1), server.credentialCount());

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    var c = try connectLocal(a, fx.io, running.port);
    defer c.close();
    // A real device id, not `.zero`: the all-zero id is the anonymous READER
    // and `onPush` refuses it before any scope check.
    _ = try c.hello(ar, .{ .raw = 11 }, "tablet", secret, "");

    // Inside the granted subtree: allowed.
    const pushed = try c.push(ar, &.{credOp(.{ .raw = 11 }, 1, "acme.clinic.triage", fx.io, 1)});
    try testing.expectEqual(@as(usize, 1), pushed.accepted);

    // Beside it: refused. `acme-corp` is the prefix trap — a byte comparison
    // would have handed another tenant's data to this tablet.
    try testing.expectError(
        error.PeerRefused,
        c.push(ar, &.{credOp(.{ .raw = 11 }, 2, "acme-corp.clinic", fx.io, 2)}),
    );
    try testing.expect(std.mem.indexOf(u8, c.last_error, "scope") != null);
}

test "an expired credential is refused at hello, and named as expired" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "cred-expired");
    defer fx.deinit();
    const dir = try fx.sub("realm");
    defer a.free(dir);

    var store = try Store.create(a, fx.io, dir, "r", 1000, .{ .sync = .never });
    defer store.close();

    var server = Server.init(a, fx.io, &store, .{
        .tcp = "127.0.0.1:0",
        .token = "realm-secret",
    });
    const now = nowMs(fx.io);
    const day: u64 = 24 * 60 * 60 * 1000;

    const lapsed = try server.creds.issue("contractor", .{
        .now_ms = now - 30 * day,
        .expires_ms = now - day,
    });
    defer a.free(lapsed);
    const current = try server.creds.issue("ward-station", .{
        .now_ms = now,
        .expires_ms = now + 30 * day,
    });
    defer a.free(current);

    var running = try Running.bind(&server);
    try running.spawn(fx.io);
    defer running.stop(fx.io);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    // The lapsed one cannot even say hello, and is told why — a device that
    // reads "token rejected" sends somebody hunting a network fault.
    {
        var c = try connectLocal(a, fx.io, running.port);
        defer c.close();
        try testing.expectError(error.PeerRefused, c.hello(ar, .{ .raw = 21 }, "tablet", lapsed, ""));
        try testing.expect(std.mem.indexOf(u8, c.last_error, "expired") != null);
    }

    // The one still inside its window is unaffected.
    {
        var c = try connectLocal(a, fx.io, running.port);
        defer c.close();
        _ = try c.hello(ar, .{ .raw = 22 }, "station", current, "");
        const pushed = try c.push(ar, &.{credOp(.{ .raw = 22 }, 1, "", fx.io, 1)});
        try testing.expectEqual(@as(usize, 1), pushed.accepted);
    }

    try testing.expectEqual(@as(usize, 1), server.creds.expiredCount(now));
    try testing.expectEqual(@as(usize, 1), server.creds.usableCount(now));
}

test "an expiry that passes mid-session ends the session's access" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "cred-midsession");
    defer fx.deinit();
    const dir = try fx.sub("realm");
    defer a.free(dir);

    var store = try Store.create(a, fx.io, dir, "r", 1000, .{ .sync = .never });
    defer store.close();

    var server = Server.init(a, fx.io, &store, .{
        .tcp = "127.0.0.1:0",
        .token = "realm-secret",
    });
    // Alive for a quarter of a second: long enough to connect and write,
    // short enough to lapse while the connection is still open.
    const secret = try server.creds.issue("short-lived", .{
        .now_ms = nowMs(fx.io),
        .expires_ms = nowMs(fx.io) + 250,
    });
    defer a.free(secret);

    var running = try Running.bind(&server);
    try running.spawn(fx.io);
    defer running.stop(fx.io);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    var c = try connectLocal(a, fx.io, running.port);
    defer c.close();
    _ = try c.hello(ar, .{ .raw = 31 }, "tablet", secret, "");
    const pushed = try c.push(ar, &.{credOp(.{ .raw = 31 }, 1, "", fx.io, 1)});
    try testing.expectEqual(@as(usize, 1), pushed.accepted);

    // Wait out the expiry on a connection that stays up throughout. THIS is
    // what an expiry checked only at hello would miss: a device that never
    // reconnects would hold its access for as long as it liked.
    while (nowMs(fx.io) < server.creds.find("short-lived").?.expires_ms) {
        fx.io.sleep(.fromMilliseconds(20), .awake) catch break;
    }

    try testing.expectError(error.PeerRefused, c.push(ar, &.{credOp(.{ .raw = 31 }, 2, "", fx.io, 2)}));
    try testing.expect(std.mem.indexOf(u8, c.last_error, "expired") != null);
    // Reads stop too. A credential that has run out grants nothing, not
    // "everything except writing".
    try testing.expectError(error.PeerRefused, c.pull(ar, .{ .since = 0, .limit = 10 }));
    try testing.expect(std.mem.indexOf(u8, c.last_error, "expired") != null);
}

test "a credential may not write in another device's name" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "cred-attribution");
    defer fx.deinit();
    const dir = try fx.sub("realm");
    defer a.free(dir);

    var store = try Store.create(a, fx.io, dir, "r", 1000, .{ .sync = .never });
    defer store.close();

    var server = Server.init(a, fx.io, &store, .{
        .tcp = "127.0.0.1:0",
        .token = "realm-secret",
    });
    const phone = try server.creds.issue("ada-phone", .{});
    defer a.free(phone);
    const relay = try server.creds.issue("branch-relay", .{ .may_forward = true });
    defer a.free(relay);

    var running = try Running.bind(&server);
    try running.spawn(fx.io);
    defer running.stop(fx.io);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    const ada: DeviceId = .{ .raw = 0xada };
    const bob: DeviceId = .{ .raw = 0xb0b };

    // Ada's phone writes its own ops.
    {
        var c = try connectLocal(a, fx.io, running.port);
        defer c.close();
        _ = try c.hello(ar, ada, "ada", phone, "");
        try testing.expectEqual(@as(usize, 1), (try c.push(ar, &.{credOp(ada, 1, "", fx.io, 1)})).accepted);

        // And not Bob's. Before this gate, it could — forging authorship, and
        // worse, burning Bob's (device, dev_seq) ids so Bob's real writes
        // would later be de-duplicated away as "already seen" while Bob was
        // told each one had landed.
        try testing.expectError(error.PeerRefused, c.push(ar, &.{credOp(bob, 1, "", fx.io, 99)}));
        try testing.expect(std.mem.indexOf(u8, c.last_error, "own device") != null);

        // A mixed batch is refused whole, before anything is appended, so the
        // sender never has to work out which half landed.
        try testing.expectError(error.PeerRefused, c.push(ar, &.{
            credOp(ada, 2, "", fx.io, 2),
            credOp(bob, 2, "", fx.io, 98),
        }));
        try testing.expectEqual(@as(u64, 1), store.log.lastSeq());
    }

    // A relay issued `--may-forward` carries other devices' ops, which is how
    // transitive replication reaches a server through an intermediary.
    {
        var c = try connectLocal(a, fx.io, running.port);
        defer c.close();
        _ = try c.hello(ar, .{ .raw = 0xf0 }, "relay", relay, "");
        const r = try c.push(ar, &.{
            credOp(bob, 1, "", fx.io, 5),
            credOp(.{ .raw = 0xcc }, 1, "", fx.io, 6),
        });
        try testing.expectEqual(@as(usize, 2), r.accepted);
    }

    // The REALM token forwards too, with no flag: it is the operator's own
    // credential, has no device identity to be confined to, and is what a
    // server-to-server replica presents.
    {
        var c = try connectLocal(a, fx.io, running.port);
        defer c.close();
        _ = try c.hello(ar, .{ .raw = 0xf1 }, "peer", "realm-secret", "");
        const r = try c.push(ar, &.{credOp(bob, 2, "", fx.io, 7)});
        try testing.expectEqual(@as(usize, 1), r.accepted);
    }
}

test "revoking a credential takes effect on a running server" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "cred-revoke");
    defer fx.deinit();
    const dir = try fx.sub("realm");
    defer a.free(dir);

    var store = try Store.create(a, fx.io, dir, "r", 1000, .{ .sync = .never });
    defer store.close();

    var server = Server.init(a, fx.io, &store, .{
        .tcp = "127.0.0.1:0",
        .token = "realm-secret",
    });
    const secret = try server.creds.issue("lost-phone", .{});
    defer a.free(secret);

    var running = try Running.bind(&server);
    try running.spawn(fx.io);
    defer running.stop(fx.io);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    // It works to begin with.
    {
        var c = try connectLocal(a, fx.io, running.port);
        defer c.close();
        _ = try c.hello(ar, .zero, "phone", secret, "");
    }

    // Revoked through a SEPARATE Set, the way the CLI does it: a different
    // process, writing the same file, with the server still running. This is
    // the test that the reload path works — without it the operator would be
    // told the phone was locked out while it carried on syncing.
    {
        var cli = creds_mod.Set.init(a, fx.io, dir);
        defer cli.deinit();
        try cli.load();
        try testing.expectEqual(@as(usize, 1), cli.liveCount());
        try testing.expect(try cli.revoke("lost-phone"));
        try testing.expectEqual(@as(usize, 0), cli.liveCount());
    }

    var c2 = try connectLocal(a, fx.io, running.port);
    defer c2.close();
    try testing.expectError(error.PeerRefused, c2.hello(ar, .zero, "phone", secret, ""));

    // The realm token still works, so the revocation took out one credential
    // and not the realm.
    var c3 = try connectLocal(a, fx.io, running.port);
    defer c3.close();
    _ = try c3.hello(ar, .zero, "admin", "realm-secret", "");
}

test "a read-only credential may pull but not push" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "cred-ro");
    defer fx.deinit();
    const dir = try fx.sub("realm");
    defer a.free(dir);

    var store = try Store.create(a, fx.io, dir, "r", 1000, .{ .sync = .never });
    defer store.close();
    _ = try store.write(.set, "acme.clinic", "c", "d", "f", .{ .int = 7 }, 2000);

    var server = Server.init(a, fx.io, &store, .{
        .tcp = "127.0.0.1:0",
        .token = "realm-secret",
    });
    const secret = try server.creds.issue("reporting", .{ .read_only = true });
    defer a.free(secret);

    var running = try Running.bind(&server);
    try running.spawn(fx.io);
    defer running.stop(fx.io);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    var c = try connectLocal(a, fx.io, running.port);
    defer c.close();
    _ = try c.hello(ar, .{ .raw = 12 }, "reports", secret, "");

    // Reading is the point of the credential.
    const batch = try c.pull(ar, .{ .since = 0, .limit = 10 });
    try testing.expectEqual(@as(usize, 1), batch.ops.len);

    // Writing is refused, and note that `require_membership` is OFF here:
    // the flag is a property of the credential, not of the directory.
    try testing.expectError(
        error.PeerRefused,
        c.push(ar, &.{credOp(.{ .raw = 12 }, 1, "acme.clinic", fx.io, 8)}),
    );
    try testing.expect(std.mem.indexOf(u8, c.last_error, "read") != null);
}

test "a credential bound to a device is refused from any other device" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "cred-bound");
    defer fx.deinit();
    const dir = try fx.sub("realm");
    defer a.free(dir);

    var store = try Store.create(a, fx.io, dir, "r", 1000, .{ .sync = .never });
    defer store.close();

    const bound: DeviceId = .{ .raw = 0x1234_5678_9abc_def0 };
    var server = Server.init(a, fx.io, &store, .{ .tcp = "127.0.0.1:0", .token = "realm-secret" });
    const secret = try server.creds.issue("pinned", .{ .device = bound });
    defer a.free(secret);

    var running = try Running.bind(&server);
    try running.spawn(fx.io);
    defer running.stop(fx.io);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    var good = try connectLocal(a, fx.io, running.port);
    defer good.close();
    _ = try good.hello(ar, bound, "the real device", secret, "");

    var other = try connectLocal(a, fx.io, running.port);
    defer other.close();
    try testing.expectError(
        error.PeerRefused,
        other.hello(ar, .{ .raw = 0xdead_beef_dead_beef }, "a copy", secret, ""),
    );
}

test "a credential never grants realm authority, however wide its scope" {
    const a = testing.allocator;
    var fx = try Fixture.create(a, "cred-authority");
    defer fx.deinit();
    const dir = try fx.sub("realm");
    defer a.free(dir);

    var store = try Store.create(a, fx.io, dir, "r", 1000, .{ .sync = .never });
    defer store.close();

    var server = Server.init(a, fx.io, &store, .{
        .tcp = "127.0.0.1:0",
        .token = "realm-secret",
        // Membership enforced, and the directory is empty.
        .require_membership = true,
    });
    // The widest credential there is: no scope at all.
    const secret = try server.creds.issue("wide", .{});
    defer a.free(secret);

    var running = try Running.bind(&server);
    try running.spawn(fx.io);
    defer running.stop(fx.io);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    var c = try connectLocal(a, fx.io, running.port);
    defer c.close();
    _ = try c.hello(ar, .{ .raw = 99 }, "wide", secret, "");

    // The realm TOKEN would pass this; a credential must not. Otherwise
    // "give this device the whole realm" would silently also mean "let it
    // skip the membership gate", which is the operator's privilege.
    try testing.expectError(
        error.PeerRefused,
        c.push(ar, &.{credOp(.{ .raw = 99 }, 1, "acme.clinic", fx.io, 1)}),
    );
    try testing.expect(std.mem.indexOf(u8, c.last_error, "member") != null);
}

test "an op refused by the clock guard is held, not lost, and lands on the next sync" {
    // THE REGRESSION THIS GUARDS
    //
    // The pull cursor used to advance to the page's cursor whatever happened,
    // so an op refused by the drift guard was skipped AND acknowledged — and
    // an acknowledged cursor is what frees the peer's compaction to reclaim
    // the record. A device more than `max_drift_ms` behind therefore lost
    // those writes permanently, while the sender believed they were
    // replicated. For an engine whose claim is that no write is discarded,
    // that is the worst available bug.
    const a = testing.allocator;
    var fx = try Fixture.create(a, "drifthold");
    defer fx.deinit();

    const hub_dir = try fx.sub("hub");
    defer a.free(hub_dir);
    const phone_dir = try fx.sub("phone");
    defer a.free(phone_dir);

    var hub = try Store.create(a, fx.io, hub_dir, "clinic", 1000, .{ .sync = .never });
    defer hub.close();
    var phone = try Store.create(a, fx.io, phone_dir, "clinic", 1000, .{ .sync = .never });
    defer phone.close();
    phone.meta.realm_id = hub.meta.realm_id;

    var server = Server.init(a, fx.io, &hub, .{ .tcp = "127.0.0.1:0", .token = "t" });
    var running = try Running.bind(&server);
    try running.spawn(fx.io);
    defer running.stop(fx.io);

    // One ordinary write, then one stamped ten minutes into the future —
    // twice the five-minute default ceiling.
    const far_future = 2000 + 10 * 60 * 1000;
    _ = try hub.write(.set, "", "patients", "p1", "name", .{ .string = "ada" }, 2000);
    _ = try hub.write(.set, "", "patients", "p1", "ward", .{ .string = "w4" }, far_future);

    // The phone's clock reads 3000, so the second op is ~10 minutes ahead of
    // it and must be refused.
    {
        var c = try connectLocal(a, fx.io, running.port);
        defer c.close();
        var r = try client_mod.syncOnce(a, &phone, &c, "hub", "t", "phone", 3000);
        defer r.deinit(a);
        try testing.expectEqual(@as(usize, 1), r.pulled);
        try testing.expectEqual(@as(usize, 1), r.pull_rejected);
        // Classified as transient, so the cursor was HELD rather than skipped.
        try testing.expectEqual(@as(usize, 1), r.pull_retryable);
        try testing.expectEqualStrings("ClockDriftTooLarge", r.pull_error.?);
        // Held BELOW the refused op (seq 2), not at or past it.
        try testing.expectEqual(@as(u64, 1), r.their_cursor);
    }

    {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const got = (try phone.documentJson(arena.allocator(), "", "patients", "p1")).?;
        try testing.expectEqualStrings("{\"name\":\"ada\"}", got);
    }

    // The clock catches up. The op the phone refused is asked for AGAIN,
    // because the cursor never claimed it — this is the assertion that
    // distinguishes "held" from "lost".
    {
        var c = try connectLocal(a, fx.io, running.port);
        defer c.close();
        var r = try client_mod.syncOnce(a, &phone, &c, "hub", "t", "phone", far_future + 1000);
        defer r.deinit(a);
        try testing.expectEqual(@as(usize, 1), r.pulled);
        try testing.expectEqual(@as(usize, 0), r.pull_rejected);
        try testing.expectEqual(@as(usize, 0), r.pull_retryable);
        try testing.expectEqual(@as(u64, 2), r.their_cursor);
    }

    {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const got = (try phone.documentJson(arena.allocator(), "", "patients", "p1")).?;
        try testing.expectEqualStrings("{\"name\":\"ada\",\"ward\":\"w4\"}", got);
    }
}

test "a ONE-WAY pull holds a transient refusal too, exactly as a two-way sync does" {
    // THE REGRESSION THIS GUARDS
    //
    // `hkm sync push` and `hkm sync pull` were a hand-rolled copy of the
    // engine's paging loops, under a comment claiming they were "built from
    // the same function so a one-way sync cannot drift from a two-way one".
    // They were not. The guard proved by the test above — hold the cursor
    // BELOW a transient refusal instead of acknowledging it, because an
    // acknowledged op is one the peer's compaction may reclaim — was fixed in
    // `syncOnce` and never reached the copy, so `hkm sync pull` still lost the
    // write that `hkm sync now` kept. Both halves run one body now; this test
    // is what keeps them there.
    const a = testing.allocator;
    var fx = try Fixture.create(a, "onewayhold");
    defer fx.deinit();

    const hub_dir = try fx.sub("hub");
    defer a.free(hub_dir);
    const phone_dir = try fx.sub("phone");
    defer a.free(phone_dir);

    var hub = try Store.create(a, fx.io, hub_dir, "clinic", 1000, .{ .sync = .never });
    defer hub.close();
    var phone = try Store.create(a, fx.io, phone_dir, "clinic", 1000, .{ .sync = .never });
    defer phone.close();
    phone.meta.realm_id = hub.meta.realm_id;

    var server = Server.init(a, fx.io, &hub, .{ .tcp = "127.0.0.1:0", .token = "t" });
    var running = try Running.bind(&server);
    try running.spawn(fx.io);
    defer running.stop(fx.io);

    // One ordinary write, then one stamped ten minutes into the future.
    const far_future = 2000 + 10 * 60 * 1000;
    _ = try hub.write(.set, "", "patients", "p1", "name", .{ .string = "ada" }, 2000);
    _ = try hub.write(.set, "", "patients", "p1", "ward", .{ .string = "w4" }, far_future);

    // `hkm sync pull` — the one-way half.
    {
        var c = try connectLocal(a, fx.io, running.port);
        defer c.close();
        var r = try client_mod.syncDirected(a, &phone, &c, "hub", "t", "phone", 3000, .pull);
        defer r.deinit(a);
        try testing.expectEqual(@as(usize, 1), r.pulled);
        try testing.expectEqual(@as(usize, 1), r.pull_rejected);
        try testing.expectEqual(@as(usize, 1), r.pull_retryable);
        // Held below the refused op, not at or past it.
        try testing.expectEqual(@as(u64, 1), r.their_cursor);
        // A pull sends nothing, whatever is waiting locally.
        try testing.expectEqual(@as(usize, 0), r.pushed);
    }

    // Asked for AGAIN once the clock catches up: that is "held", not "lost".
    {
        var c = try connectLocal(a, fx.io, running.port);
        defer c.close();
        var r = try client_mod.syncDirected(a, &phone, &c, "hub", "t", "phone", far_future + 1000, .pull);
        defer r.deinit(a);
        try testing.expectEqual(@as(usize, 1), r.pulled);
        try testing.expectEqual(@as(usize, 0), r.pull_retryable);
        try testing.expectEqual(@as(u64, 2), r.their_cursor);
    }

    {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const got = (try phone.documentJson(arena.allocator(), "", "patients", "p1")).?;
        try testing.expectEqualStrings("{\"name\":\"ada\",\"ward\":\"w4\"}", got);
    }

    // And the other half sends without receiving: a local write reaches the
    // hub, and nothing new comes back in the same call.
    _ = try phone.write(.set, "", "patients", "p1", "seen", .{ .string = "yes" }, far_future + 2000);
    {
        var c = try connectLocal(a, fx.io, running.port);
        defer c.close();
        var r = try client_mod.syncDirected(a, &phone, &c, "hub", "t", "phone", far_future + 3000, .push);
        defer r.deinit(a);
        try testing.expectEqual(@as(usize, 1), r.pushed);
        try testing.expectEqual(@as(usize, 0), r.pulled);
    }
    {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const got = (try hub.documentJson(arena.allocator(), "", "patients", "p1")).?;
        try testing.expectEqualStrings("{\"name\":\"ada\",\"seen\":\"yes\",\"ward\":\"w4\"}", got);
    }
}

test "revoking a credential takes effect on a connection that is ALREADY up" {
    // The sibling test above proves a revocation is seen at the NEXT hello.
    // This one proves it is seen without one — which is the case that
    // matters, because the device an operator revokes is a device that may
    // never reconnect. A WebSocket says hello once and can then stay up for
    // days; before this, expiry was re-checked on every operation but
    // revocation was not, so a credential revoked BECAUSE IT LEAKED kept
    // reading and writing for as long as the attacker held the socket open.
    const a = testing.allocator;
    var fx = try Fixture.create(a, "cred-revoke-live");
    defer fx.deinit();
    const dir = try fx.sub("realm");
    defer a.free(dir);

    var store = try Store.create(a, fx.io, dir, "r", 1000, .{ .sync = .never });
    defer store.close();
    _ = try store.write(.set, "", "c", "d", "f", .{ .int = 7 }, 2000);

    var server = Server.init(a, fx.io, &store, .{
        .tcp = "127.0.0.1:0",
        .token = "realm-secret",
    });
    const secret = try server.creds.issue("lost-phone", .{});
    defer a.free(secret);

    var running = try Running.bind(&server);
    try running.spawn(fx.io);
    defer running.stop(fx.io);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    // ONE connection, held open across the revocation.
    var c = try connectLocal(a, fx.io, running.port);
    defer c.close();
    _ = try c.hello(ar, .zero, "phone", secret, "");

    // It can read before the revocation.
    {
        const batch = try c.pull(ar, .{ .since = 0, .limit = 16 });
        try testing.expectEqual(@as(usize, 1), batch.ops.len);
    }

    {
        var cli = creds_mod.Set.init(a, fx.io, dir);
        defer cli.deinit();
        try cli.load();
        try testing.expect(try cli.revoke("lost-phone"));
    }

    // The re-read is throttled to `cred_recheck_ms`, so wait past it rather
    // than racing it. Sleeping in a test is usually a smell; here the
    // throttle is the behaviour under test, and asserting through it would
    // only prove the cache works.
    const deadline = nowMs(fx.io) + cred_recheck_ms + 250;
    while (nowMs(fx.io) < deadline) {}

    // The SAME connection is now refused, for reads as well as writes, and
    // named as revoked rather than as some generic failure.
    try testing.expectError(error.PeerRefused, c.pull(ar, .{ .since = 0, .limit = 16 }));
    try testing.expect(std.mem.indexOf(u8, c.last_error, "revoked") != null);
}
