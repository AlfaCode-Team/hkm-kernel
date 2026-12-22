//! The client half of the protocol: connect, hello, push, pull, ack.
//!
//! Used by `hkm sync push/pull/sync` and by the server's own tests. A device
//! runtime (Kotlin, Swift, TypeScript, PHP) re-implements this file's handful
//! of messages; it is deliberately small enough to do that in an afternoon,
//! which is the point of a line protocol.
//!
//! WHAT A SYNC IS
//! --------------
//! Push what the peer does not have, pull what we do not have, acknowledge
//! what we received. There is no session state to agree on, no schema to
//! migrate, no "sync session" to recover: both sides hold op logs and the op
//! ids decide what is new. A sync interrupted half way leaves both logs valid
//! and the next attempt continues — the worst case is that some ops are sent
//! twice and recognised as duplicates.

const std = @import("std");
const proto = @import("proto.zig");
const op_mod = @import("op.zig");
const value_mod = @import("value.zig");
const store_mod = @import("store.zig");
const log_mod = @import("log.zig");
const ids = @import("ids.zig");
const ws = @import("ws.zig");
const tls_mod = @import("tls.zig");
const http = @import("http.zig");
const scope_mod = @import("scope.zig");

const Io = std.Io;
const net = std.Io.net;
const Op = op_mod.Op;
const DeviceId = ids.DeviceId;

pub const default_port: u16 = 9777;

pub const Endpoint = union(enum) {
    tcp: struct {
        host: []const u8,
        port: u16,
        /// Wrap the connection in TLS before speaking the protocol.
        ///
        /// Set by an `https://` or `wss://` endpoint. It is a property of the
        /// ENDPOINT rather than of the call because every transport — line,
        /// WebSocket, the HTTP bridge — needs it identically, and because the
        /// HTTP fallback re-dials: a flag held somewhere else would be dropped
        /// at exactly the moment a device is already struggling to connect.
        tls: bool = false,
    },
    unix: []const u8,

    /// `host:port`, `host` (default port), `unix:/path`, a bare path, or a URL.
    ///
    /// A leading `/` means a unix socket, because a hostname cannot start with
    /// one — so the common local case needs no prefix and no guessing.
    ///
    /// SCHEMES
    ///     `https://` and `wss://` mean TLS, and default to port 443 — the
    ///     port a reverse proxy actually listens on. `http://` and `ws://`
    ///     mean cleartext on port 80. A bare `host` or `host:port` keeps the
    ///     old meaning exactly: cleartext on 9777. That matters because the
    ///     unscheme'd spelling is what every existing script and every
    ///     doc example uses, and none of them changed meaning.
    pub fn parse(text: []const u8) Endpoint {
        if (std.mem.startsWith(u8, text, "unix:")) return .{ .unix = text["unix:".len..] };
        if (std.mem.startsWith(u8, text, "/") or std.mem.startsWith(u8, text, "./")) {
            return .{ .unix = text };
        }
        const schemes = .{
            .{ "https://", true, @as(u16, 443) },
            .{ "wss://", true, @as(u16, 443) },
            .{ "http://", false, @as(u16, 80) },
            .{ "ws://", false, @as(u16, 80) },
            .{ "tcp://", false, default_port },
        };
        inline for (schemes) |sc| {
            if (std.mem.startsWith(u8, text, sc[0])) {
                return parseAuthority(text[sc[0].len..], sc[1], sc[2]);
            }
        }
        return parseAuthority(text, false, default_port);
    }

    /// `host[:port][/path]` with the scheme already stripped. A trailing path
    /// is discarded: this protocol's paths are fixed (`/sync`, `/healthz`), so
    /// a pasted `https://host/sync` has to mean the same as `https://host`
    /// rather than failing to resolve a hostname with a slash in it.
    fn parseAuthority(authority: []const u8, tls: bool, default: u16) Endpoint {
        const text = if (std.mem.indexOfScalar(u8, authority, '/')) |slash|
            authority[0..slash]
        else
            authority;
        // Rightmost colon, so an IPv6 literal in brackets is not split in half.
        if (std.mem.lastIndexOfScalar(u8, text, ':')) |i| {
            const host = text[0..i];
            const port = std.fmt.parseInt(u16, text[i + 1 ..], 10) catch
                return .{ .tcp = .{ .host = text, .port = default, .tls = tls } };
            return .{ .tcp = .{ .host = host, .port = port, .tls = tls } };
        }
        return .{ .tcp = .{ .host = text, .port = default, .tls = tls } };
    }

    /// True when reaching this endpoint puts bytes on a network in the clear.
    /// A unix socket is local to the machine, so it is not cleartext exposure
    /// in any sense that matters.
    pub fn isCleartextNetwork(self: Endpoint) bool {
        return switch (self) {
            .unix => false,
            .tcp => |t| !t.tls,
        };
    }

    pub fn format(self: Endpoint, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (self) {
            // The scheme is shown only when it is TLS. A cleartext endpoint
            // prints exactly what it always did, so no existing output or
            // test expectation moves; an encrypted one has to say so, because
            // "could not reach host:443" sends an operator to the wrong layer.
            .tcp => |t| if (t.tls)
                try w.print("https://{s}:{d}", .{ t.host, t.port })
            else
                try w.print("{s}:{d}", .{ t.host, t.port }),
            .unix => |p| try w.print("unix:{s}", .{p}),
        }
    }
};

/// How a client talks to a realm.
///
/// THE RULE, SAID ONCE: HTTP TO RECONCILE, WEBSOCKET TO STAY LIVE.
///
/// A device coming back after being offline has bounded, resumable work to do
/// — offer what it wrote, page through what it missed — and every page is a
/// request with an answer. Over HTTP a dropped link costs that one page; over
/// a socket it costs the whole catch-up, and a phone changing cells during a
/// week's backlog WILL drop the link. Then, once it is caught up, the work
/// changes shape completely: unbounded, latency-sensitive, mostly silence. A
/// request/response transport serves that badly and a socket serves it
/// perfectly.
///
/// So `syncAndFollow` reconciles over `.http` and goes live over
/// `.websocket`, and that is the whole of the transport policy. `.auto` is
/// the same decision made for a caller that only wants one connection: a
/// WebSocket if the upgrade succeeds, HTTP if a proxy ate it.
pub const Transport = enum {
    /// Raw newline-delimited JSON over the socket. The original transport, and
    /// still the right one for a unix socket and for server-to-server sync.
    line,
    /// RFC 6455 frames carrying the same lines. Reaches a browser; survives
    /// most proxies; the only live channel a mobile runtime reliably has.
    websocket,
    /// `POST /sync` with the lines in the body. Survives everything, and is
    /// the one transport that is stateless per request, so an interrupted
    /// catch-up resumes instead of restarting.
    http,
};

pub const ConnectOptions = struct {
    transport: Transport = .line,
    /// Fall back to HTTP when a WebSocket upgrade is refused or mangled.
    ///
    /// On by default for `.websocket`, because the usual reason an upgrade
    /// fails is a middlebox rather than a server that cannot do it, and a
    /// device that gives up there is a device that never syncs again.
    fallback_to_http: bool = true,
    /// Sent only when set. A native client sends no `Origin`; see
    /// `ws.writeClientHandshake`.
    origin: ?[]const u8 = null,
    /// How much to believe the server's certificate. Ignored for a cleartext
    /// endpoint. Defaults to full verification, so a caller that forgets to
    /// think about it gets the safe behaviour rather than the convenient one.
    tls_verify: tls_mod.Verify = .system,
    /// Trust this PEM file of authorities instead of the system store.
    tls_ca_file: ?[]const u8 = null,
    /// Receives a one-line reason when a TLS handshake fails.
    tls_detail_out: ?*[]const u8 = null,
};

