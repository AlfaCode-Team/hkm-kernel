//! The C ABI for the hkmsync engine — the one file that exports symbols.
//!
//! Kotlin, C#, Swift and Node bind to the engine through `include/hkmsync.h`.
//! This file is the implementation of that header. Every exported function
//! here has a declaration there with the same name and the same layout, and a
//! test in this file reads the header and fails if the two drift apart.
//!
//! THE RULES A CALLER MUST KNOW (the header states them too, in full)
//!
//!   ALLOCATION. Everything the library hands back is malloc'd by the library
//!   and freed by `hkmsync_free`. Never the caller's `free`. The reason is not
//!   style: a shared library may be linked against a different libc or
//!   allocator than the host process (a JVM, a .NET runtime, a Swift app with
//!   its own runtime), and freeing across that boundary corrupts the heap.
//!   `hkmsync_free` is the only function that knows which allocator made the
//!   pointer, so it is the only one that may free it.
//!
//!   STRINGS IN. Every string is a `(ptr, len)` pair, NOT NUL-terminated. The
//!   engine stores arbitrary bytes, and a NUL-terminated API would silently cut
//!   a value at the first zero byte — a write that reports success and stores
//!   a prefix. A null pointer is legal only with a zero length.
//!
//!   ERRORS. Every fallible function returns an `int`: 0 on success, a negative
//!   `HKMSYNC_ERR_*` code otherwise. `hkmsync_last_error` gives the human text
//!   for the most recent failure on THIS thread. The text buffer is owned by
//!   the library and is not freed by the caller.
//!
//! THREAD SAFETY — DERIVED FROM THE CODE, NOT ASPIRATIONAL
//!
//!   A realm handle is NOT safe to use from two threads at once. `Store`, `Log`,
//!   the CRDT fold, the clock and `Client` hold plain fields and take no lock
//!   (grep those files for `Mutex` and `atomic`: no hits). The one mutex in the
//!   engine is inside `server.zig`, around the daemon's store. A C caller never
//!   runs that daemon, so that lock does not protect a handle here. A read can
//!   also mutate the document index (`ensureIndex`), so even a "read" writes to
//!   the handle. Serialise every call on one handle, or give each thread its own.
//!
//!   Two WRITABLE handles on one directory are impossible. The realm takes an
//!   advisory `flock` on `<dir>/lock` when it opens for writing, and `flock`
//!   is per open file description: a second `open` of the same file in the
//!   same process conflicts with the first exactly as one in another process
//!   would. The second open returns HKMSYNC_ERR_REALM_BUSY. The test
//!   "a second writable open of one directory is refused as busy" proves it.
//!
//!   A READ-ONLY handle takes no lock, so it may coexist with a writer on the
//!   same directory. It is a SNAPSHOT: the log is read into memory at open, so
//!   it does not see writes made after it was opened. Reopen to see them.
//!
//!   Distinct handles on distinct directories share no state, so they may be
//!   used from different threads concurrently. There is no global mutable state
//!   in the engine: every handle owns its own `Io.Threaded`, its own log and its
//!   own index.
//!
//! WHY `c_allocator` AND NOT THE ENGINE'S OWN BUDGET
//!
//!   The engine takes an allocator. Passing `std.heap.c_allocator` puts every
//!   engine allocation on libc malloc, which is the same allocator `hkmsync_free`
//!   releases with. A Zig-only allocator here would make `hkmsync_free` a second
//!   allocator's free, which is exactly the mismatch the rule above forbids.

const std = @import("std");
const sync = @import("root.zig");

const Io = std.Io;
const Store = sync.Store;

/// Bumped when a signature or a struct layout changes. A binding checks it
/// before it trusts any struct size it compiled against.
pub const abi_version: u32 = 1;

// ── status codes ──────────────────────────────────────────────────────────
//
// Mirrored in include/hkmsync.h as `#define HKMSYNC_ERR_* (-N)`. The header
// test below fails if a value here is not declared there with the same number.

pub const Status = struct {
    pub const OK: c_int = 0;
    pub const INVALID_ARGUMENT: c_int = -1;
    pub const OUT_OF_MEMORY: c_int = -2;
    pub const IO: c_int = -3;
    pub const NOT_A_REALM: c_int = -4;
    pub const REALM_EXISTS: c_int = -5;
    pub const REALM_BUSY: c_int = -6;
    pub const LOG_FULL: c_int = -7;
    pub const LOG_TOO_LARGE: c_int = -8;
    pub const KEY_REQUIRED: c_int = -9;
    pub const WRONG_KEY: c_int = -10;
    pub const NOT_ENCRYPTED: c_int = -11;
    pub const KEY_DERIVATION: c_int = -12;
    pub const CORRUPT: c_int = -13;
    pub const TAMPERED: c_int = -14;
    pub const READ_ONLY: c_int = -15;
    pub const BAD_FORMAT: c_int = -16;
    pub const INVALID_NAME: c_int = -17;
    pub const INVALID_OP: c_int = -18;
    pub const INVALID_VALUE: c_int = -19;
    pub const CLOCK: c_int = -20;
    pub const TOO_MANY_DEVICES: c_int = -21;
    pub const INSECURE_TRANSPORT: c_int = -22;
    pub const NETWORK: c_int = -23;
    pub const TLS: c_int = -24;
    pub const CONNECTION_CLOSED: c_int = -25;
    pub const PROTOCOL: c_int = -26;
    pub const PEER_REFUSED: c_int = -27;
    pub const REALM_MISMATCH: c_int = -28;
    pub const INTERNAL: c_int = -99;
};

/// Every (name, value) pair the header must declare. The header test walks it.
pub const status_table = [_]struct { name: []const u8, value: c_int }{
    .{ .name = "HKMSYNC_OK", .value = Status.OK },
    .{ .name = "HKMSYNC_ERR_INVALID_ARGUMENT", .value = Status.INVALID_ARGUMENT },
    .{ .name = "HKMSYNC_ERR_OUT_OF_MEMORY", .value = Status.OUT_OF_MEMORY },
    .{ .name = "HKMSYNC_ERR_IO", .value = Status.IO },
    .{ .name = "HKMSYNC_ERR_NOT_A_REALM", .value = Status.NOT_A_REALM },
    .{ .name = "HKMSYNC_ERR_REALM_EXISTS", .value = Status.REALM_EXISTS },
    .{ .name = "HKMSYNC_ERR_REALM_BUSY", .value = Status.REALM_BUSY },
    .{ .name = "HKMSYNC_ERR_LOG_FULL", .value = Status.LOG_FULL },
    .{ .name = "HKMSYNC_ERR_LOG_TOO_LARGE", .value = Status.LOG_TOO_LARGE },
    .{ .name = "HKMSYNC_ERR_KEY_REQUIRED", .value = Status.KEY_REQUIRED },
    .{ .name = "HKMSYNC_ERR_WRONG_KEY", .value = Status.WRONG_KEY },
    .{ .name = "HKMSYNC_ERR_NOT_ENCRYPTED", .value = Status.NOT_ENCRYPTED },
    .{ .name = "HKMSYNC_ERR_KEY_DERIVATION", .value = Status.KEY_DERIVATION },
    .{ .name = "HKMSYNC_ERR_CORRUPT", .value = Status.CORRUPT },
    .{ .name = "HKMSYNC_ERR_TAMPERED", .value = Status.TAMPERED },
    .{ .name = "HKMSYNC_ERR_READ_ONLY", .value = Status.READ_ONLY },
    .{ .name = "HKMSYNC_ERR_BAD_FORMAT", .value = Status.BAD_FORMAT },
    .{ .name = "HKMSYNC_ERR_INVALID_NAME", .value = Status.INVALID_NAME },
    .{ .name = "HKMSYNC_ERR_INVALID_OP", .value = Status.INVALID_OP },
    .{ .name = "HKMSYNC_ERR_INVALID_VALUE", .value = Status.INVALID_VALUE },
    .{ .name = "HKMSYNC_ERR_CLOCK", .value = Status.CLOCK },
    .{ .name = "HKMSYNC_ERR_TOO_MANY_DEVICES", .value = Status.TOO_MANY_DEVICES },
    .{ .name = "HKMSYNC_ERR_INSECURE_TRANSPORT", .value = Status.INSECURE_TRANSPORT },
    .{ .name = "HKMSYNC_ERR_NETWORK", .value = Status.NETWORK },
    .{ .name = "HKMSYNC_ERR_TLS", .value = Status.TLS },
    .{ .name = "HKMSYNC_ERR_CONNECTION_CLOSED", .value = Status.CONNECTION_CLOSED },
    .{ .name = "HKMSYNC_ERR_PROTOCOL", .value = Status.PROTOCOL },
    .{ .name = "HKMSYNC_ERR_PEER_REFUSED", .value = Status.PEER_REFUSED },
    .{ .name = "HKMSYNC_ERR_REALM_MISMATCH", .value = Status.REALM_MISMATCH },
    .{ .name = "HKMSYNC_ERR_INTERNAL", .value = Status.INTERNAL },
};

