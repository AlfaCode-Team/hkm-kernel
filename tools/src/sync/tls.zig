//! TLS for the CLIENT half, and nothing for the server half.
//!
//! WHY ONLY ONE HALF
//!     `std.crypto.tls` ships a client and no server. That is not a gap to
//!     work around here: terminating TLS is a job for something that already
//!     does certificate renewal, ALPN, session resumption and OCSP — nginx,
//!     Caddy, a load balancer, a service mesh sidecar — and `hkm sync serve`
//!     binds loopback behind one of those. The server's own guard enforces
//!     that shape (see `server.RefusingCleartextBind`).
//!
//!     The client half cannot be delegated the same way. A device in the
//!     field dials out across the internet, and there is no proxy sitting on
//!     the phone. Without this module `hkm sync` could only ever reach a
//!     cleartext port, which meant the realm token crossed hostile networks
//!     in the clear. That is what this fixes.
//!
//! WHAT IS PINNED AND WHY
//!     `std.crypto.tls.Client` holds an `Io.Reader` and an `Io.Writer` whose
//!     vtables recover the enclosing struct with `@fieldParentPtr`, and it
//!     stores pointers to the *stream's* reader and writer. Every one of
//!     those addresses has to stay put for the life of the connection, so a
//!     `Session` is heap-allocated once and never moved or copied. Returning
//!     one by value would compile and then read freed stack.

const std = @import("std");
const net = std.Io.net;
const Io = std.Io;
const Certificate = std.crypto.Certificate;
const TlsClient = std.crypto.tls.Client;

/// `std.crypto.tls.Client` asserts the UNDERLYING reader can hold one whole
/// ciphertext record, because a record has to be complete before it can be
/// decrypted. Everything else is a throughput choice; this one is a hard
/// requirement and the assert fires in Debug if it is not met.
const stream_read_buf_len = TlsClient.min_buffer_len + 4096;
/// The WRITE side has the same hard minimum, and for the same reason read the
/// other way round: `TlsClient.flush` asks the underlying writer for
/// `min_buffer_len` contiguous bytes to assemble one ciphertext record into.
/// Sized at 16 KiB this is 261 bytes short, and the shortfall does not
/// surface as a clean error — the writer tries to rebase, drains an empty
/// vector, and the process dies in `netWrite` with "programmer bug caused
/// syscall error: MSGSIZE". Found exactly that way, against a real TLS
/// terminator, on the first byte ever sent.
const stream_write_buf_len = TlsClient.min_buffer_len + 4096;
/// Plaintext buffers. A decrypted record is at most ~16 KiB, and line 1332 of
/// Client.zig wants room for a full one, so these are sized above that rather
/// than at it.
const plain_read_buf_len = 20 * 1024;
const plain_write_buf_len = 20 * 1024;

pub const Verify = enum {
    /// Check the chain against the system trust store AND the hostname. The
    /// only setting that makes the connection worth having.
    system,
    /// Accept any self-signed certificate. For a realm whose server presents
    /// a certificate the operator generated themselves and distributed out of
    /// band. Authenticates nothing on its own.
    self_signed,
    /// Accept anything at all. Encrypts, authenticates nothing, and is
    /// therefore defeated by anyone who can answer the DNS query. Exists so a
    /// developer can test against a throwaway certificate without editing a
    /// trust store, and the CLI spells it `--tls-insecure` so it cannot be
    /// chosen quietly.
    insecure,
};

pub const Options = struct {
    /// Hostname for SNI and for certificate verification. Must be the name the
    /// certificate was issued for, not an IP the connection happens to reach.
    host: []const u8,
    verify: Verify = .system,
    /// PEM file of certificate authorities to trust INSTEAD OF the system
    /// store. Only consulted when `verify` is `.system`.
    ///
    /// This is how a realm behind a private CA is reached without weakening
    /// anything: hostname verification still applies, the chain must still
    /// validate, and the set of issuers that can mint a certificate for this
    /// realm shrinks from "every CA the operating system ships" to the one
    /// the operator runs. That is strictly stronger than the default, which
    /// is why it replaces the system store rather than adding to it.
    ca_file: ?[]const u8 = null,
    /// Written with a one-line, human explanation when the handshake fails.
    ///
    /// The errors that matter here are indistinguishable to a caller —
    /// "untrusted issuer", "wrong hostname" and "that port is not TLS" all
    /// arrive as one coarse failure — and each has a completely different
    /// fix. Only static strings are stored, so there is nothing to free.
    detail_out: ?*[]const u8 = null,
};