pub const Error = error{
    ConnectionClosed,
    /// The peer answered something this version does not understand.
    UnexpectedReply,
    LineTooLong,
    /// The peer sent `{"t":"error",…}`; `last_error` holds its message.
    PeerRefused,
    /// The peer serves a different realm than the one we hold.
    RealmMismatch,
    /// The WebSocket upgrade was refused, or answered by something that is
    /// not a WebSocket server. Usually a proxy, not the realm.
    UpgradeRefused,
} || std.mem.Allocator.Error || proto.ParseError;

pub const Welcome = struct {
    realm_id: u64,
    realm_name: []const u8,
    server_device: DeviceId,
    cursor: u64,
    your_cursor: u64,
    /// Devices the server had connected when it answered. The number a client
    /// uses to decide whether a live socket is worth holding open — one device
    /// editing alone does not need one; twenty in a room do.
    online: usize = 0,
    /// Which transports the server offers, and which optional halves of the
    /// protocol it serves. Absent from an older server, which is why both
    /// default to empty and nothing branches on emptiness alone.
    transports: []const []const u8 = &.{},
    features: []const []const u8 = &.{},

    pub fn offers(self: Welcome, name: []const u8) bool {
        for (self.features) |f| if (std.mem.eql(u8, f, name)) return true;
        return false;
    }

    pub fn hasTransport(self: Welcome, name: []const u8) bool {
        for (self.transports) |t| if (std.mem.eql(u8, t, name)) return true;
        return false;
    }
};

pub const Joined = struct {
    rooms: []const []const u8,
    /// Connections sharing at least one of those rooms, this one included.
    online: usize,
};

pub const Peer = struct {
    device: DeviceId,
    name: []const u8,
    rooms: []const []const u8,
    transport: []const u8,
    connected_ms: u64,
};

pub const Records = struct {
    ops: []Op,
    /// Where to read from next.
    next_offset: u64,
    /// What the SERVER has stored for the group — which is what survives this
    /// process dying.
    committed: u64,
    lag: u64,
    more: bool,
};

pub const Pushed = struct {
    accepted: usize,
    duplicates: usize,
    rejected: usize,
    cursor: u64,
    first_error: ?[]const u8,
};

pub const Batch = struct {
    ops: []Op,
    cursor: u64,
    more: bool,
};