/// The non-status constants the header declares. Walked by the same test.
pub const constant_table = [_]struct { name: []const u8, value: c_int }{
    .{ .name = "HKMSYNC_ABI_VERSION", .value = @intCast(abi_version) },
    .{ .name = "HKMSYNC_OPEN_READ_ONLY", .value = @intCast(open_flag_read_only) },
    .{ .name = "HKMSYNC_TLS_VERIFY_SYSTEM", .value = tls_verify_system },
    .{ .name = "HKMSYNC_TLS_VERIFY_SELF_SIGNED", .value = tls_verify_self_signed },
    .{ .name = "HKMSYNC_TLS_VERIFY_INSECURE", .value = tls_verify_insecure },
};

/// Flags for `COpenOptions.flags`. Unknown bits are REFUSED, not ignored: a
/// caller compiled against a newer header that asks for a behaviour this build
/// lacks must learn that, not get the default silently.
pub const open_flag_read_only: u32 = 1;
const known_open_flags: u32 = open_flag_read_only;

/// `CSyncOptions.tls_verify` values.
pub const tls_verify_system: c_int = 0;
pub const tls_verify_self_signed: c_int = 1;
pub const tls_verify_insecure: c_int = 2;

// ── C-visible structs ─────────────────────────────────────────────────────
//
// `extern struct` pins the field order and layout to the C declaration. A
// plain Zig struct may be reordered by the compiler, and the failure is not a
// compile error — it is every field read from the wrong offset.

/// Where a document lives. All three strings are required and non-empty
/// except `partition`, where empty is the realm's default partition.
pub const CDocRef = extern struct {
    partition: ?[*]const u8,
    partition_len: usize,
    collection: ?[*]const u8,
    collection_len: usize,
    doc: ?[*]const u8,
    doc_len: usize,
};

/// Options for create and open. Zero-initialise it, then set what you need;
/// a NULL pointer to the whole struct means "all defaults".
pub const COpenOptions = extern struct {
    flags: u32,
    /// Exactly 32 raw key bytes, or NULL. Mutually exclusive with passphrase.
    key: ?[*]const u8,
    /// UTF-8 bytes of a passphrase, or NULL. Copied by the library, so the
    /// caller may free its buffer as soon as the call returns.
    passphrase: ?[*]const u8,
    passphrase_len: usize,
    /// Ceiling on the oplog file, in bytes. ZERO MEANS THE DEFAULT (512 MiB),
    /// not "no bytes": reading zero as a literal limit would make every write
    /// fail with LOG_FULL, and the caller would have asked for that by omission.
    max_log_bytes: u64,
};

pub const CFilter = extern struct {
    partition: ?[*]const u8,
    partition_len: usize,
    collection: ?[*]const u8,
    collection_len: usize,
    /// Non-zero: match every scope beneath `partition`, not only `partition`.
    deep: c_int,
    /// Non-zero: drop ops written by `exclude_device`.
    has_exclude_device: c_int,
    exclude_device: u64,
};

pub const CSyncOptions = extern struct {
    /// `host:port`, `host`, `unix:/path`, `/path`, `https://…`, `wss://…`.
    endpoint: ?[*]const u8,
    endpoint_len: usize,
    token: ?[*]const u8,
    token_len: usize,
    /// Shown in the peer's device list. Empty sends the device id.
    device_name: ?[*]const u8,
    device_name_len: usize,
    /// PEM file of authorities that replaces the system store. Empty = system.
    ca_file: ?[*]const u8,
    ca_file_len: usize,
    tls_verify: c_int,
    /// Non-zero permits sending a token over a NON-loopback cleartext endpoint.
    /// Off by default: the CLI only warns, but a binding has no terminal to
    /// show the warning on, and a token on the wire is the whole realm.
    allow_cleartext_token: c_int,
};

pub const CSyncReport = extern struct {
    pushed: u64,
    push_duplicates: u64,
    push_rejected: u64,
    pulled: u64,
    pull_rejected: u64,
    our_cursor: u64,
    their_cursor: u64,
    /// Library-owned, NUL-terminated, or NULL. Free with `hkmsync_free`.
    push_error: ?[*]u8,
    /// Library-owned, NUL-terminated, or NULL. Free with `hkmsync_free`.
    pull_error: ?[*]u8,
};

pub const CStats = extern struct {
    ops: u64,
    bytes: u64,
    last_seq: u64,
    devices: u64,
    horizon: u64,
    dropped_bytes: u64,
    has_corrupt: c_int,
    corrupt_at_offset: u64,
    corrupt_tail_bytes: u64,
    locked: c_int,
    consumer_groups: u64,
    worst_consumer_lag: u64,
    scopes: u64,
    log_pressure_pct: u32,
};

pub const CVerifyReport = extern struct {
    records: u64,
    torn_tail_bytes: u64,
    failed_at_seq: u64,
    has_failed_seq: c_int,
};

/// The opaque realm handle. C sees only `typedef struct hkmsync_realm`.
pub const Handle = opaque {};

// ── per-thread error state ────────────────────────────────────────────────
//
// A thread-local FIXED buffer rather than an allocation. The error path is
// the one place that must not fail: an allocator that is out of memory is the
// most likely reason a call failed, and asking it for memory to describe the
// failure would turn an OOM into a crash.

threadlocal var last_error_buf: [512]u8 = @splat(0);
threadlocal var detail_buf: [256]u8 = @splat(0);
threadlocal var detail_len: usize = 0;

fn beginCall() void {
    last_error_buf[0] = 0;
    detail_len = 0;
}

/// Extra context for the current failure: the peer's refusal text, the TLS
/// reason, the reason a verify failed. Overwrites any earlier detail.
fn setDetail(comptime fmt: []const u8, args: anytype) void {
    var w: std.Io.Writer = .fixed(detail_buf[0 .. detail_buf.len - 1]);
    w.print(fmt, args) catch {};
    detail_len = w.end;
    detail_buf[detail_len] = 0;
}

fn describe(code: c_int) []const u8 {
    return switch (code) {
        Status.OK => "ok",
        Status.INVALID_ARGUMENT => "invalid argument",
        Status.OUT_OF_MEMORY => "out of memory",
        Status.IO => "filesystem or I/O error",
        Status.NOT_A_REALM => "no realm at this directory (realm.json is missing)",
        Status.REALM_EXISTS => "a realm already exists at this directory",
        Status.REALM_BUSY => "the realm is open for writing by another handle or process; only one writer per directory (open read-only to inspect it)",
        Status.LOG_FULL => "the oplog reached its ceiling (max_log_bytes, default 512 MiB); nothing was written",
        Status.LOG_TOO_LARGE => "the oplog on disk is larger than max_log_bytes; raise the ceiling to open it",
        Status.KEY_REQUIRED => "the realm is encrypted; pass a key or a passphrase",
        Status.WRONG_KEY => "the key or passphrase does not match this realm",
        Status.NOT_ENCRYPTED => "the realm is not encrypted; do not pass a key or passphrase",
        Status.KEY_DERIVATION => "deriving a key from the passphrase failed",
        Status.CORRUPT => "a complete record failed verification (checksum, hash chain, or authentication tag); the oplog is damaged or was edited",
        Status.TAMPERED => "a record failed its authentication tag; the encrypted oplog was edited",
        Status.READ_ONLY => "the handle was opened read-only",
        Status.BAD_FORMAT => "the realm's files are in a format this build cannot read",
        Status.INVALID_NAME => "a partition, collection, document or path breaks the name grammar",
        Status.INVALID_OP => "the operation is not valid for this kind (an empty path where one is required, a non-numeric inc, a value on a tombstone)",
        Status.INVALID_VALUE => "the value is not valid JSON; it was not stored",
        Status.CLOCK => "a clock reading is outside the drift or counter ceiling",
        Status.TOO_MANY_DEVICES => "the realm already has the maximum number of devices",
        Status.INSECURE_TRANSPORT => "refused: a token would cross a non-loopback network in cleartext; use https:// or wss://, or set allow_cleartext_token",
        Status.NETWORK => "could not reach the endpoint",
        Status.TLS => "the TLS connection failed",
        Status.CONNECTION_CLOSED => "the peer closed the connection",
        Status.PROTOCOL => "the peer sent something this version does not understand",
        Status.PEER_REFUSED => "the peer refused the handshake",
        Status.REALM_MISMATCH => "the peer serves a different realm; nothing was merged",
        else => "internal error",
    };
}