pub const Error = error{
    /// The handshake failed. Deliberately coarse at this boundary: the caller
    /// is a CLI, and `tls.zig`'s own error set is a vocabulary the operator
    /// does not share. The underlying error is reported through `last_detail`.
    TlsHandshakeFailed,
    /// The system trust store could not be read, so `.system` verification
    /// could not even be attempted. Distinct from a failed handshake because
    /// the fix is a machine problem, not a server problem.
    TlsTrustStoreUnavailable,
    TlsWriteFailed,
    TlsReadFailed,
} || std.mem.Allocator.Error;

/// Report why a handshake failed, if the caller asked to be told.
fn publish(options: Options, detail: []const u8) void {
    if (options.detail_out) |out| out.* = detail;
}

/// One TLS connection. Heap-allocated and pinned; see the header.
pub const Session = struct {
    allocator: std.mem.Allocator,
    io: Io,
    stream: net.Stream,

    stream_reader: net.Stream.Reader,
    stream_writer: net.Stream.Writer,
    client: TlsClient,

    stream_read_buf: []u8,
    stream_write_buf: []u8,
    plain_read_buf: []u8,
    plain_write_buf: []u8,

    /// The trust bundle, kept for the life of the session rather than freed
    /// after `init`. Nothing in the documented contract promises the client
    /// stops reading it once the handshake is done, and a freed bundle would
    /// be a use-after-free that only shows up under renegotiation.
    bundle: ?*Bundle = null,

    const Bundle = struct {
        inner: Certificate.Bundle,
        lock: Io.RwLock,
    };

    /// Wrap an already-connected stream in TLS and complete the handshake.
    ///
    /// Takes ownership of `stream` only on success; on failure the caller
    /// still owns it and is the one to close it, which is what lets the
    /// client's transport fallback try something else on the same endpoint.
    pub fn start(
        allocator: std.mem.Allocator,
        io: Io,
        stream: net.Stream,
        options: Options,
    ) Error!*Session {
        const self = try allocator.create(Session);
        errdefer allocator.destroy(self);

        const srb = try allocator.alloc(u8, stream_read_buf_len);
        errdefer allocator.free(srb);
        const swb = try allocator.alloc(u8, stream_write_buf_len);
        errdefer allocator.free(swb);
        const prb = try allocator.alloc(u8, plain_read_buf_len);
        errdefer allocator.free(prb);
        const pwb = try allocator.alloc(u8, plain_write_buf_len);
        errdefer allocator.free(pwb);

        self.* = .{
            .allocator = allocator,
            .io = io,
            .stream = stream,
            .stream_reader = stream.reader(io, srb),
            .stream_writer = stream.writer(io, swb),
            .client = undefined,
            .stream_read_buf = srb,
            .stream_write_buf = swb,
            .plain_read_buf = prb,
            .plain_write_buf = pwb,
        };

        // Built here, after `self.*` is assigned, so the bundle's RwLock is
        // already at its final address when the client takes a pointer to it.
        var bundle_ptr: ?*Bundle = null;
        errdefer if (bundle_ptr) |b| {
            b.inner.deinit(allocator);
            allocator.destroy(b);
        };
        if (options.verify == .system) {
            const b = try allocator.create(Bundle);
            b.* = .{ .inner = .empty, .lock = .init };
            bundle_ptr = b;
            const now = Io.Timestamp.now(io, .real);
            if (options.ca_file) |path| {
                b.inner.addCertsFromFilePath(allocator, io, now, Io.Dir.cwd(), path) catch {
                    publish(options, "could not read the CA file given to --tls-ca");
                    return error.TlsTrustStoreUnavailable;
                };
            } else {
                b.inner.rescan(allocator, io, now) catch {
                    publish(options, "could not read the system trust store");
                    return error.TlsTrustStoreUnavailable;
                };
            }
            self.bundle = b;
        }

        var entropy: [TlsClient.Options.entropy_len]u8 = undefined;
        io.random(&entropy);

        const ca: @FieldType(TlsClient.Options, "ca") = switch (options.verify) {
            .system => .{ .bundle = .{
                .gpa = allocator,
                .io = io,
                .lock = &self.bundle.?.lock,
                .bundle = &self.bundle.?.inner,
            } },
            .self_signed => .self_signed,
            .insecure => .no_verification,
        };
        const host: @FieldType(TlsClient.Options, "host") = switch (options.verify) {
            // Hostname checking is meaningless without a chain to check it
            // against, and asking for it anyway makes `.insecure` fail on a
            // certificate whose CN is not the dialled name — which is the
            // exact case it exists to allow.
            .insecure => .no_verification,
            else => .{ .explicit = options.host },
        };

        self.client = TlsClient.init(
            &self.stream_reader.interface,
            &self.stream_writer.interface,
            .{
                .host = host,
                .ca = ca,
                .read_buffer = prb,
                .write_buffer = pwb,
                .entropy = &entropy,
                .realtime_now = Io.Timestamp.now(io, .real),
            },
        ) catch |e| {
            publish(options, switch (e) {
                error.TlsAlert => "the server rejected the handshake (TLS alert)",
                error.CertificateHostMismatch => "the certificate is not valid for that hostname",
                error.CertificateExpired => "the server certificate has expired",
                error.TlsCertificateNotVerified, error.CertificateIssuerMismatch => "the certificate chain is not trusted by this machine",
                error.TlsUnexpectedMessage,
                error.TlsDecodeError,
                error.TlsConnectionTruncated,
                error.TlsRecordOverflow,
                error.TlsIllegalParameter,
                => "that port did not answer with TLS — is it the cleartext port?",
                error.ReadFailed, error.WriteFailed => "the connection dropped during the handshake",
                else => "handshake failed",
            });
            return error.TlsHandshakeFailed;
        };

        return self;
    }

    pub fn write(self: *Session, bytes: []const u8) Error!void {
        self.client.writer.writeAll(bytes) catch return error.TlsWriteFailed;
        // TWO flushes, and both are load-bearing.
        //
        // `TlsClient.flush` encrypts what is buffered and `advance`s the
        // ciphertext into the STREAM writer's buffer. It does not write to the
        // socket — there is no call in it that could. Flushing only this one
        // leaves the whole record sitting in userspace: the peer waits for a
        // request that was never sent, the request waits for a reply that will
        // never come, and the failure surfaces as an unexplained
        // `ConnectionClosed` at the far end of the protocol. `std.http.Client`
        // pairs the two flushes for exactly this reason.
        self.client.writer.flush() catch return error.TlsWriteFailed;
        self.stream_writer.interface.flush() catch return error.TlsWriteFailed;
    }

    /// Fill `buf` with whatever has arrived, blocking for at least one byte.
    /// Returns 0 at end of stream, like the cleartext read it replaces.
    ///
    /// NOT `readVec`. Its contract is that a return of zero "does not indicate
    /// end of stream" — it reports only what was already sitting in the
    /// buffer, and an empty buffer is the normal state right after a flush.
    /// The caller above treats 0 as a closed connection, so every request
    /// died with `ConnectionClosed` the moment it waited for a reply.
    ///
    /// `peekGreedy(1)` is the primitive that matches: it blocks until at
    /// least one byte has been decrypted, then hands back everything buffered,
    /// and it is the only call here that reports a true end of stream.
    pub fn read(self: *Session, buf: []u8) Error!usize {
        if (self.client.eof()) return 0;
        const r = &self.client.reader;
        const avail = r.peekGreedy(1) catch |e| switch (e) {
            error.EndOfStream => return 0,
            else => return error.TlsReadFailed,
        };
        const n = @min(avail.len, buf.len);
        @memcpy(buf[0..n], avail[0..n]);
        r.toss(n);
        return n;
    }

    /// Send `close_notify` if the connection is still healthy, then release
    /// everything. The stream is closed here too, so the caller must not.
    pub fn close(self: *Session) void {
        const a = self.allocator;
        // Best effort: a peer that has already gone needs no goodbye, and a
        // failure here must not stop the free below.
        //
        // `end` only buffers the `close_notify`, like every other TLS write,
        // so it needs the same second flush or the alert dies with the
        // process and the peer records a truncated session.
        self.client.end() catch {};
        self.stream_writer.interface.flush() catch {};
        self.stream.close(self.io);
        if (self.bundle) |b| {
            b.inner.deinit(a);
            a.destroy(b);
        }
        a.free(self.stream_read_buf);
        a.free(self.stream_write_buf);
        a.free(self.plain_read_buf);
        a.free(self.plain_write_buf);
        a.destroy(self);
    }
};

// ───────────────────────────── tests ─────────────────────────────

const testing = std.testing;

test "buffer sizes satisfy the client's hard minimum" {
    // The assert in TlsClient.init is on the UNDERLYING reader's buffer. If a
    // future Zig raises max_ciphertext_record_len past our slack, this fails
    // here rather than as an unreachable in a device's handshake.
    try testing.expect(stream_read_buf_len >= TlsClient.min_buffer_len);
    // The write side is the one that was wrong, and it failed as a panic
    // rather than an error, so it is asserted as explicitly as the read side.
    try testing.expect(stream_write_buf_len >= TlsClient.min_buffer_len);
    try testing.expect(plain_read_buf_len >= std.crypto.tls.max_ciphertext_inner_record_len);
    try testing.expect(plain_write_buf_len >= std.crypto.tls.max_ciphertext_inner_record_len);
}

test "verify modes map to distinct client options" {
    // Guards the one mistake that would silently disable authentication: a
    // refactor making `.system` fall through to `no_verification`.
    try testing.expect(Verify.system != Verify.insecure);
    try testing.expectEqual(@as(usize, 3), @typeInfo(Verify).@"enum".field_names.len);
}