pub const Client = struct {
    allocator: std.mem.Allocator,
    io: Io,
    stream: net.Stream,
    /// Non-null when this connection is encrypted. When it is set, `stream`
    /// is owned BY THE SESSION — the session closes it — and no code outside
    /// `sendRaw`/`fillOnce` may touch it, or it would be writing plaintext
    /// onto a socket the peer is decrypting.
    tls: ?*tls_mod.Session = null,
    /// Bytes read but not yet consumed as a line.
    inbuf: std.ArrayList(u8) = .empty,
    /// The peer's last error message, kept so a failed call can be explained.
    ///
    /// OWNED BY THE CLIENT: allocated on `error.PeerRefused`, replaced (not
    /// accumulated) by the next refusal, and freed by `close`. It used to be
    /// handed out with no owner at all, which leaked one message per refusal —
    /// invisible in a CLI that exits immediately afterwards, and a slow bleed
    /// in a device runtime that retries a rejected token every thirty seconds.
    last_error: []const u8 = "",
    open: bool = true,
    /// Set by `close`, so a second close does nothing.
    closed: bool = false,
    transport: Transport = .line,
    /// HTTP only: lines written but not yet sent. One POST carries all of
    /// them, which is what makes a reconcile round trip one request instead
    /// of one per message.
    pending: std.ArrayList(u8) = .empty,
    /// HTTP only: the `Host` header value.
    host_header: []const u8 = "",
    /// HTTP only: the `hello` line, replayed at the head of every request
    /// body.
    ///
    /// An HTTP request may arrive on a connection the server has never
    /// authenticated — through a load balancer, that is the normal case — so
    /// the credential has to travel with the request rather than with the
    /// socket. Owned by the client.
    session_hello: []const u8 = "",
    /// Set once a `welcome` has been read. Until then a request carries the
    /// caller's own hello and its welcome belongs to the caller; afterwards
    /// the hello is a REPLAY and its welcome is noise to be swallowed.
    http_authed: bool = false,
    /// Whether the peer said it serves the HTTP bridge, from `welcome`.
    peer_http: bool = false,
    peer_ws: bool = false,
    /// Devices the peer reported as connected at `hello` time. A client uses
    /// it to decide whether a live socket is worth holding.
    peer_online: usize = 0,

    pub fn connect(allocator: std.mem.Allocator, io: Io, endpoint: Endpoint) !Client {
        return connectWith(allocator, io, endpoint, .{});
    }

    /// Connect, and negotiate the chosen transport before returning.
    pub fn connectWith(
        allocator: std.mem.Allocator,
        io: Io,
        endpoint: Endpoint,
        options: ConnectOptions,
    ) !Client {
        var self = try dial(allocator, io, endpoint, options.tls_verify, options.tls_ca_file, options.tls_detail_out);
        errdefer self.close();

        self.host_header = try allocator.dupe(u8, hostOf(endpoint));
        switch (options.transport) {
            .line => self.transport = .line,
            .http => self.transport = .http,
            .websocket => {
                self.upgrade(options.origin) catch |e| {
                    if (!options.fallback_to_http) return e;
                    // The socket is unusable after a refused upgrade — the
                    // server has already written an HTTP error onto it — so
                    // the fallback is a NEW connection, not a mode change on
                    // this one.
                    self.close();
                    self = try dial(allocator, io, endpoint, options.tls_verify, options.tls_ca_file, options.tls_detail_out);
                    self.host_header = try allocator.dupe(u8, hostOf(endpoint));
                    self.transport = .http;
                    return self;
                };
                self.transport = .websocket;
            },
        }
        return self;
    }

    fn hostOf(endpoint: Endpoint) []const u8 {
        return switch (endpoint) {
            .tcp => |t| t.host,
            // A unix socket has no host. `localhost` is what an HTTP request
            // over one has to say, and what every server ignores.
            .unix => "localhost",
        };
    }

    /// Perform the WebSocket upgrade on an open socket.
    fn upgrade(self: *Client, origin: ?[]const u8) !void {
        var raw: [16]u8 = undefined;
        self.io.random(&raw);
        var key_buf: [24]u8 = undefined;
        const key = std.base64.standard.Encoder.encode(&key_buf, &raw);

        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(self.allocator);
        // `/sync` rather than `/`: the path a proxy's route rule will match,
        // and the same one the HTTP bridge answers on.
        try ws.writeClientHandshake(self.allocator, &out, self.host_header, "/sync", key, origin);
        try self.sendRaw(out.items);

        // Read the response head. It arrives in one segment in practice, and
        // the loop is for when it does not.
        while (std.mem.indexOf(u8, self.inbuf.items, "\r\n\r\n") == null) {
            if (self.inbuf.items.len > http.max_head_bytes) return error.UpgradeRefused;
            try self.fillOnce();
        }
        const end = std.mem.indexOf(u8, self.inbuf.items, "\r\n\r\n").? + 4;
        if (!ws.clientHandshakeAccepted(self.inbuf.items[0..end], key)) return error.UpgradeRefused;
        self.dropFront(end);
    }

    fn dial(
        allocator: std.mem.Allocator,
        io: Io,
        endpoint: Endpoint,
        verify: tls_mod.Verify,
        ca_file: ?[]const u8,
        detail_out: ?*[]const u8,
    ) !Client {
        const stream = switch (endpoint) {
            .unix => |path| blk: {
                const ua = try net.UnixAddress.init(path);
                break :blk try ua.connect(io);
            },
            .tcp => |t| blk: {
                // An IP literal connects directly; a name is resolved. Trying
                // the literal first means a sync to 127.0.0.1 never touches
                // DNS, which matters on a device whose resolver is the thing
                // that is broken.
                if (net.IpAddress.parse(t.host, t.port)) |addr| {
                    break :blk try addr.connect(io, .{ .mode = .stream });
                } else |_| {}
                const host = try net.HostName.init(t.host);
                break :blk try host.connect(io, t.port, .{ .mode = .stream });
            },
        };

        const wants_tls = switch (endpoint) {
            .tcp => |t| t.tls,
            .unix => false,
        };
        if (!wants_tls) return .{ .allocator = allocator, .io = io, .stream = stream };

        // The handshake owns the stream only once it succeeds, so this is the
        // one place that closes it on failure.
        const session = tls_mod.Session.start(allocator, io, stream, .{
            .host = hostOf(endpoint),
            .verify = verify,
            .ca_file = ca_file,
            .detail_out = detail_out,
        }) catch |e| {
            stream.close(io);
            return e;
        };
        return .{
            .allocator = allocator,
            .io = io,
            .stream = stream,
            .tls = session,
        };
    }

    /// Release everything. IDEMPOTENT: calling it twice is a no-op.
    ///
    /// It has to be. The transport fallback closes a refused connection and
    /// then dials a fresh one, and the `errdefer` guarding that would close
    /// the first a second time if the dial failed; a caller that closes
    /// explicitly and also defers a close is the same mistake from the other
    /// side. Both used to free the read buffer twice.
    pub fn close(self: *Client) void {
        if (self.closed) return;
        self.closed = true;
        if (self.open) {
            // Exactly one of these owns the socket. Closing both would close
            // the same descriptor twice, which on a busy process means closing
            // a descriptor some other connection has since been handed.
            if (self.tls) |session| {
                session.close();
                self.tls = null;
            } else {
                self.stream.close(self.io);
            }
            self.open = false;
        }
        self.inbuf.deinit(self.allocator);
        self.pending.deinit(self.allocator);
        if (self.host_header.len > 0) self.allocator.free(self.host_header);
        self.host_header = "";
        if (self.session_hello.len > 0) self.allocator.free(self.session_hello);
        self.session_hello = "";
        self.clearError();
    }

    fn clearError(self: *Client) void {
        if (self.last_error.len > 0) self.allocator.free(self.last_error);
        self.last_error = "";
    }

    /// Record the peer's refusal message, replacing any earlier one.
    ///
    /// A failed dupe leaves the message empty rather than turning a refusal
    /// into `OutOfMemory`: the caller asked why the peer said no, and
    /// "unknown" is a better answer to that question than a different error.
    fn setError(self: *Client, text: []const u8) void {
        self.clearError();
        self.last_error = self.allocator.dupe(u8, text) catch "";
    }

    /// Bytes straight onto the socket, whatever the transport.
    fn sendRaw(self: *Client, bytes: []const u8) !void {
        if (self.tls) |session| {
            session.write(bytes) catch return error.ConnectionClosed;
            return;
        }
        var buf: [4096]u8 = undefined;
        var w = self.stream.writer(self.io, &buf);
        w.interface.writeAll(bytes) catch return error.ConnectionClosed;
        w.interface.flush() catch return error.ConnectionClosed;
    }

    /// Public so a test can put a deliberately malformed line on the wire;
    /// ordinary callers use the typed methods below.
    ///
    /// Over HTTP this does not reach the network: the line is queued, and the
    /// first read flushes everything queued as ONE request. That is what
    /// makes `hello` + `pull` a single round trip rather than two, which on a
    /// link with 300 ms of latency is the difference between a catch-up that
    /// feels instant and one that does not.
    pub fn sendLine(self: *Client, line: []const u8) !void {
        switch (self.transport) {
            .line => try self.sendRaw(line),
            .websocket => {
                var out: std.ArrayList(u8) = .empty;
                defer out.deinit(self.allocator);
                var mask: [4]u8 = undefined;
                self.io.random(&mask);
                try ws.writeMaskedFrame(
                    self.allocator,
                    &out,
                    .text,
                    std.mem.trimEnd(u8, line, "\n"),
                    mask,
                );
                try self.sendRaw(out.items);
            },
            .http => try self.pending.appendSlice(self.allocator, line),
        }
    }

    /// Read more bytes into `inbuf`. End of stream is a closed connection.
    fn fillOnce(self: *Client) !void {
        var chunk: [16 * 1024]u8 = undefined;
        const n = if (self.tls) |session|
            session.read(&chunk) catch return error.ConnectionClosed
        else blk: {
            var data: [1][]u8 = .{&chunk};
            break :blk self.stream.read(self.io, &data) catch return error.ConnectionClosed;
        };
        if (n == 0) return error.ConnectionClosed;
        try self.inbuf.appendSlice(self.allocator, chunk[0..n]);
    }

    fn dropFront(self: *Client, n: usize) void {
        const rest = self.inbuf.items[n..];
        std.mem.copyForwards(u8, self.inbuf.items[0..rest.len], rest);
        self.inbuf.shrinkRetainingCapacity(rest.len);
    }

    /// Send everything queued as one `POST /sync`, and buffer the reply lines.
    fn flushHttp(self: *Client) !void {
        const a = self.allocator;
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(a);
        // The credential travels with the request, not with the socket — so
        // every request after the first replays the hello, and every request
        // after the first therefore gets a `welcome` nobody asked for. It is
        // swallowed below. Without that, each reply is read one line out of
        // step with the call that is waiting for it, which surfaces as
        // `UnexpectedReply` on the SECOND message of every session.
        const replayed = self.http_authed and self.session_hello.len > 0;
        if (replayed) try body.appendSlice(a, self.session_hello);
        try body.appendSlice(a, self.pending.items);
        self.pending.clearRetainingCapacity();

        var req: std.ArrayList(u8) = .empty;
        defer req.deinit(a);
        try req.appendSlice(a, "POST /sync HTTP/1.1\r\n");
        try req.print(a, "Host: {s}\r\n", .{self.host_header});
        try req.appendSlice(a, "Content-Type: application/x-ndjson\r\n");
        try req.print(a, "Content-Length: {d}\r\n", .{body.items.len});
        try req.appendSlice(a, "Connection: keep-alive\r\n\r\n");
        try req.appendSlice(a, body.items);
        try self.sendRaw(req.items);

        // Read exactly one response: head, then Content-Length bytes.
        var head_len: usize = 0;
        var total: usize = 0;
        while (true) {
            if (std.mem.indexOf(u8, self.inbuf.items, "\r\n\r\n")) |i| {
                const parsed = http.parseResponse(self.inbuf.items[0 .. i + 4]) catch
                    return error.UnexpectedReply;
                const r = parsed orelse return error.UnexpectedReply;
                head_len = r.head_len;
                total = r.totalLen();
                // A refusal from the bridge itself — a 403 for an origin, a
                // 404 for a path, a 413 for an oversized push — is not a
                // protocol line and must not be parsed as one.
                if (r.status != 200) {
                    self.setError(r.status_line);
                    return error.PeerRefused;
                }
                if (self.inbuf.items.len >= total) break;
            } else if (self.inbuf.items.len > http.max_head_bytes) {
                return error.UnexpectedReply;
            }
            try self.fillOnce();
        }
        // Drop the head; what remains at the front is the reply lines, which
        // is exactly what `readLine` expects to find.
        const rest = self.inbuf.items[head_len..total];
        std.mem.copyForwards(u8, self.inbuf.items[0..rest.len], rest);
        const tail = self.inbuf.items[total..];
        std.mem.copyForwards(u8, self.inbuf.items[rest.len..][0..tail.len], tail);
        self.inbuf.shrinkRetainingCapacity(rest.len + tail.len);

        // Drop the replayed hello's answer — but only if it IS that answer. A
        // request whose hello was refused answers with an error instead, and
        // swallowing that would hide the one thing the caller needs to know.
        if (replayed) {
            if (std.mem.indexOfScalar(u8, self.inbuf.items, '\n')) |nl| {
                if (std.mem.indexOf(u8, self.inbuf.items[0..nl], "\"t\":\"welcome\"") != null) {
                    self.dropFront(nl + 1);
                }
            }
        }
    }

    /// Pull one line out of a WebSocket frame stream into `inbuf`.
    fn fillFromFrames(self: *Client) !void {
        while (true) {
            const maybe = ws.parseServerHeader(self.inbuf.items) catch return error.UnexpectedReply;
            if (maybe) |f| {
                const total: usize = @intCast(f.totalLen());
                if (self.inbuf.items.len >= total) {
                    const payload = try self.allocator.dupe(u8, self.inbuf.items[f.header_len..total]);
                    defer self.allocator.free(payload);
                    if (f.masked) ws.unmask(payload, f.mask, 0);
                    self.dropFront(total);
                    switch (f.opcode) {
                        .text, .binary, .continuation => {
                            // The line protocol is newline-framed and a frame
                            // is not, so the newline is put back: everything
                            // above this point reads lines.
                            try self.inbuf.appendSlice(self.allocator, payload);
                            try self.inbuf.append(self.allocator, '\n');
                            return;
                        },
                        .close => return error.ConnectionClosed,
                        // A ping is answered and does not surface as a message.
                        .ping => {
                            var out: std.ArrayList(u8) = .empty;
                            defer out.deinit(self.allocator);
                            var mask: [4]u8 = undefined;
                            self.io.random(&mask);
                            try ws.writeMaskedFrame(self.allocator, &out, .pong, payload, mask);
                            try self.sendRaw(out.items);
                            continue;
                        },
                        .pong => continue,
                        // A reserved opcode means the peer is speaking an
                        // extension nobody negotiated. Treated as a protocol
                        // error rather than skipped: skipping leaves the
                        // stream framed by guesswork.
                        else => return error.UnexpectedReply,
                    }
                }
            }
            try self.fillOnce();
        }
    }

    /// Read one line, without its newline. Borrows nothing: the slice lives in
    /// `arena`.
    fn readLine(self: *Client, arena: std.mem.Allocator) ![]const u8 {
        while (true) {
            if (std.mem.indexOfScalar(u8, self.inbuf.items, '\n')) |i| {
                const line = try arena.dupe(u8, self.inbuf.items[0..i]);
                // Shift the remainder down. Replies are small and arrive one at
                // a time, so the copy is cheaper than the bookkeeping a ring
                // buffer would need.
                self.dropFront(i + 1);
                return line;
            }
            if (self.inbuf.items.len > proto.max_line_len) return error.LineTooLong;

            switch (self.transport) {
                .line => try self.fillOnce(),
                .websocket => try self.fillFromFrames(),
                .http => {
                    // Nothing buffered and nothing queued means the caller is
                    // waiting for a reply to a request it never sent.
                    if (self.pending.items.len == 0) return error.ConnectionClosed;
                    try self.flushHttp();
                },
            }
        }
    }

    fn expect(self: *Client, arena: std.mem.Allocator, want: []const u8) !std.json.ObjectMap {
        const line = try self.readLine(arena);
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{}) catch
            return error.UnexpectedReply;
        const obj = switch (parsed) {
            .object => |o| o,
            else => return error.UnexpectedReply,
        };
        const t = switch (obj.get("t") orelse return error.UnexpectedReply) {
            .string => |s| s,
            else => return error.UnexpectedReply,
        };
        if (std.mem.eql(u8, t, "error")) {
            self.setError(switch (obj.get("message") orelse std.json.Value{ .string = "" }) {
                .string => |m| m,
                else => "",
            });
            return error.PeerRefused;
        }
        if (!std.mem.eql(u8, t, want)) return error.UnexpectedReply;
        return obj;
    }

    pub fn hello(
        self: *Client,
        arena: std.mem.Allocator,
        device: DeviceId,
        name: []const u8,
        token: []const u8,
        realm: []const u8,
    ) !Welcome {
        var line: std.ArrayList(u8) = .empty;
        try proto.writeHello(arena, &line, .{
            .realm = realm,
            .device = device,
            .name = name,
            .token = token,
        });
        // Over HTTP the credential travels with every request, so the hello
        // line is kept and replayed. Stored BEFORE the send, so a reply that
        // arrives on a fresh socket still finds it.
        if (self.transport == .http) {
            if (self.session_hello.len > 0) self.allocator.free(self.session_hello);
            self.session_hello = try self.allocator.dupe(u8, line.items);
        }
        try self.sendLine(line.items);

        const obj = try self.expect(arena, "welcome");
        const realm_text = switch (obj.get("realm") orelse return error.UnexpectedReply) {
            .string => |s| s,
            else => return error.UnexpectedReply,
        };
        const device_text = switch (obj.get("server_device") orelse return error.UnexpectedReply) {
            .string => |s| s,
            else => return error.UnexpectedReply,
        };
        return self.finishHello(arena, .{
            .realm_id = (DeviceId.parse(realm_text) catch return error.UnexpectedReply).raw,
            .realm_name = switch (obj.get("realm_name") orelse std.json.Value{ .string = "" }) {
                .string => |s| try arena.dupe(u8, s),
                else => "",
            },
            .server_device = DeviceId.parse(device_text) catch return error.UnexpectedReply,
            .cursor = u64Of(obj, "cursor"),
            .your_cursor = u64Of(obj, "your_cursor"),
            .online = @intCast(u64Of(obj, "online")),
            .transports = try stringArrayOf(arena, obj, "transports"),
            .features = try stringArrayOf(arena, obj, "features"),
        });
    }

    /// Read the welcome for a hello already sent, and record that the session
    /// is established. Split out so `hello` stays one function.
    fn finishHello(self: *Client, arena: std.mem.Allocator, w: Welcome) Welcome {
        _ = arena;
        self.http_authed = true;
        self.peer_online = w.online;
        self.peer_http = w.hasTransport("http");
        self.peer_ws = w.hasTransport("ws");
        return w;
    }

    /// Declare the rooms this connection is live in.
    pub fn join(self: *Client, arena: std.mem.Allocator, rooms: []const []const u8) !Joined {
        var line: std.ArrayList(u8) = .empty;
        try line.appendSlice(arena, "{\"t\":\"join\",\"rooms\":[");
        for (rooms, 0..) |r, i| {
            if (i != 0) try line.append(arena, ',');
            try value_mod.appendJsonString(arena, &line, r);
        }
        try line.appendSlice(arena, "]}\n");
        try self.sendLine(line.items);

        const obj = try self.expect(arena, "joined");
        return .{
            .rooms = try stringArrayOf(arena, obj, "rooms"),
            .online = @intCast(u64Of(obj, "online")),
        };
    }

    /// Who else is connected under `scope`.
    pub fn who(self: *Client, arena: std.mem.Allocator, scope: []const u8, deep: bool) ![]Peer {
        var line: std.ArrayList(u8) = .empty;
        try line.appendSlice(arena, "{\"t\":\"who\",\"scope\":");
        try value_mod.appendJsonString(arena, &line, scope);
        try line.print(arena, ",\"deep\":{s}}}\n", .{if (deep) "true" else "false"});
        try self.sendLine(line.items);

        const obj = try self.expect(arena, "who");
        const arr = switch (obj.get("devices") orelse return error.UnexpectedReply) {
            .array => |x| x,
            else => return error.UnexpectedReply,
        };
        const out = try arena.alloc(Peer, arr.items.len);
        for (arr.items, 0..) |item, i| {
            const o = switch (item) {
                .object => |x| x,
                else => return error.UnexpectedReply,
            };
            const dev_text = switch (o.get("device") orelse return error.UnexpectedReply) {
                .string => |x| x,
                else => return error.UnexpectedReply,
            };
            out[i] = .{
                .device = DeviceId.parse(dev_text) catch return error.UnexpectedReply,
                .name = switch (o.get("name") orelse std.json.Value{ .string = "" }) {
                    .string => |x| try arena.dupe(u8, x),
                    else => "",
                },
                .rooms = try stringArrayOf(arena, o, "rooms"),
                .transport = switch (o.get("transport") orelse std.json.Value{ .string = "" }) {
                    .string => |x| try arena.dupe(u8, x),
                    else => "",
                },
                .connected_ms = u64Of(o, "connected_ms"),
            };
        }
        return out;
    }

    /// Read a page of the durable stream for a named consumer group.
    pub fn consume(self: *Client, arena: std.mem.Allocator, req: proto.Consume) !Records {
        var line: std.ArrayList(u8) = .empty;
        try line.appendSlice(arena, "{\"t\":\"consume\",\"group\":");
        try value_mod.appendJsonString(arena, &line, req.group);
        try line.print(arena, ",\"from\":{d},\"resume_committed\":{s},\"limit\":{d},\"wait_ms\":{d},\"deep\":{s},\"partition\":", .{
            req.from,
            if (req.resume_committed) "true" else "false",
            req.limit,
            req.wait_ms,
            if (req.deep) "true" else "false",
        });
        try value_mod.appendJsonString(arena, &line, req.partition);
        try line.appendSlice(arena, ",\"collection\":");
        try value_mod.appendJsonString(arena, &line, req.collection);
        try line.appendSlice(arena, "}\n");
        try self.sendLine(line.items);

        const obj = try self.expect(arena, "records");
        const arr = switch (obj.get("ops") orelse return error.UnexpectedReply) {
            .array => |x| x,
            else => return error.UnexpectedReply,
        };
        const ops = try arena.alloc(Op, arr.items.len);
        for (arr.items, 0..) |item, i| ops[i] = try proto.parseOp(arena, item);
        return .{
            .ops = ops,
            .next_offset = u64Of(obj, "next_offset"),
            .committed = u64Of(obj, "committed"),
            .lag = u64Of(obj, "lag"),
            .more = switch (obj.get("more") orelse std.json.Value{ .bool = false }) {
                .bool => |b| b,
                else => false,
            },
        };
    }

    /// Store a consumer group's progress. Returns what the server stored,
    /// which is what holds compaction back.
    pub fn commit(self: *Client, arena: std.mem.Allocator, group: []const u8, offset: u64) !u64 {
        var line: std.ArrayList(u8) = .empty;
        try line.appendSlice(arena, "{\"t\":\"commit\",\"group\":");
        try value_mod.appendJsonString(arena, &line, group);
        try line.print(arena, ",\"offset\":{d}}}\n", .{offset});
        try self.sendLine(line.items);

        const obj = try self.expect(arena, "committed");
        return u64Of(obj, "offset");
    }

    pub fn push(self: *Client, arena: std.mem.Allocator, ops: []const Op) !Pushed {
        var line: std.ArrayList(u8) = .empty;
        try line.appendSlice(arena, "{\"t\":\"push\",\"ops\":[");
        for (ops, 0..) |o, i| {
            if (i != 0) try line.append(arena, ',');
            try proto.appendOpJson(arena, &line, o);
        }
        try line.appendSlice(arena, "]}\n");
        try self.sendLine(line.items);

        const obj = try self.expect(arena, "pushed");
        return .{
            .accepted = @intCast(u64Of(obj, "accepted")),
            .duplicates = @intCast(u64Of(obj, "duplicates")),
            .rejected = @intCast(u64Of(obj, "rejected")),
            .cursor = u64Of(obj, "cursor"),
            .first_error = switch (obj.get("error") orelse std.json.Value{ .null = {} }) {
                .string => |s| try arena.dupe(u8, s),
                else => null,
            },
        };
    }

    pub fn pull(self: *Client, arena: std.mem.Allocator, req: proto.Pull) !Batch {
        var line: std.ArrayList(u8) = .empty;
        try line.print(arena, "{{\"t\":\"pull\",\"since\":{d},\"limit\":{d},\"wait_ms\":{d},\"exclude_self\":{s},\"deep\":{s},\"partition\":\"{s}\",\"collection\":\"{s}\"}}\n", .{
            req.since,
            req.limit,
            req.wait_ms,
            if (req.exclude_self) "true" else "false",
            if (req.deep) "true" else "false",
            req.partition,
            req.collection,
        });
        try self.sendLine(line.items);

        const obj = try self.expect(arena, "batch");
        const arr = switch (obj.get("ops") orelse return error.UnexpectedReply) {
            .array => |x| x,
            else => return error.UnexpectedReply,
        };
        const ops = try arena.alloc(Op, arr.items.len);
        for (arr.items, 0..) |item, i| ops[i] = try proto.parseOp(arena, item);
        return .{
            .ops = ops,
            .cursor = u64Of(obj, "cursor"),
            .more = switch (obj.get("more") orelse std.json.Value{ .bool = false }) {
                .bool => |b| b,
                else => false,
            },
        };
    }

    pub fn ack(self: *Client, arena: std.mem.Allocator, cursor: u64) !u64 {
        var line: std.ArrayList(u8) = .empty;
        try line.print(arena, "{{\"t\":\"ack\",\"cursor\":{d}}}\n", .{cursor});
        try self.sendLine(line.items);
        const obj = try self.expect(arena, "acked");
        return u64Of(obj, "cursor");
    }

    /// The peer's materialised view of one document, as JSON, or null when it
    /// does not exist there.
    pub fn document(
        self: *Client,
        arena: std.mem.Allocator,
        partition: []const u8,
        collection: []const u8,
        doc: []const u8,
    ) !?[]const u8 {
        var line: std.ArrayList(u8) = .empty;
        try line.appendSlice(arena, "{\"t\":\"doc\",\"partition\":");
        try @import("value.zig").appendJsonString(arena, &line, partition);
        try line.appendSlice(arena, ",\"collection\":");
        try @import("value.zig").appendJsonString(arena, &line, collection);
        try line.appendSlice(arena, ",\"doc\":");
        try @import("value.zig").appendJsonString(arena, &line, doc);
        try line.appendSlice(arena, "}\n");
        try self.sendLine(line.items);

        const obj = try self.expect(arena, "docval");
        const v = obj.get("value") orelse return null;
        if (v == .null) return null;
        var out: std.ArrayList(u8) = .empty;
        try @import("value.zig").appendCanonical(arena, &out, v);
        return try out.toOwnedSlice(arena);
    }

    pub fn ping(self: *Client, arena: std.mem.Allocator) !void {
        try self.sendLine("{\"t\":\"ping\"}\n");
        _ = try self.expect(arena, "pong");
    }
};