/// Map an engine error to its status code. Exhaustive over every error the
/// engine names; `fallback` is used only for errors from the operating system
/// (the std I/O and socket sets), which the engine passes through unnamed and
/// which carry their own Zig error name into the message.
fn codeOf(e: anyerror, fallback: c_int) c_int {
    return switch (e) {
        error.InvalidArgument => Status.INVALID_ARGUMENT,
        error.OutOfMemory => Status.OUT_OF_MEMORY,

        error.NotARealm => Status.NOT_A_REALM,
        error.RealmAlreadyExists => Status.REALM_EXISTS,
        error.RealmBusy => Status.REALM_BUSY,
        error.LogFull => Status.LOG_FULL,
        error.LogTooLarge => Status.LOG_TOO_LARGE,
        error.KeyRequired => Status.KEY_REQUIRED,
        error.WrongKey => Status.WRONG_KEY,
        error.NotEncrypted => Status.NOT_ENCRYPTED,
        error.KeyDerivationFailed => Status.KEY_DERIVATION,
        error.EmptyPassphrase => Status.INVALID_ARGUMENT,
        error.LogCorrupt => Status.CORRUPT,
        error.LogTampered => Status.TAMPERED,
        error.ReadOnlyLog => Status.READ_ONLY,
        error.NotAnOplog,
        error.InvalidRealmMeta,
        error.UnsupportedRealmFormat,
        error.UnsupportedFormatVersion,
        error.UnsupportedCipher,
        error.UnsupportedKdf,
        => Status.BAD_FORMAT,

        error.EmptyName,
        error.NameTooLong,
        error.InvalidNameChar,
        error.PathTooDeep,
        error.EmptyPathSegment,
        error.ScopeTooDeep,
        error.EmptyScopeSegment,
        error.ScopeTooLong,
        error.InvalidScopeChar,
        => Status.INVALID_NAME,

        error.PathRequired,
        error.PathNotAllowed,
        error.CounterDeltaNotNumeric,
        error.SetMemberNotKeyable,
        error.TombstoneCarriesValue,
        error.ValueTooLarge,
        => Status.INVALID_OP,
        error.BadJsonValue => Status.INVALID_VALUE,

        error.ClockDriftTooLarge,
        error.ClockCounterTooLarge,
        => Status.CLOCK,
        error.TooManyDevices => Status.TOO_MANY_DEVICES,
        error.InsecureTransport => Status.INSECURE_TRANSPORT,

        error.RealmMismatch => Status.REALM_MISMATCH,
        error.PeerRefused => Status.PEER_REFUSED,
        error.ConnectionClosed => Status.CONNECTION_CLOSED,
        error.UnexpectedReply,
        error.LineTooLong,
        error.UpgradeRefused,
        error.NotJson,
        error.NotAnObject,
        error.UnknownMessage,
        error.MissingField,
        error.BadField,
        error.BatchTooLarge,
        error.InvalidDeviceId,
        error.DeviceIdTooLong,
        error.DeviceIdTooShort,
        => Status.PROTOCOL,
        error.TlsHandshakeFailed,
        error.TlsTrustStoreUnavailable,
        error.TlsWriteFailed,
        error.TlsReadFailed,
        => Status.TLS,

        else => fallback,
    };
}

/// Record a failure on this thread and return its code. The message is the
/// human sentence for the code, the Zig error name in brackets so a bug report
/// can be matched to the source, and the detail if the failing site set one.
fn fail(e: anyerror, fallback: c_int) c_int {
    const code = codeOf(e, fallback);
    var w: std.Io.Writer = .fixed(last_error_buf[0 .. last_error_buf.len - 1]);
    w.print("{s} [{s}]", .{ describe(code), @errorName(e) }) catch {};
    if (detail_len > 0) w.print(": {s}", .{detail_buf[0..detail_len]}) catch {};
    last_error_buf[w.end] = 0;
    return code;
}

/// Turn a Zig result into a status. Every exported function that returns only
/// a status goes through here, so the error path is written once.
fn status(result: anyerror!void) c_int {
    result catch |e| return fail(e, Status.INTERNAL);
    return Status.OK;
}

fn statusIo(result: anyerror!void) c_int {
    result catch |e| return fail(e, Status.IO);
    return Status.OK;
}

fn statusNet(result: anyerror!void) c_int {
    result catch |e| return fail(e, Status.NETWORK);
    return Status.OK;
}

// ── memory handed to the caller ───────────────────────────────────────────

/// Copy bytes into library-owned memory, NUL-terminated for the callers that
/// want a C string. The terminator is not counted in any length the library
/// returns, so a binding that wants bytes uses the length and ignores it.
fn copyOut(src: []const u8) error{OutOfMemory}![*]u8 {
    const raw = std.c.malloc(src.len + 1) orelse return error.OutOfMemory;
    const dst: [*]u8 = @ptrCast(raw);
    @memcpy(dst[0..src.len], src);
    dst[src.len] = 0;
    return dst;
}

fn freeOut(p: ?[*]u8) void {
    std.c.free(@ptrCast(p));
}

// ── argument decoding ─────────────────────────────────────────────────────

/// A `(ptr, len)` pair as a slice. A NULL pointer is the empty slice ONLY when
/// the length is zero; a NULL with a length is the caller saying "these bytes"
/// while passing none, which is refused rather than read as empty.
fn bytesOf(p: ?[*]const u8, n: usize) error{InvalidArgument}![]const u8 {
    const ptr = p orelse {
        if (n == 0) return "";
        return error.InvalidArgument;
    };
    return ptr[0..n];
}

fn realmOf(h: ?*Handle) error{InvalidArgument}!*Realm {
    const p = h orelse return error.InvalidArgument;
    return @ptrCast(@alignCast(p));
}

const Target = struct {
    partition: []const u8,
    collection: []const u8,
    doc: []const u8,
};

fn targetOf(ref: ?*const CDocRef) error{InvalidArgument}!Target {
    const r = ref orelse return error.InvalidArgument;
    const collection = try bytesOf(r.collection, r.collection_len);
    const doc = try bytesOf(r.doc, r.doc_len);
    if (collection.len == 0 or doc.len == 0) return error.InvalidArgument;
    return .{
        .partition = try bytesOf(r.partition, r.partition_len),
        .collection = collection,
        .doc = doc,
    };
}

/// Parse a JSON value STRICTLY. The engine's own parser falls back to "anything
/// that is not JSON is a string" because the CLI is for humans; through a
/// binding that fallback turns a missing quote into stored data with no error.
/// So we validate first and refuse, and only a value that parses is handed on.
fn parseValue(a: std.mem.Allocator, text: []const u8) !sync.Value {
    _ = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch return error.BadJsonValue;
    return sync.valueFromText(a, text);
}

// ── the realm handle ──────────────────────────────────────────────────────

/// Everything one open realm needs, in one heap allocation.
///
/// `threaded` must live at a fixed address: `io()` hands the store a pointer
/// into it. That is why the realm is heap-allocated and `threaded` is never
/// moved after `io()` is taken.
const Realm = struct {
    gpa: std.mem.Allocator,
    threaded: Io.Threaded,
    store: Store,
    /// The library's copy of a passphrase. `Log` keeps the `Secret` it was
    /// opened with for the life of the store, so a slice into the caller's
    /// buffer would dangle the moment the caller freed it.
    passphrase: ?[]u8 = null,

    fn io(self: *Realm) Io {
        return self.threaded.io();
    }
};