fn u64Of(obj: std.json.ObjectMap, key: []const u8) u64 {
    return switch (obj.get(key) orelse return 0) {
        .integer => |i| if (i < 0) 0 else @intCast(i),
        else => 0,
    };
}

fn stringArrayOf(
    arena: std.mem.Allocator,
    obj: std.json.ObjectMap,
    key: []const u8,
) ![]const []const u8 {
    const arr = switch (obj.get(key) orelse return &[_][]const u8{}) {
        .array => |x| x,
        else => return &[_][]const u8{},
    };
    var out: std.ArrayList([]const u8) = .empty;
    for (arr.items) |item| switch (item) {
        .string => |sx| try out.append(arena, try arena.dupe(u8, sx)),
        else => {},
    };
    return out.toOwnedSlice(arena);
}

pub const SyncReport = struct {
    pushed: usize = 0,
    push_duplicates: usize = 0,
    push_rejected: usize = 0,
    pulled: usize = 0,
    pull_rejected: usize = 0,
    /// How many pulled ops were refused for a reason that may not hold next
    /// time. When this is non-zero the pull cursor was deliberately HELD
    /// below them, so the next sync asks for them again — see the note at
    /// the hold site. A caller that shows one line should show this one:
    /// it is the difference between "nothing happened" and "we are missing
    /// writes until the clock is fixed".
    pull_retryable: usize = 0,
    our_cursor: u64 = 0,
    their_cursor: u64 = 0,
    /// Both error strings are OWNED BY THE REPORT, duplicated out of the
    /// per-page scratch arena that is gone by the time a caller reads them.
    /// `deinit` is how they are given back; a caller that forgets it leaks one
    /// short string per failed sync, which is nothing in a CLI that exits and
    /// a steady drip in a daemon that syncs every minute.
    push_error: ?[]const u8 = null,
    pull_error: ?[]const u8 = null,

    pub fn deinit(self: *SyncReport, allocator: std.mem.Allocator) void {
        if (self.push_error) |e| allocator.free(e);
        if (self.pull_error) |e| allocator.free(e);
        self.push_error = null;
        self.pull_error = null;
    }
};

/// Which halves of a sync to run.
pub const Direction = enum {
    /// Send our ops; receive nothing.
    push,
    /// Receive their ops; send nothing.
    pull,
    /// Both, push first.
    both,
};

/// One full two-way sync of a local realm against a peer.
///
/// Push first, then pull. The order matters on a flaky link: pushing first
/// means our own offline writes are safe on the peer before we spend the
/// connection on receiving, and a connection that dies between the two has
/// still made progress. Both directions page, and the peer cursor is only
/// advanced after the page it covers has been applied — so an interrupted sync
/// resumes rather than restarts, and never skips.
pub fn syncOnce(
    allocator: std.mem.Allocator,
    store: *store_mod.Store,
    c: *Client,
    peer_key: []const u8,
    token: []const u8,
    /// How this device shows up in the peer's `hkm sync devices`. Empty sends
    /// the device id, which is at least unambiguous.
    name: []const u8,
    wall_ms: u64,
) !SyncReport {
    return syncDirected(allocator, store, c, peer_key, token, name, wall_ms, .both);
}

/// `syncOnce`, with one or both halves.
///
/// THE HALVES ARE NOT A SECOND IMPLEMENTATION, and that is the point of this
/// function existing at all. `hkm sync push` and `hkm sync pull` used to be a
/// hand-rolled copy of the loops below, carrying the same comment claiming
/// they were "built from the same function so a one-way sync cannot drift from
/// a two-way one". They were not, and it did: the fix that stops a TRANSIENT
/// refusal from being acknowledged — the guard further down, without which a
/// refused op is marked received, acked to the peer, and then legitimately
/// pruned by it — landed here and never reached the copy. `hkm sync pull`
/// could silently lose a write for a month afterwards.
///
/// One body, one guard, one place for the next fix to land.
pub fn syncDirected(
    allocator: std.mem.Allocator,
    store: *store_mod.Store,
    c: *Client,
    peer_key: []const u8,
    token: []const u8,
    name: []const u8,
    wall_ms: u64,
    direction: Direction,
) !SyncReport {
    var report: SyncReport = .{};
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var hex: [16]u8 = undefined;
    const label = if (name.len > 0) name else store.meta.device.text(&hex);
    const w = try c.hello(a, store.meta.device, label, token, "");
    // A device that pointed at the wrong server must find out now, not after
    // merging two unrelated data sets into one log — which is not an error that
    // can be undone.
    if (w.realm_id != store.meta.realm_id) return error.RealmMismatch;

    var cursors = store.peerCursor(peer_key);

    // Push is skipped entirely for a pull-only sync: no `changesSince`,
    // no cursor write, nothing offered.
    if (direction != .pull) {
        // ── push ──
        //
        // Everything at or below this point will have been OFFERED to the peer by
        // the time the loop ends — including ops that reached us from a third
        // replica, since they are in the same range. Recording it is what makes a
        // steady-state sync a true no-op: without it, the cursor only ever reaches
        // the last op we actually sent, so every sync re-uploaded the batch it had
        // just pulled, forever.
        const offered_through = store.log.lastSeq();
        while (true) {
            var scratch = std.heap.ArenaAllocator.init(allocator);
            defer scratch.deinit();
            const sa = scratch.allocator();

            const ours = try store.changesSince(sa, cursors.pushed, proto.max_batch, .{});
            if (ours.len == 0) break;
            const r = try c.push(sa, ours);
            report.pushed += r.accepted;
            report.push_duplicates += r.duplicates;
            report.push_rejected += r.rejected;
            if (r.first_error) |e| if (report.push_error == null) {
                report.push_error = try allocator.dupe(u8, e);
            };
            cursors.pushed = ours[ours.len - 1].seq;
            try store.setPeerCursor(peer_key, cursors);
            if (ours.len < proto.max_batch) break;
        }
        if (offered_through > cursors.pushed) {
            cursors.pushed = offered_through;
            try store.setPeerCursor(peer_key, cursors);
        }
    }

    if (direction != .push) {
        // ── pull ──
        while (true) {
            var scratch = std.heap.ArenaAllocator.init(allocator);
            defer scratch.deinit();
            const sa = scratch.allocator();

            const batch = try c.pull(sa, .{
                .since = cursors.pulled,
                .limit = proto.max_batch,
                .exclude_self = true,
            });
            if (batch.ops.len == 0) {
                cursors.pulled = @max(cursors.pulled, batch.cursor);
                try store.setPeerCursor(peer_key, cursors);
                // Acknowledge even with nothing to receive. "I have everything up
                // to N" is exactly what the peer's compaction needs to hear, and a
                // device that is up to date is the device most likely to be
                // pinning the prune horizon at zero by never saying so.
                _ = try c.ack(sa, cursors.pulled);
                break;
            }
            const before_apply = store.log.lastSeq();
            const outcome = store.applyRemote(batch.ops, wall_ms);
            report.pulled += outcome.accepted;
            report.pull_rejected += outcome.rejected;
            report.pull_retryable += outcome.retryable;
            if (outcome.first_error) |e| if (report.pull_error == null) {
                report.pull_error = try allocator.dupe(u8, e);
            };

            // Ops that came FROM this peer do not need to be sent BACK to it.
            //
            // Advancing the push cursor over them is what makes the next sync a
            // true no-op rather than a re-upload of the batch we just received.
            // Both guards matter: `cursors.pushed == before_apply` means there is
            // nothing unpushed underneath, and the count check means nothing ELSE
            // appended to the log while we were applying — another process sharing
            // this realm, whose local writes must not be skipped.
            const after_apply = store.log.lastSeq();
            if (cursors.pushed == before_apply and after_apply - before_apply == outcome.accepted) {
                cursors.pushed = after_apply;
            }

            // The batch's own cursor is the peer's authority on how far this page
            // reached; the last op's position is the fallback for a peer that sent
            // one without. Taking the maximum means a filtered pull — which can
            // skip ops we are not subscribed to — still advances past them instead
            // of asking for them again on every sync, forever.
            const last_op_seq = batch.ops[batch.ops.len - 1].seq;
            var advance_to = @max(batch.cursor, last_op_seq);

            // A TRANSIENT refusal must not be acknowledged.
            //
            // Advancing over a rejected op says "I have this" twice: the cursor
            // stops asking for it, and the `ack` below tells the PEER we have it,
            // after which the peer's compaction may legitimately reclaim the
            // record. So for a refusal that may not hold next time — a clock
            // further ahead than the drift ceiling, a local log at its ceiling —
            // advancing is not a delay, it is permanent loss of a write that the
            // sender believes is safely replicated. In an engine whose whole
            // claim is that the losing write is still there, that is the worst
            // bug available.
            //
            // So the cursor is held just BELOW the first such op, the page loop
            // stops, and the count is reported. The next sync asks again from
            // there. A permanently invalid op — a name that breaks the grammar —
            // is NOT held: re-requesting it returns the same bytes and the same
            // refusal forever, which would wedge the subscription.
            if (outcome.first_retryable_index) |i| {
                if (i < batch.ops.len) {
                    const stuck_at = batch.ops[i].seq;
                    if (stuck_at > 0) advance_to = @min(advance_to, stuck_at - 1);
                }
            }

            cursors.pulled = @max(cursors.pulled, advance_to);
            try store.setPeerCursor(peer_key, cursors);
            // Tell the peer how far we are, so its compaction knows what we have.
            _ = try c.ack(sa, cursors.pulled);
            if (outcome.retryable > 0) break;
            if (!batch.more) break;
        }
    }

    report.our_cursor = store.log.lastSeq();
    report.their_cursor = cursors.pulled;
    return report;
}