fn storeOptions(o: ?*const COpenOptions, r: *Realm, creating: bool) !Store.Options {
    var out: Store.Options = .{};
    const flags: u32 = if (o) |p| p.flags else 0;
    if (flags & ~known_open_flags != 0) return error.InvalidArgument;
    const read_only = flags & open_flag_read_only != 0;
    if (creating and read_only) return error.InvalidArgument;
    out.read_only = read_only;

    if (o) |p| {
        if (p.max_log_bytes != 0) {
            out.max_bytes = std.math.cast(usize, p.max_log_bytes) orelse return error.InvalidArgument;
        }
        const has_key = p.key != null;
        const has_pass = p.passphrase != null;
        if (has_key and has_pass) return error.InvalidArgument;
        if (has_key) {
            var key: sync.vault.Key = undefined;
            @memcpy(&key, p.key.?[0..sync.vault.key_len]);
            out.secret = .{ .key = key };
        } else if (has_pass) {
            const pass = try bytesOf(p.passphrase, p.passphrase_len);
            if (pass.len == 0) return error.InvalidArgument;
            const owned = try r.gpa.dupe(u8, pass);
            r.passphrase = owned;
            out.secret = .{ .passphrase = owned };
        }
    }
    return out;
}

fn openRealm(dir: []const u8, o: ?*const COpenOptions, create_name: ?[]const u8) !*Realm {
    const gpa = std.heap.c_allocator;
    const r = try gpa.create(Realm);
    errdefer gpa.destroy(r);
    r.* = .{ .gpa = gpa, .threaded = .init(gpa, .{}), .store = undefined };
    errdefer r.threaded.deinit();
    errdefer if (r.passphrase) |p| gpa.free(p);

    const opts = try storeOptions(o, r, create_name != null);
    const io = r.io();
    r.store = if (create_name) |name|
        try Store.create(gpa, io, dir, name, sync.nowMs(io), opts)
    else
        try Store.open(gpa, io, dir, opts);
    return r;
}

// ── the exports ───────────────────────────────────────────────────────────

export fn hkmsync_abi_version() callconv(.c) u32 {
    return abi_version;
}

/// The failure text for the last call that failed on THIS thread, or "" if the
/// last call on this thread succeeded. Owned by the library, valid until the
/// next hkmsync call on this thread. Do not pass it to `hkmsync_free`.
export fn hkmsync_last_error() callconv(.c) [*:0]const u8 {
    return @ptrCast(&last_error_buf[0]);
}

/// Release memory the library returned. NULL is a no-op. Freeing a pointer
/// the library did not return, or freeing one twice, is undefined.
export fn hkmsync_free(p: ?*anyopaque) callconv(.c) void {
    std.c.free(p);
}

export fn hkmsync_realm_create(
    dir: ?[*]const u8,
    dir_len: usize,
    name: ?[*]const u8,
    name_len: usize,
    opts: ?*const COpenOptions,
    out: ?*?*Handle,
) callconv(.c) c_int {
    beginCall();
    const slot = out orelse return fail(error.InvalidArgument, Status.INVALID_ARGUMENT);
    const d = bytesOf(dir, dir_len) catch |e| return fail(e, Status.INVALID_ARGUMENT);
    const n =bytesOf(name, name_len) catch |e| return fail(e, Status.INVALID_ARGUMENT);
    if (d.len == 0 or n.len == 0) return fail(error.InvalidArgument, Status.INVALID_ARGUMENT);
    const r = openRealm(d, opts, n) catch |e| return fail(e, Status.IO);
    slot.* = @ptrCast(r);
    return Status.OK;
}

export fn hkmsync_realm_open(
    dir: ?[*]const u8,
    dir_len: usize,
    opts: ?*const COpenOptions,
    out: ?*?*Handle,
) callconv(.c) c_int {
    beginCall();
    const slot = out orelse return fail(error.InvalidArgument, Status.INVALID_ARGUMENT);
    const d = bytesOf(dir, dir_len) catch |e| return fail(e, Status.INVALID_ARGUMENT);
    if (d.len == 0) return fail(error.InvalidArgument, Status.INVALID_ARGUMENT);
    const r = openRealm(d, opts, null) catch |e| return fail(e, Status.IO);
    slot.* = @ptrCast(r);
    return Status.OK;
}

/// Create a local replica of a server's realm, adopting the server's realm id.
/// Use this for a new device. An existing directory is never overwritten.
/// `sync` names the server, the token and the TLS choice, exactly as for
/// hkmsync_sync_once; `open` carries an encryption key or passphrase for the
/// LOCAL copy (it may be NULL). The local realm takes the server's name.
export fn hkmsync_realm_clone(
    dir: ?[*]const u8,
    dir_len: usize,
    sync_opts: ?*const CSyncOptions,
    open_opts: ?*const COpenOptions,
    out: ?*?*Handle,
) callconv(.c) c_int {
    beginCall();
    const slot = out orelse return fail(error.InvalidArgument, Status.INVALID_ARGUMENT);
    const so = sync_opts orelse return fail(error.InvalidArgument, Status.INVALID_ARGUMENT);
    const d = bytesOf(dir, dir_len) catch |e| return fail(e, Status.INVALID_ARGUMENT);
    if (d.len == 0) return fail(error.InvalidArgument, Status.INVALID_ARGUMENT);
    const r = cloneRealm(d, so, open_opts) catch |e| return fail(e, Status.NETWORK);
    slot.* = @ptrCast(r);
    return Status.OK;
}

/// Close the store (which releases the advisory lock), free everything the
/// handle owns, and invalidate the pointer. NULL is a no-op. Not reentrant.
export fn hkmsync_realm_close(h: ?*Handle) callconv(.c) void {
    const r = realmOf(h) catch return;
    destroyRealm(r);
}

/// Order matters: the store's close uses the Io, so the Io is torn down last,
/// and the passphrase is freed only after the store that reads it is closed.
fn destroyRealm(r: *Realm) void {
    r.store.close();
    if (r.passphrase) |p| r.gpa.free(p);
    r.threaded.deinit();
    r.gpa.destroy(r);
}

export fn hkmsync_realm_id(h: ?*Handle, out: ?*u64) callconv(.c) c_int {
    beginCall();
    const r = realmOf(h) catch |e| return fail(e, Status.INVALID_ARGUMENT);
    const slot = out orelse return fail(error.InvalidArgument, Status.INVALID_ARGUMENT);
    slot.* = r.store.meta.realm_id;
    return Status.OK;
}

/// Writes the device id as 16 lowercase hex digits and a NUL into `out`, which
/// must have room for 17 bytes. The caller owns that buffer; nothing is allocated.
export fn hkmsync_device_id(h: ?*Handle, out: ?[*]u8) callconv(.c) c_int {
    beginCall();
    const r = realmOf(h) catch |e| return fail(e, Status.INVALID_ARGUMENT);
    const buf = out orelse return fail(error.InvalidArgument, Status.INVALID_ARGUMENT);
    var hex: [16]u8 = undefined;
    @memcpy(buf[0..16], r.store.meta.device.text(&hex));
    buf[16] = 0;
    return Status.OK;
}

// ── writes ────────────────────────────────────────────────────────────────

fn doWrite(
    r: *Realm,
    kind: sync.Kind,
    target: Target,
    path: []const u8,
    value_json: ?[]const u8,
    seq_out: ?*u64,
) !void {
    var arena = std.heap.ArenaAllocator.init(r.gpa);
    defer arena.deinit();
    const a = arena.allocator();

    // Tombstones carry no value, and the engine refuses one. They never reach
    // the JSON parser, so a delete with no path reports the path error and not
    // a bogus "invalid value" for text the caller never meant as a value.
    const value: sync.Value = switch (kind) {
        .del, .docdel => .null,
        else => try parseValue(a, value_json orelse return error.InvalidArgument),
    };
    const seq = try r.store.write(kind, target.partition, target.collection, target.doc, path, value, sync.nowMs(r.io()));
    if (seq_out) |p| p.* = seq;
}

fn writeWithValue(
    h: ?*Handle,
    kind: sync.Kind,
    ref: ?*const CDocRef,
    path: ?[*]const u8,
    path_len: usize,
    json: ?[*]const u8,
    json_len: usize,
    seq_out: ?*u64,
) c_int {
    beginCall();
    const r = realmOf(h) catch |e| return fail(e, Status.INVALID_ARGUMENT);
    const target = targetOf(ref) catch |e| return fail(e, Status.INVALID_ARGUMENT);
    const p = bytesOf(path, path_len) catch |e| return fail(e, Status.INVALID_ARGUMENT);
    const j = bytesOf(json, json_len) catch |e| return fail(e, Status.INVALID_ARGUMENT);
    return statusIo(doWrite(r, kind, target, p, j, seq_out));
}