/// How `syncAndFollow` should behave.
pub const FollowOptions = struct {
    token: []const u8 = "",
    /// How this device appears in the peer's `devices` and in `who`.
    name: []const u8 = "",
    /// Rooms to declare once live. Empty joins none, which still syncs
    /// everything the token allows — a join is a statement of interest, not a
    /// filter on correctness.
    rooms: []const []const u8 = &.{},
    /// Pull this subtree while live. Empty is the whole realm.
    scope: []const u8 = "",
    deep: bool = true,
    /// How long each live pull may be held open by the server.
    wait_ms: u64 = 25_000,
    /// Stop after this many live pulls. Zero means "until told to stop",
    /// which is what a daemon wants and what a test does not.
    max_cycles: usize = 0,
    /// Checked between cycles. This is how a signal handler ends the loop.
    stop: ?*std.atomic.Value(bool) = null,
    /// Hold a live socket only when at least this many devices are connected.
    ///
    /// Zero — the default — always goes live. Above zero it is the "many
    /// devices online" rule made explicit: a lone device editing its own
    /// records gains nothing from a socket and can reconcile on a timer, while
    /// a room with other people in it needs changes in milliseconds.
    live_above: usize = 0,
    /// Passed to every connection the loop makes, including the re-dial after
    /// a dropped socket. A follow loop that silently relaxed verification on
    /// reconnect would be worse than one that never verified at all.
    tls_verify: tls_mod.Verify = .system,
    tls_ca_file: ?[]const u8 = null,
};

pub const FollowReport = struct {
    /// What the catch-up moved.
    reconcile: SyncReport = .{},
    /// Which transport the catch-up actually used. `.http` normally; `.line`
    /// when the server does not serve the HTTP bridge.
    reconcile_transport: Transport = .http,
    /// Which transport the live phase actually used — `.websocket` normally,
    /// `.http` when something between here and the realm ate the upgrade, and
    /// `.line` when the loop never went live at all.
    live_transport: Transport = .line,
    /// Live pulls completed.
    cycles: usize = 0,
    /// Ops received while live.
    received: usize = 0,
    /// Ops refused while live for a reason that may not hold next time. The
    /// cursor was held below them, so the loop will ask again — but a live
    /// follower runs unattended, so a caller that logs anything should log
    /// this. See the hold in the live loop.
    retryable: usize = 0,
    /// Devices the server reported connected when the live phase began.
    online: usize = 0,
    /// False when `live_above` was not met, so the caller knows the quiet
    /// path was taken deliberately rather than by failure.
    went_live: bool = false,

    pub fn deinit(self: *FollowReport, allocator: std.mem.Allocator) void {
        self.reconcile.deinit(allocator);
    }
};

/// One full catch-up over a named transport.
fn reconcile(
    allocator: std.mem.Allocator,
    io: Io,
    store: *store_mod.Store,
    endpoint: Endpoint,
    peer_key: []const u8,
    opts: FollowOptions,
    transport: Transport,
) !SyncReport {
    var c = try Client.connectWith(allocator, io, endpoint, .{
        .transport = transport,
        .tls_verify = opts.tls_verify,
        .tls_ca_file = opts.tls_ca_file,
    });
    defer c.close();
    return syncOnce(allocator, store, &c, peer_key, opts.token, opts.name, nowMs(io));
}