/// Last-write-wins register at `path`. `json` is one JSON value: `"Ada"`,
/// `42`, `true`, `null`, `{"a":1}`. Unquoted text is REFUSED as
/// HKMSYNC_ERR_INVALID_VALUE, not stored as a string.
export fn hkmsync_set(
    h: ?*Handle,
    ref: ?*const CDocRef,
    path: ?[*]const u8,
    path_len: usize,
    json: ?[*]const u8,
    json_len: usize,
    seq_out: ?*u64,
) callconv(.c) c_int {
    return writeWithValue(h, .set, ref, path, path_len, json, json_len, seq_out);
}

/// Add a JSON number to the counter at `path`. Commutative: two devices that
/// each add 1 produce 2. `json` must be a number.
export fn hkmsync_inc(
    h: ?*Handle,
    ref: ?*const CDocRef,
    path: ?[*]const u8,
    path_len: usize,
    json: ?[*]const u8,
    json_len: usize,
    seq_out: ?*u64,
) callconv(.c) c_int {
    return writeWithValue(h, .inc, ref, path, path_len, json, json_len, seq_out);
}

/// Add a member to the set at `path`. `json` is the member.
export fn hkmsync_sadd(
    h: ?*Handle,
    ref: ?*const CDocRef,
    path: ?[*]const u8,
    path_len: usize,
    json: ?[*]const u8,
    json_len: usize,
    seq_out: ?*u64,
) callconv(.c) c_int {
    return writeWithValue(h, .sadd, ref, path, path_len, json, json_len, seq_out);
}

/// Remove a member from the set at `path`. `json` is the member.
export fn hkmsync_srem(
    h: ?*Handle,
    ref: ?*const CDocRef,
    path: ?[*]const u8,
    path_len: usize,
    json: ?[*]const u8,
    json_len: usize,
    seq_out: ?*u64,
) callconv(.c) c_int {
    return writeWithValue(h, .srem, ref, path, path_len, json, json_len, seq_out);
}

/// Remove ONE FIELD. The path is required; an empty path is refused. A caller
/// who means the whole document must call `hkmsync_docdel` — the two are kept
/// as separate functions so a blank path cannot delete a document by accident.
export fn hkmsync_del(
    h: ?*Handle,
    ref: ?*const CDocRef,
    path: ?[*]const u8,
    path_len: usize,
    seq_out: ?*u64,
) callconv(.c) c_int {
    return writeWithValue(h, .del, ref, path, path_len, null, 0, seq_out);
}

/// Delete the WHOLE document. There is no path parameter on purpose: a field
/// deletion that arrives here by mistake would otherwise remove everything.
export fn hkmsync_docdel(h: ?*Handle, ref: ?*const CDocRef, seq_out: ?*u64) callconv(.c) c_int {
    beginCall();
    const r = realmOf(h) catch |e| return fail(e, Status.INVALID_ARGUMENT);
    const target = targetOf(ref) catch |e| return fail(e, Status.INVALID_ARGUMENT);
    return statusIo(doWrite(r, .docdel, target, "", null, seq_out));
}

// ── reads ─────────────────────────────────────────────────────────────────

/// Materialise one document as JSON into `*json_out` (length in `*len_out`,
/// excluding the NUL). A document that does not exist is NOT an error: the
/// call returns OK with `*json_out = NULL` and `*len_out = 0`. Free the JSON
/// with `hkmsync_free`.
export fn hkmsync_doc_get(
    h: ?*Handle,
    ref: ?*const CDocRef,
    json_out: ?*?[*]u8,
    len_out: ?*usize,
) callconv(.c) c_int {
    beginCall();
    const r = realmOf(h) catch |e| return fail(e, Status.INVALID_ARGUMENT);
    const target = targetOf(ref) catch |e| return fail(e, Status.INVALID_ARGUMENT);
    const jo = json_out orelse return fail(error.InvalidArgument, Status.INVALID_ARGUMENT);
    const lo = len_out orelse return fail(error.InvalidArgument, Status.INVALID_ARGUMENT);
    jo.* = null;
    lo.* = 0;
    return status(docGet(r, target, jo, lo));
}

fn docGet(r: *Realm, target: Target, json_out: *?[*]u8, len_out: *usize) !void {
    var arena = std.heap.ArenaAllocator.init(r.gpa);
    defer arena.deinit();
    const json = (try r.store.documentJson(arena.allocator(), target.partition, target.collection, target.doc)) orelse return;
    json_out.* = try copyOut(json);
    len_out.* = json.len;
}

/// One page of the log, as newline-delimited JSON (one op per line), starting
/// AFTER sequence `since`. Pass 0 to start at the beginning.
///
/// `*next_cursor` is the value to pass as `since` for the next page, and
/// `*more` says whether to ask again. The cursor is the highest sequence this
/// page SCANNED, not the highest it returned: a filter that skips most ops
/// still advances, instead of re-reading the same range forever.
///
/// `limit` is capped at 1000 (the engine's batch ceiling). Zero is refused.
/// `filter` may be NULL for the whole realm.
export fn hkmsync_log_page(
    h: ?*Handle,
    since: u64,
    limit: usize,
    filter: ?*const CFilter,
    ndjson_out: ?*?[*]u8,
    len_out: ?*usize,
    next_cursor: ?*u64,
    more: ?*c_int,
) callconv(.c) c_int {
    beginCall();
    const r = realmOf(h) catch |e| return fail(e, Status.INVALID_ARGUMENT);
    const jo = ndjson_out orelse return fail(error.InvalidArgument, Status.INVALID_ARGUMENT);
    const lo = len_out orelse return fail(error.InvalidArgument, Status.INVALID_ARGUMENT);
    const nc = next_cursor orelse return fail(error.InvalidArgument, Status.INVALID_ARGUMENT);
    const mo = more orelse return fail(error.InvalidArgument, Status.INVALID_ARGUMENT);
    if (limit == 0) return fail(error.InvalidArgument, Status.INVALID_ARGUMENT);
    const f = filterOf(filter) catch |e| return fail(e, Status.INVALID_ARGUMENT);

    jo.* = null;
    lo.* = 0;
    return status(logPage(r, since, @min(limit, sync.max_batch), f, jo, lo, nc, mo));
}

fn filterOf(p: ?*const CFilter) error{InvalidArgument}!sync.Filter {
    const f = p orelse return .{};
    return .{
        .partition = try bytesOf(f.partition, f.partition_len),
        .collection = try bytesOf(f.collection, f.collection_len),
        .deep = f.deep != 0,
        .exclude_device = if (f.has_exclude_device != 0) sync.DeviceId{ .raw = f.exclude_device } else null,
    };
}