/// Reconcile, then stay live. The transport policy, as one call.
///
/// PHASE 1 — RECONCILE, OVER HTTP. Bounded, resumable, request/response. A
/// dropped link costs one page rather than the whole catch-up, which is the
/// difference that matters on a device that has been offline for a week and is
/// moving between cells while it catches up.
///
/// PHASE 2 — STAY LIVE, OVER A WEBSOCKET. The upgrade is attempted and HTTP
/// long-polling is the fallback, because the usual reason an upgrade fails is
/// a middlebox and a device that gives up there never syncs again.
///
/// Both phases use the SAME protocol and the same cursors, so an interrupted
/// run of either resumes from the realm's own stored position. Nothing about
/// the transport is load-bearing for correctness; it is load-bearing for how
/// quickly and how reliably the bytes arrive.
pub fn syncAndFollow(
    allocator: std.mem.Allocator,
    io: Io,
    store: *store_mod.Store,
    endpoint: Endpoint,
    peer_key: []const u8,
    opts: FollowOptions,
) !FollowReport {
    var report: FollowReport = .{};
    errdefer report.deinit(allocator);

    // ── phase 1: reconcile ──
    //
    // HTTP first, and the line protocol if the peer does not serve the HTTP
    // bridge — a server started with `--no-http`, or an older one. Falling
    // back rather than failing matters because the catch-up is the half a
    // device cannot skip: without it the device is live and wrong.
    report.reconcile_transport = .http;
    if (reconcile(allocator, io, store, endpoint, peer_key, opts, .http)) |r| {
        report.reconcile = r;
    } else |first| {
        // A refusal from the bridge itself (a 400 for a path it does not
        // serve) and a reply that is not a protocol line are both "this peer
        // has no HTTP bridge". Anything else — a rejected token, a closed
        // socket — would fail the same way over any transport, so it is
        // returned rather than retried.
        if (first != error.PeerRefused and first != error.UnexpectedReply) return first;
        report.reconcile_transport = .line;
        report.reconcile = reconcile(allocator, io, store, endpoint, peer_key, opts, .line) catch
            return first;
    }

    // ── phase 2: stay live ──
    var live = try Client.connectWith(allocator, io, endpoint, .{
        .transport = .websocket,
        .fallback_to_http = true,
        .tls_verify = opts.tls_verify,
        .tls_ca_file = opts.tls_ca_file,
    });
    defer live.close();
    report.live_transport = live.transport;

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var hex: [16]u8 = undefined;
    const label = if (opts.name.len > 0) opts.name else store.meta.device.text(&hex);
    const w = try live.hello(arena.allocator(), store.meta.device, label, opts.token, "");
    if (w.realm_id != store.meta.realm_id) return error.RealmMismatch;
    report.online = w.online;

    if (opts.rooms.len > 0) {
        const joined = try live.join(arena.allocator(), opts.rooms);
        report.online = joined.online;
    }

    // The "many devices online" gate. Below the threshold there is nobody to
    // be live FOR, and the caller reconciles again on its own schedule.
    if (opts.live_above > 0 and report.online < opts.live_above) {
        report.live_transport = .line;
        return report;
    }
    report.went_live = true;

    var cursors = store.peerCursor(peer_key);
    while (true) {
        if (opts.stop) |flag| if (flag.load(.seq_cst)) break;
        if (opts.max_cycles != 0 and report.cycles >= opts.max_cycles) break;

        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        const sa = scratch.allocator();

        const batch = live.pull(sa, .{
            .since = cursors.pulled,
            .limit = proto.max_batch,
            .wait_ms = opts.wait_ms,
            .partition = opts.scope,
            .deep = opts.deep,
            .exclude_self = true,
        }) catch |e| switch (e) {
            // A live socket that dies is the expected ending, not a failure:
            // the caller reconnects and the cursors make that free.
            error.ConnectionClosed => break,
            else => return e,
        };
        report.cycles += 1;

        if (batch.ops.len > 0) {
            const outcome = store.applyRemote(batch.ops, nowMs(io));
            report.received += outcome.accepted;
            report.retryable += outcome.retryable;
            const last_op_seq = batch.ops[batch.ops.len - 1].seq;
            var advance_to = @max(batch.cursor, last_op_seq);
            // Same hold as `syncOnce` — see the long note there. A live
            // subscription is MORE exposed to this, not less: it runs
            // unattended for hours, so a transient refusal silently skipped
            // here is a write nobody ever notices is missing.
            if (outcome.first_retryable_index) |i| {
                if (i < batch.ops.len) {
                    const stuck_at = batch.ops[i].seq;
                    if (stuck_at > 0) advance_to = @min(advance_to, stuck_at - 1);
                }
            }
            cursors.pulled = @max(cursors.pulled, advance_to);
        } else {
            cursors.pulled = @max(cursors.pulled, batch.cursor);
        }
        try store.setPeerCursor(peer_key, cursors);
        _ = live.ack(sa, cursors.pulled) catch break;
    }
    return report;
}

fn nowMs(io: Io) u64 {
    const ms = Io.Timestamp.now(io, .real).toMilliseconds();
    return if (ms < 0) 0 else @intCast(ms);
}

// ───────────────────────────── tests ─────────────────────────────
//
// The round-trip tests live in server.zig, where there is a server to talk to.

const testing = std.testing;

test "endpoints parse the four spellings" {
    const tcp = Endpoint.parse("10.0.0.5:4321");
    try testing.expectEqualStrings("10.0.0.5", tcp.tcp.host);
    try testing.expectEqual(@as(u16, 4321), tcp.tcp.port);

    const bare = Endpoint.parse("sync.example.org");
    try testing.expectEqualStrings("sync.example.org", bare.tcp.host);
    try testing.expectEqual(default_port, bare.tcp.port);

    const sock = Endpoint.parse("unix:/var/run/hkm-sync.sock");
    try testing.expectEqualStrings("/var/run/hkm-sync.sock", sock.unix);

    const path = Endpoint.parse("/tmp/x.sock");
    try testing.expectEqualStrings("/tmp/x.sock", path.unix);

    // A non-numeric port is a hostname with a colon in it, not a parse failure
    // that loses the whole endpoint.
    const odd = Endpoint.parse("host:notaport");
    try testing.expectEqualStrings("host:notaport", odd.tcp.host);
}

test "a URL scheme decides TLS and the default port" {
    const https = Endpoint.parse("https://realm.example.com");
    try testing.expectEqualStrings("realm.example.com", https.tcp.host);
    try testing.expectEqual(@as(u16, 443), https.tcp.port);
    try testing.expect(https.tcp.tls);
    try testing.expect(!https.isCleartextNetwork());

    // wss is the same transport decision as https: the WebSocket upgrade
    // happens inside TLS, not beside it.
    const wss = Endpoint.parse("wss://realm.example.com:8443");
    try testing.expectEqual(@as(u16, 8443), wss.tcp.port);
    try testing.expect(wss.tcp.tls);

    const plain = Endpoint.parse("http://box.local");
    try testing.expectEqual(@as(u16, 80), plain.tcp.port);
    try testing.expect(!plain.tcp.tls);
    try testing.expect(plain.isCleartextNetwork());

    // A path is dropped: this protocol's paths are fixed, so a pasted
    // `https://host/sync` has to mean the host and not a hostname with a
    // slash in it.
    const with_path = Endpoint.parse("https://realm.example.com/sync");
    try testing.expectEqualStrings("realm.example.com", with_path.tcp.host);
    try testing.expect(with_path.tcp.tls);

    // THE COMPATIBILITY CLAUSE. Every existing script, doc example and test
    // spells the endpoint without a scheme, and none of them changed meaning:
    // still cleartext, still port 9777.
    const bare = Endpoint.parse("sync.example.org");
    try testing.expect(!bare.tcp.tls);
    try testing.expectEqual(default_port, bare.tcp.port);
    const hostport = Endpoint.parse("10.0.0.5:4321");
    try testing.expect(!hostport.tcp.tls);
    try testing.expectEqual(@as(u16, 4321), hostport.tcp.port);

    // A unix socket is never "cleartext network": it never reaches one.
    try testing.expect(!Endpoint.parse("unix:/tmp/s.sock").isCleartextNetwork());
}

test "a TLS endpoint prints its scheme, a cleartext one prints as before" {
    var buf: [64]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try Endpoint.parse("https://a.example:443").format(&w);
    try testing.expectEqualStrings("https://a.example:443", w.buffered());

    var buf2: [64]u8 = undefined;
    var w2 = std.Io.Writer.fixed(&buf2);
    try Endpoint.parse("a.example:9777").format(&w2);
    try testing.expectEqualStrings("a.example:9777", w2.buffered());
}