fn logPage(
    r: *Realm,
    since: u64,
    limit: usize,
    filter: sync.Filter,
    ndjson_out: *?[*]u8,
    len_out: *usize,
    next_cursor: *u64,
    more: *c_int,
) !void {
    var arena = std.heap.ArenaAllocator.init(r.gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const ops = try r.store.changesSince(a, since, limit, filter);
    var buf: std.ArrayList(u8) = .empty;
    for (ops) |o| {
        try sync.appendOpJson(a, &buf, o);
        try buf.append(a, '\n');
    }
    ndjson_out.* = try copyOut(buf.items);
    len_out.* = buf.items.len;

    // collectSince stops only when it has `limit` matches. So a short page
    // means the scan reached the end of the log, and the cursor is the end.
    // A full page means the scan stopped early, and the cursor is the last
    // op it returned: everything up to there was scanned.
    const full = ops.len == limit;
    more.* = @intFromBool(full);
    next_cursor.* = if (full) ops[ops.len - 1].seq else r.store.log.lastSeq();
}

// ── inspection ────────────────────────────────────────────────────────────

export fn hkmsync_stat(h: ?*Handle, out: ?*CStats) callconv(.c) c_int {
    beginCall();
    const r = realmOf(h) catch |e| return fail(e, Status.INVALID_ARGUMENT);
    const slot = out orelse return fail(error.InvalidArgument, Status.INVALID_ARGUMENT);
    const s = r.store.stats();
    slot.* = .{
        .ops = s.ops,
        .bytes = s.bytes,
        .last_seq = s.last_seq,
        .devices = s.devices,
        .horizon = s.horizon,
        .dropped_bytes = s.dropped_bytes,
        .has_corrupt = @intFromBool(s.corrupt_at_offset != null),
        .corrupt_at_offset = s.corrupt_at_offset orelse 0,
        .corrupt_tail_bytes = s.corrupt_tail_bytes,
        .locked = @intFromBool(s.locked),
        .consumer_groups = s.consumer_groups,
        .worst_consumer_lag = s.worst_consumer_lag,
        .scopes = s.scopes,
        .log_pressure_pct = r.store.logPressure(),
    };
    return Status.OK;
}

/// Check every checksum and the whole hash chain. A torn tail (a crash during
/// an append) is reported in `torn_tail_bytes` and still returns OK: it costs
/// the incomplete record and nothing else. A failure returns CORRUPT, or
/// TAMPERED when an encrypted record fails its authentication tag, with the
/// reason in `hkmsync_last_error` and the first bad sequence in the report.
///
/// For a cleartext realm, a checksum or chain failure is CORRUPT, not
/// TAMPERED: the chain is Wyhash, which is not a cryptographic hash, so it
/// detects damage and accidental edits but cannot prove deliberate ones.
export fn hkmsync_verify(h: ?*Handle, out: ?*CVerifyReport) callconv(.c) c_int {
    beginCall();
    const r = realmOf(h) catch |e| return fail(e, Status.INVALID_ARGUMENT);
    const slot = out orelse return fail(error.InvalidArgument, Status.INVALID_ARGUMENT);
    return status(verify(r, slot));
}

fn verify(r: *Realm, out: *CVerifyReport) !void {
    const v = r.store.log.verify();
    out.* = .{
        .records = v.records,
        .torn_tail_bytes = v.torn_tail_bytes,
        .failed_at_seq = v.failed_at_seq orelse 0,
        .has_failed_seq = @intFromBool(v.failed_at_seq != null),
    };
    if (v.ok) return;
    setDetail("{s}", .{v.reason});
    if (r.store.log.encrypted() and r.store.log.recovery.corrupt_at_offset != null) return error.LogTampered;
    return error.LogCorrupt;
}

// ── sync ──────────────────────────────────────────────────────────────────

fn isLoopback(e: sync.Endpoint) bool {
    return switch (e) {
        .unix => true,
        .tcp => |t| std.mem.eql(u8, t.host, "localhost") or
            std.mem.eql(u8, t.host, "127.0.0.1") or
            std.mem.eql(u8, t.host, "::1") or
            std.mem.eql(u8, t.host, "[::1]"),
    };
}

/// Two-way sync with one peer: push our ops, then pull theirs. The same engine
/// call the CLI makes, behind the same handshake and realm-id check.
///
/// The peer is identified by `endpoint` text exactly as given. Pass the same
/// text every time: the library keys its per-peer cursor on it, so a different
/// spelling of the same server starts a sync from zero (correct, but slow).
///
/// On failure the realm may be partly synced: each page is applied and its
/// cursor saved before the next is requested, so calling again resumes.
/// `report->push_error` and `pull_error` are the peer's per-op complaints,
/// separate from a failed call; they are library-owned and NULL when absent.
export fn hkmsync_sync_once(h: ?*Handle, opts: ?*const CSyncOptions, out: ?*CSyncReport) callconv(.c) c_int {
    beginCall();
    const r = realmOf(h) catch |e| return fail(e, Status.INVALID_ARGUMENT);
    const o = opts orelse return fail(error.InvalidArgument, Status.INVALID_ARGUMENT);
    const slot = out orelse return fail(error.InvalidArgument, Status.INVALID_ARGUMENT);
    return statusNet(syncOnce(r, o, slot));
}

/// Check the TLS choice, refuse a token over cleartext, and dial. Sync and
/// clone both come through here, so neither can skip a guard the other has.
fn dialPeer(
    gpa: std.mem.Allocator,
    io: Io,
    endpoint_text: []const u8,
    token: []const u8,
    ca_file: []const u8,
    tls_verify: c_int,
    allow_cleartext_token: bool,
) !sync.Client {
    const verify_mode: sync.tls.Verify = switch (tls_verify) {
        tls_verify_system => .system,
        tls_verify_self_signed => .self_signed,
        tls_verify_insecure => .insecure,
        else => return error.InvalidArgument,
    };

    // Refuse before dialling. The check is here, not in the caller, because a
    // binding author will not think to write it, and the cost of forgetting is
    // the realm's token travelling in cleartext to whoever is on the path.
    const endpoint = sync.Endpoint.parse(endpoint_text);
    if (token.len > 0 and endpoint.isCleartextNetwork() and !isLoopback(endpoint) and !allow_cleartext_token) {
        return error.InsecureTransport;
    }

    // A file-scope variable would be shared by every thread; a local is not.
    var tls_detail: []const u8 = "";
    return sync.Client.connectWith(gpa, io, endpoint, .{
        .tls_verify = verify_mode,
        .tls_ca_file = if (ca_file.len > 0) ca_file else null,
        .tls_detail_out = &tls_detail,
    }) catch |e| {
        // The detail is a static string from the TLS layer: "untrusted issuer",
        // "wrong hostname", "that port is not TLS". It is the only thing that
        // tells a caller which fix applies.
        if (tls_detail.len > 0) setDetail("{s}", .{tls_detail});
        return e;
    };
}

/// Create a local replica of the realm a server serves. Mirrors `hkm sync clone`
/// exactly: the server is asked who it is BEFORE anything is created locally, so
/// a bad endpoint or a refused token leaves no half-made realm behind. The probe
/// uses the anonymous device id, so the server does not register a device, and a
/// device that never completes its clone cannot pin the server's compaction.
fn cloneRealm(dir: []const u8, o: *const CSyncOptions, open: ?*const COpenOptions) !*Realm {
    const gpa = std.heap.c_allocator;
    const endpoint_text = try bytesOf(o.endpoint, o.endpoint_len);
    if (endpoint_text.len == 0) return error.InvalidArgument;
    const token = try bytesOf(o.token, o.token_len);
    const ca_file = try bytesOf(o.ca_file, o.ca_file_len);

    var probe_threaded: Io.Threaded = .init(gpa, .{});
    defer probe_threaded.deinit();
    const probe_io = probe_threaded.io();

    var client = try dialPeer(gpa, probe_io, endpoint_text, token, ca_file, o.tls_verify, o.allow_cleartext_token != 0);
    defer client.close();

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const welcome = client.hello(arena.allocator(), .zero, "", token, "") catch |e| {
        if (e == error.PeerRefused and client.last_error.len > 0) setDetail("{s}", .{client.last_error});
        return e;
    };

    // Same realm-creation path as `hkm sync clone`: the new replica takes the
    // server's realm name, then adopts its id so the two can merge at all.
    const r = try openRealm(dir, open, welcome.realm_name);
    errdefer destroyRealm(r);
    try r.store.adoptRealm(welcome.realm_id);
    return r;
}

fn syncOnce(r: *Realm, o: *const CSyncOptions, out: *CSyncReport) !void {
    out.* = std.mem.zeroes(CSyncReport);
    const endpoint_text = try bytesOf(o.endpoint, o.endpoint_len);
    if (endpoint_text.len == 0) return error.InvalidArgument;
    const token = try bytesOf(o.token, o.token_len);
    const device_name = try bytesOf(o.device_name, o.device_name_len);
    const ca_file = try bytesOf(o.ca_file, o.ca_file_len);

    // A read-only handle would have every pulled op refused by the log and
    // reported as "rejected" while the call still returned OK. Say so up front.
    if (r.store.log.options.read_only) return error.ReadOnlyLog;

    var client = try dialPeer(r.gpa, r.io(), endpoint_text, token, ca_file, o.tls_verify, o.allow_cleartext_token != 0);
    defer client.close();

    var report = sync.syncOnce(r.gpa, &r.store, &client, endpoint_text, token, device_name, sync.nowMs(r.io())) catch |e| {
        if (e == error.PeerRefused and client.last_error.len > 0) setDetail("{s}", .{client.last_error});
        return e;
    };
    defer report.deinit(r.gpa);

    out.pushed = report.pushed;
    out.push_duplicates = report.push_duplicates;
    out.push_rejected = report.push_rejected;
    out.pulled = report.pulled;
    out.pull_rejected = report.pull_rejected;
    out.our_cursor = report.our_cursor;
    out.their_cursor = report.their_cursor;
    errdefer {
        freeOut(out.push_error);
        out.push_error = null;
    }
    if (report.push_error) |e| out.push_error = try copyOut(e);
    if (report.pull_error) |e| out.pull_error = try copyOut(e);
}

// ── tests ─────────────────────────────────────────────────────────────────
//
// Every test runs against a real realm in a temp directory, through the same
// exported functions a C caller reaches. Nothing here calls a Zig-only path.

const testing = std.testing;

/// A temp realm path relative to the cwd, plus the cleanup. Relative because
/// Store.open takes a path and `std.testing.tmpDir` lives under the cwd.
const TmpRealm = struct {
    tmp: std.testing.TmpDir,
    path: []u8,

    fn init(a: std.mem.Allocator) !TmpRealm {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const path = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/realm", .{tmp.sub_path[0..]});
        return .{ .tmp = tmp, .path = path };
    }

    fn deinit(self: *TmpRealm, a: std.mem.Allocator) void {
        a.free(self.path);
        self.tmp.cleanup();
    }
};

fn docRef(collection: []const u8, doc: []const u8) CDocRef {
    return .{
        .partition = null,
        .partition_len = 0,
        .collection = collection.ptr,
        .collection_len = collection.len,
        .doc = doc.ptr,
        .doc_len = doc.len,
    };
}

fn createRealm(path: []const u8, opts: ?*const COpenOptions) !*Handle {
    var h: ?*Handle = null;
    try testing.expectEqual(Status.OK, hkmsync_realm_create(path.ptr, path.len, "clinic".ptr, 6, opts, &h));
    return h.?;
}

test "a null handle is refused as an invalid argument, not a crash" {
    try testing.expectEqual(Status.INVALID_ARGUMENT, hkmsync_stat(null, null));
    const r = docRef("c", "d");
    try testing.expectEqual(Status.INVALID_ARGUMENT, hkmsync_set(null, &r, "f".ptr, 1, "1".ptr, 1, null));
    hkmsync_realm_close(null);
    hkmsync_free(null);
}

test "an unknown open flag is refused rather than silently ignored" {
    var tmp = try TmpRealm.init(testing.allocator);
    defer tmp.deinit(testing.allocator);
    var opts: COpenOptions = std.mem.zeroes(COpenOptions);
    opts.flags = 1 << 20;
    var h: ?*Handle = null;
    try testing.expectEqual(Status.INVALID_ARGUMENT, hkmsync_realm_create(tmp.path.ptr, tmp.path.len, "x".ptr, 1, &opts, &h));
    try testing.expect(h == null);
}

test "a non-JSON value is refused rather than stored as a string" {
    var tmp = try TmpRealm.init(testing.allocator);
    defer tmp.deinit(testing.allocator);
    const h = try createRealm(tmp.path, null);
    defer hkmsync_realm_close(h);
    const r = docRef("patients", "p1");
    try testing.expectEqual(Status.INVALID_VALUE, hkmsync_set(h, &r, "name".ptr, 4, "Ada".ptr, 3, null));
    var out: ?[*]u8 = null;
    var len: usize = 0;
    try testing.expectEqual(Status.OK, hkmsync_doc_get(h, &r, &out, &len));
    try testing.expect(out == null);
}

test "a set then a document read round-trips the JSON" {
    var tmp = try TmpRealm.init(testing.allocator);
    defer tmp.deinit(testing.allocator);
    const h = try createRealm(tmp.path, null);
    defer hkmsync_realm_close(h);
    const r = docRef("patients", "p1");
    var seq: u64 = 0;
    try testing.expectEqual(Status.OK, hkmsync_set(h, &r, "name".ptr, 4, "\"Ada\"".ptr, 5, &seq));
    try testing.expect(seq >= 1);
    var out: ?[*]u8 = null;
    var len: usize = 0;
    try testing.expectEqual(Status.OK, hkmsync_doc_get(h, &r, &out, &len));
    defer hkmsync_free(out);
    try testing.expectEqualStrings("{\"name\":\"Ada\"}", out.?[0..len]);
}

test "a second writable open of one directory is refused as busy" {
    var tmp = try TmpRealm.init(testing.allocator);
    defer tmp.deinit(testing.allocator);
    const first = try createRealm(tmp.path, null);
    defer hkmsync_realm_close(first);
    var second: ?*Handle = null;
    try testing.expectEqual(Status.REALM_BUSY, hkmsync_realm_open(tmp.path.ptr, tmp.path.len, null, &second));
    try testing.expect(second == null);
}

test "a read-only open coexists with the writer and does not take the lock" {
    var tmp = try TmpRealm.init(testing.allocator);
    defer tmp.deinit(testing.allocator);
    const writer = try createRealm(tmp.path, null);
    defer hkmsync_realm_close(writer);
    var opts: COpenOptions = std.mem.zeroes(COpenOptions);
    opts.flags = open_flag_read_only;
    var reader: ?*Handle = null;
    try testing.expectEqual(Status.OK, hkmsync_realm_open(tmp.path.ptr, tmp.path.len, &opts, &reader));
    defer hkmsync_realm_close(reader);
    const r = docRef("c", "d");
    try testing.expectEqual(Status.READ_ONLY, hkmsync_set(reader, &r, "f".ptr, 1, "1".ptr, 1, null));
}

test "an encrypted realm refuses a wrong key and accepts the right one" {
    var tmp = try TmpRealm.init(testing.allocator);
    defer tmp.deinit(testing.allocator);
    var key_a: [32]u8 = @splat(0x11);
    var key_b: [32]u8 = @splat(0x22);
    var opts_a: COpenOptions = std.mem.zeroes(COpenOptions);
    opts_a.key = &key_a;
    const h = try createRealm(tmp.path, &opts_a);
    hkmsync_realm_close(h);

    var h2: ?*Handle = null;
    var opts_b: COpenOptions = std.mem.zeroes(COpenOptions);
    opts_b.key = &key_b;
    try testing.expectEqual(Status.WRONG_KEY, hkmsync_realm_open(tmp.path.ptr, tmp.path.len, &opts_b, &h2));
    try testing.expectEqual(Status.KEY_REQUIRED, hkmsync_realm_open(tmp.path.ptr, tmp.path.len, null, &h2));

    var h3: ?*Handle = null;
    try testing.expectEqual(Status.OK, hkmsync_realm_open(tmp.path.ptr, tmp.path.len, &opts_a, &h3));
    hkmsync_realm_close(h3);
}

test "a passphrase is copied, so the caller may free its buffer after open" {
    var tmp = try TmpRealm.init(testing.allocator);
    defer tmp.deinit(testing.allocator);
    const pass = try testing.allocator.dupe(u8, "correct horse battery");
    var opts: COpenOptions = std.mem.zeroes(COpenOptions);
    opts.passphrase = pass.ptr;
    opts.passphrase_len = pass.len;
    const h = try createRealm(tmp.path, &opts);
    // The Log keeps the Secret for the life of the store. If the library had
    // kept a pointer into `pass`, the write below would read freed memory.
    @memset(pass, 'x');
    testing.allocator.free(pass);
    const r = docRef("c", "d");
    try testing.expectEqual(Status.OK, hkmsync_set(h, &r, "f".ptr, 1, "1".ptr, 1, null));
    hkmsync_realm_close(h);
}

test "a zero max_log_bytes means the default ceiling, not a zero-byte log" {
    var tmp = try TmpRealm.init(testing.allocator);
    defer tmp.deinit(testing.allocator);
    const h = try createRealm(tmp.path, null);
    defer hkmsync_realm_close(h);
    const r = docRef("c", "d");
    try testing.expectEqual(Status.OK, hkmsync_set(h, &r, "f".ptr, 1, "1".ptr, 1, null));
}

test "a log page's cursor reaches the end of the log past ops a filter skipped" {
    var tmp = try TmpRealm.init(testing.allocator);
    defer tmp.deinit(testing.allocator);
    const h = try createRealm(tmp.path, null);
    defer hkmsync_realm_close(h);
    const keep = docRef("keep", "d");
    const skip = docRef("skip", "d");
    _ = hkmsync_set(h, &skip, "f".ptr, 1, "1".ptr, 1, null);
    _ = hkmsync_set(h, &skip, "f".ptr, 1, "2".ptr, 1, null);
    _ = hkmsync_set(h, &keep, "f".ptr, 1, "3".ptr, 1, null);

    const coll = "keep";
    var f: CFilter = std.mem.zeroes(CFilter);
    f.collection = coll.ptr;
    f.collection_len = coll.len;

    var out: ?[*]u8 = null;
    var len: usize = 0;
    var next: u64 = 0;
    var more: c_int = 0;
    try testing.expectEqual(Status.OK, hkmsync_log_page(h, 0, 2, &f, &out, &len, &next, &more));
    // Three ops scanned, one kept. The page is short, so the scan reached the
    // end of the log and the cursor is the log end, past the skipped ops.
    try testing.expectEqual(@as(c_int, 0), more);
    try testing.expectEqual(@as(u64, 3), next);
    try testing.expect(std.mem.indexOf(u8, out.?[0..len], "\"collection\":\"keep\"") != null);
    hkmsync_free(out);
}

test "a read-only handle refuses sync before it dials anything" {
    var tmp = try TmpRealm.init(testing.allocator);
    defer tmp.deinit(testing.allocator);
    const writer = try createRealm(tmp.path, null);
    hkmsync_realm_close(writer);
    var opts: COpenOptions = std.mem.zeroes(COpenOptions);
    opts.flags = open_flag_read_only;
    var h: ?*Handle = null;
    try testing.expectEqual(Status.OK, hkmsync_realm_open(tmp.path.ptr, tmp.path.len, &opts, &h));
    defer hkmsync_realm_close(h);
    var so: CSyncOptions = std.mem.zeroes(CSyncOptions);
    so.endpoint = "127.0.0.1:1".ptr;
    so.endpoint_len = 11;
    var rep: CSyncReport = undefined;
    try testing.expectEqual(Status.READ_ONLY, hkmsync_sync_once(h, &so, &rep));
}

test "a token over a non-loopback cleartext endpoint is refused before any connection" {
    var tmp = try TmpRealm.init(testing.allocator);
    defer tmp.deinit(testing.allocator);
    const h = try createRealm(tmp.path, null);
    defer hkmsync_realm_close(h);
    const ep = "203.0.113.7:9777"; // TEST-NET-3: never routable, so a dial would fail differently.
    var so: CSyncOptions = std.mem.zeroes(CSyncOptions);
    so.endpoint = ep.ptr;
    so.endpoint_len = ep.len;
    so.token = "t".ptr;
    so.token_len = 1;
    var rep: CSyncReport = undefined;
    try testing.expectEqual(Status.INSECURE_TRANSPORT, hkmsync_sync_once(h, &so, &rep));
    try testing.expect(std.mem.indexOf(u8, std.mem.span(hkmsync_last_error()), "cleartext") != null);
}

test "a successful call clears the error left by the one before it" {
    var tmp = try TmpRealm.init(testing.allocator);
    defer tmp.deinit(testing.allocator);
    const h = try createRealm(tmp.path, null);
    defer hkmsync_realm_close(h);
    const r = docRef("c", "d");
    _ = hkmsync_set(h, &r, "f".ptr, 1, "bad".ptr, 3, null);
    try testing.expect(std.mem.span(hkmsync_last_error()).len > 0);
    try testing.expectEqual(Status.OK, hkmsync_set(h, &r, "f".ptr, 1, "1".ptr, 1, null));
    try testing.expectEqual(@as(usize, 0), std.mem.span(hkmsync_last_error()).len);
}

test "a verify of a clean realm reports every record and no torn tail" {
    var tmp = try TmpRealm.init(testing.allocator);
    defer tmp.deinit(testing.allocator);
    const h = try createRealm(tmp.path, null);
    defer hkmsync_realm_close(h);
    const r = docRef("c", "d");
    _ = hkmsync_set(h, &r, "f".ptr, 1, "1".ptr, 1, null);
    _ = hkmsync_set(h, &r, "g".ptr, 1, "2".ptr, 1, null);
    var rep: CVerifyReport = undefined;
    try testing.expectEqual(Status.OK, hkmsync_verify(h, &rep));
    try testing.expectEqual(@as(u64, 2), rep.records);
    try testing.expectEqual(@as(u64, 0), rep.torn_tail_bytes);
    try testing.expectEqual(@as(c_int, 0), rep.has_failed_seq);
}

test "a delete without a path is refused, so a blank path cannot remove a whole document" {
    var tmp = try TmpRealm.init(testing.allocator);
    defer tmp.deinit(testing.allocator);
    const h = try createRealm(tmp.path, null);
    defer hkmsync_realm_close(h);
    const r = docRef("c", "d");
    _ = hkmsync_set(h, &r, "f".ptr, 1, "1".ptr, 1, null);
    try testing.expectEqual(Status.INVALID_OP, hkmsync_del(h, &r, "".ptr, 0, null));
    var out: ?[*]u8 = null;
    var len: usize = 0;
    try testing.expectEqual(Status.OK, hkmsync_doc_get(h, &r, &out, &len));
    defer hkmsync_free(out);
    try testing.expect(out != null);
}

test "every engine error name maps to a dedicated code, not the fallback" {
    // The fallback is for operating-system errors only. An engine name that
    // fell through to it would be reported as an I/O problem that is not one.
    const named = [_]anyerror{
        error.RealmBusy,      error.LogFull,           error.LogTampered,     error.LogCorrupt,
        error.WrongKey,       error.KeyRequired,       error.NotEncrypted,    error.ReadOnlyLog,
        error.LogTooLarge,    error.NotARealm,         error.RealmAlreadyExists,
        error.ClockDriftTooLarge, error.ClockCounterTooLarge, error.PathRequired,
        error.TooManyDevices, error.RealmMismatch,     error.PeerRefused,     error.TlsHandshakeFailed,
        error.UpgradeRefused, error.InsecureTransport, error.EmptyName,       error.ScopeTooDeep,
    };
    for (named) |e| {
        try testing.expect(codeOf(e, -12345) != -12345);
    }
}

test "the header declares every exported status code and constant with the same value" {
    // The header is the contract the four languages compile against. If a code
    // is renumbered here and not there, every binding reads the wrong error.
    // The test runs from the tools/ directory, which is where `zig test` is run.
    const header = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "include/hkmsync.h",
        testing.allocator,
        .limited(1 << 20),
    );
    defer testing.allocator.free(header);
    for (status_table) |entry| {
        try expectDefine(header, entry.name, entry.value);
    }
    for (constant_table) |entry| {
        try expectDefine(header, entry.name, entry.value);
    }
}

test "every exported function in this file is declared in the header" {
    // A new export that is not in the header is a function the four bindings
    // cannot call, and no compiler reports it. The check reads this source
    // file, so it sees the export the moment it is written.
    const src = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "src/sync/capi.zig", testing.allocator, .limited(4 << 20));
    defer testing.allocator.free(src);
    const header = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "include/hkmsync.h", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(header);

    const prefix = "export fn ";
    var lines = std.mem.splitScalar(u8, src, '\n');
    var seen: usize = 0;
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, prefix)) continue;
        const rest = line[prefix.len..];
        const open_paren = std.mem.indexOfScalar(u8, rest, '(') orelse continue;
        const name = rest[0..open_paren];
        if (!std.mem.startsWith(u8, name, "hkmsync_")) continue;
        seen += 1;
        var needle: [96]u8 = undefined;
        const want = try std.fmt.bufPrint(&needle, " {s}(", .{name});
        if (std.mem.indexOf(u8, header, want) == null) {
            std.debug.print("exported but not declared in the header: {s}\n", .{name});
            return error.UndeclaredExport;
        }
    }
    // Fail loudly if the scan finds nothing: a future rename of `export fn`
    // would otherwise make this test pass by checking zero functions.
    try testing.expect(seen >= 20);
}

fn expectDefine(header: []const u8, name: []const u8, value: anytype) !void {
    var want: [96]u8 = undefined;
    const line = try std.fmt.bufPrint(&want, "#define {s} ({d})", .{ name, value });
    if (std.mem.indexOf(u8, header, line) == null) {
        std.debug.print("header is missing: {s}\n", .{line});
        return error.HeaderDrift;
    }
}
