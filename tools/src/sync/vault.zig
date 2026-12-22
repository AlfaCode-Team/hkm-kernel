//! Keys, and bytes sealed with them — the one place encryption at rest lives.
//!
//! WHAT IS ENCRYPTED, AND WHAT IS NOT
//!     The oplog. Every op in it: every document write, every value, every
//!     collection and document name, and the whole directory — groups,
//!     projects, rooms and memberships, since those are ops too. That is all
//!     of a realm's CONTENT.
//!
//!     Not the side files. `realm.json` holds the realm id, this replica's
//!     device id and a format version; `devices.json` holds device ids,
//!     labels and acknowledgement cursors; `peers.json` holds peer addresses;
//!     `consumers.json` holds consumer group names and cursors; `creds.json`
//!     holds credential ids, labels, scopes and SHA-256 hashes. That is
//!     metadata, and it is deliberately left legible: every one of those
//!     files has a recovery path that must work when something is wrong, and
//!     an operator who has lost the key still needs to be able to see which
//!     devices a realm knew about. The rule to state out loud is the simple
//!     one: a stolen realm directory yields NO document content without the
//!     key, and no credential is usable from it either way, but it does yield
//!     the shape of the deployment.
//!
//! WHY XCHACHA20-POLY1305
//!     It is an AEAD, so the tag is what detects tampering — a flipped byte in
//!     a record fails authentication rather than decrypting to plausible
//!     rubbish. And its nonce is 24 bytes, which is the property the oplog
//!     actually needs: a nonce may be drawn at random for every record with no
//!     birthday-bound bookkeeping. The alternative, deriving a nonce from the
//!     record's offset, looked tidier and is a trap here — the torn-tail
//!     repair truncates the file, so the NEXT append lands at an offset a
//!     discarded record already used. Same key, same nonce, different
//!     plaintext is the one mistake that breaks a stream cipher outright.
//!
//! WHY A KEY CHECK VALUE IN THE HEADER
//!     Without one, the wrong key is indistinguishable from a corrupt file:
//!     both arrive as a failed tag on record one. With one, `open` can say
//!     "wrong key" before it reads a single record, and a tag failure after a
//!     correct key check means what it should mean — the file was edited.

const std = @import("std");

const Io = std.Io;
const Dir = std.Io.Dir;
const File = std.Io.File;

const Aead = std.crypto.aead.chacha_poly.XChaCha20Poly1305;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;
const argon2 = std.crypto.pwhash.argon2;

pub const key_len = Aead.key_length;
pub const nonce_len = Aead.nonce_length;
pub const tag_len = Aead.tag_length;
/// Bytes a sealed record costs over its plaintext.
pub const overhead = nonce_len + tag_len;
pub const salt_len = 16;
pub const check_len = 16;

pub const Key = [key_len]u8;

/// On disk as one byte, so an unknown value from a future version must be
/// representable rather than undefined behaviour — hence non-exhaustive.
pub const Cipher = enum(u8) { xchacha20_poly1305 = 1, _ };
pub const Kdf = enum(u8) {
    /// The key is the key: 32 bytes from a key file or from `generate`.
    raw = 0,
    argon2id = 1,
    _,
};

/// Argon2id cost, recorded in the file that was written with it so the
/// defaults can be raised later without orphaning existing realms.
pub const KdfParams = struct {
    /// Iterations.
    t: u32 = 3,
    /// Memory, in kibibytes.
    m_kib: u32 = 64 * 1024,
    /// Lanes.
    p: u8 = 1,

    /// Chosen for a key derived ONCE per process, not per request: 64 MiB and
    /// three passes is roughly a quarter-second on a laptop, which nobody
    /// notices at startup and which costs an offline guesser dearly. The
    /// OWASP password-storage figure (19 MiB) is tuned for a login path that
    /// runs per request; this is not that.
    pub const default: KdfParams = .{};
};

pub const Error = error{
    /// The presented key does not match the key check value in the header.
    WrongKey,
    /// The file is encrypted and no secret was supplied.
    KeyRequired,
    /// A secret was supplied for a file that is NOT encrypted. An error rather
    /// than a shrug: a caller that passes a key believes its writes are being
    /// encrypted, and silently appending cleartext would make a liar of it.
    NotEncrypted,
    UnsupportedCipher,
    UnsupportedKdf,
    /// A complete record failed its authentication tag. With a correct key
    /// check this means the bytes were edited.
    NotAuthentic,
    /// Not 64 hex characters.
    BadKeyFile,
    EmptyPassphrase,
};

/// How a caller names the key, before any file has been read.
///
/// A passphrase cannot be turned into a key until the salt is known, and the
/// salt lives in the file — so the resolution happens inside `open`, and this
/// is what gets handed to it. One union, so there is exactly one place in the
/// engine that calls a KDF.
pub const Secret = union(enum) {
    none,
    key: Key,
    passphrase: []const u8,

    pub fn given(self: Secret) bool {
        return self != .none;
    }

    /// Resolve against a file's own salt and cost parameters.
    pub fn resolve(
        self: Secret,
        allocator: std.mem.Allocator,
        io: Io,
        salt: [salt_len]u8,
        params: KdfParams,
    ) !Key {
        return switch (self) {
            .none => error.KeyRequired,
            .key => |k| k,
            .passphrase => |p| try deriveFromPassphrase(allocator, io, p, salt, params),
        };
    }

    /// Which KDF a file written with this secret should record.
    pub fn kdf(self: Secret) Kdf {
        return switch (self) {
            .passphrase => .argon2id,
            else => .raw,
        };
    }
};

pub fn generate(io: Io) Key {
    var k: Key = undefined;
    io.random(&k);
    return k;
}

pub fn randomSalt(io: Io) [salt_len]u8 {
    var s: [salt_len]u8 = undefined;
    io.random(&s);
    return s;
}

pub fn deriveFromPassphrase(
    allocator: std.mem.Allocator,
    io: Io,
    passphrase: []const u8,
    salt: [salt_len]u8,
    params: KdfParams,
) !Key {
    if (passphrase.len == 0) return error.EmptyPassphrase;
    var k: Key = undefined;
    try argon2.kdf(
        allocator,
        &k,
        passphrase,
        &salt,
        .{ .t = params.t, .m = params.m_kib, .p = params.p },
        .argon2id,
        io,
    );
    return k;
}

/// A value that proves a key is the right one without revealing it.
///
/// HMAC rather than "encrypt a known string": the output is not a ciphertext
/// anybody can attack with a chosen plaintext, and 16 bytes of it is far more
/// than enough to tell two keys apart while being far too little to invert.
pub fn keyCheck(key: Key, salt: [salt_len]u8) [check_len]u8 {
    var msg: [8 + salt_len]u8 = undefined;
    @memcpy(msg[0..8], "hkmsync1");
    @memcpy(msg[8..], &salt);
    var mac: [HmacSha256.mac_length]u8 = undefined;
    HmacSha256.create(&mac, &msg, &key);
    return mac[0..check_len].*;
}

pub fn checkMatches(key: Key, salt: [salt_len]u8, want: [check_len]u8) bool {
    const got = keyCheck(key, salt);
    return std.crypto.timing_safe.eql([check_len]u8, got, want);
}

/// Seal `plaintext` into `out`, which must be exactly `overhead` bytes longer.
///
/// Layout: nonce | ciphertext | tag. The nonce travels with the record rather
/// than being derived from its position — see the note at the top of the file
/// about why a positional nonce is unsafe in an append-only log that repairs
/// its own tail.
pub fn seal(io: Io, key: Key, plaintext: []const u8, aad: []const u8, out: []u8) void {
    std.debug.assert(out.len == plaintext.len + overhead);
    var nonce: [nonce_len]u8 = undefined;
    io.random(&nonce);
    @memcpy(out[0..nonce_len], &nonce);
    const ct = out[nonce_len..][0..plaintext.len];
    const tag = out[nonce_len + plaintext.len ..][0..tag_len];
    Aead.encrypt(ct, tag, plaintext, aad, nonce, key);
}

/// Open a sealed record into `out`, which must be exactly `sealed.len -
/// overhead` bytes. `out` holds undefined bytes on failure.
pub fn unseal(key: Key, sealed: []const u8, aad: []const u8, out: []u8) Error!void {
    if (sealed.len < overhead) return error.NotAuthentic;
    const body_len = sealed.len - overhead;
    std.debug.assert(out.len == body_len);
    const nonce: [nonce_len]u8 = sealed[0..nonce_len].*;
    const ct = sealed[nonce_len..][0..body_len];
    const tag: [tag_len]u8 = sealed[nonce_len + body_len ..][0..tag_len].*;
    Aead.decrypt(out, ct, tag, aad, nonce, key) catch return error.NotAuthentic;
}

// ── key files ────────────────────────────────────────────────────────────

pub const key_file_hex_len = key_len * 2;

/// Write a key file: 64 hex characters and a newline, mode 0600.
///
/// Hex rather than raw bytes so the file survives being pasted into a secret
/// manager, an environment variable or a terminal, which is how a key reaches
/// a server in practice.
pub fn writeKeyFile(io: Io, path: []const u8, key: Key) !void {
    var text: [key_file_hex_len + 1]u8 = undefined;
    _ = std.fmt.bufPrint(text[0..key_file_hex_len], "{x}", .{&key}) catch unreachable;
    text[key_file_hex_len] = '\n';

    // `exclusive` so this can never overwrite a key that a realm is already
    // encrypted with. Losing that file loses the realm.
    const f = try Dir.cwd().createFile(io, path, .{ .exclusive = true });
    defer f.close(io);
    // Before the bytes, not after: a key file must never exist, even for an
    // instant, with the mode the umask would have given it.
    tighten(f, io);
    try f.writePositionalAll(io, &text, 0);
    try f.sync(io);
}

/// Narrow a file to owner-only, where the platform has such a concept.
fn tighten(f: File, io: Io) void {
    if (!@hasDecl(File.Permissions, "fromMode")) return;
    f.setPermissions(io, File.Permissions.fromMode(0o600)) catch {};
}

pub const KeyFile = struct {
    key: Key,
    /// True when other users on the machine can read the file. Reported rather
    /// than refused: a container image or a CI checkout can land a key 0644
    /// through no fault of the operator, and refusing to start is a worse
    /// failure than starting with a warning.
    world_readable: bool,
};

pub fn readKeyFile(allocator: std.mem.Allocator, io: Io, path: []const u8) !KeyFile {
    const raw = try Dir.cwd().readFileAlloc(io, path, allocator, .limited(4096));
    defer allocator.free(raw);
    const text = std.mem.trim(u8, raw, " \t\r\n");
    if (text.len != key_file_hex_len) return error.BadKeyFile;
    var key: Key = undefined;
    _ = std.fmt.hexToBytes(&key, text) catch return error.BadKeyFile;

    var loose = false;
    if (@hasDecl(File.Permissions, "toMode")) {
        if (Dir.cwd().statFile(io, path, .{})) |st| {
            loose = (st.permissions.toMode() & 0o077) != 0;
        } else |_| {}
    }
    return .{ .key = key, .world_readable = loose };
}

// ───────────────────────────── tests ─────────────────────────────

const testing = std.testing;

test "a sealed record opens with the same key and the same aad" {
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const key = generate(io);
    const plain = "the quick brown fox";
    const aad = "position 1234";

    var sealed: [plain.len + overhead]u8 = undefined;
    seal(io, key, plain, aad, &sealed);
    // The plaintext is not in the sealed bytes anywhere.
    try testing.expect(std.mem.indexOf(u8, &sealed, "brown") == null);

    var out: [plain.len]u8 = undefined;
    try unseal(key, &sealed, aad, &out);
    try testing.expectEqualStrings(plain, &out);
}

test "a different key, a different aad or a flipped byte all fail to open" {
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const key = generate(io);
    const other = generate(io);
    const plain = "ward 4 observations";

    var sealed: [plain.len + overhead]u8 = undefined;
    seal(io, key, plain, "aad", &sealed);
    var out: [plain.len]u8 = undefined;

    try testing.expectError(error.NotAuthentic, unseal(other, &sealed, "aad", &out));
    try testing.expectError(error.NotAuthentic, unseal(key, &sealed, "different", &out));

    // Every byte of the record is covered by the tag — nonce, ciphertext and
    // the tag itself. Flipping any one of them is detected.
    for ([_]usize{ 0, nonce_len, sealed.len - 1 }) |i| {
        var damaged = sealed;
        damaged[i] ^= 0x80;
        try testing.expectError(error.NotAuthentic, unseal(key, &damaged, "aad", &out));
    }
}

test "two seals of the same plaintext differ" {
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const key = generate(io);
    var a: [5 + overhead]u8 = undefined;
    var b: [5 + overhead]u8 = undefined;
    seal(io, key, "hello", "", &a);
    seal(io, key, "hello", "", &b);
    // A fresh nonce per record, so an observer cannot tell that two records
    // hold the same bytes.
    try testing.expect(!std.mem.eql(u8, &a, &b));
}

test "the key check tells a right key from a wrong one" {
    var threaded: Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const salt = randomSalt(io);
    const key = generate(io);
    const check = keyCheck(key, salt);
    try testing.expect(checkMatches(key, salt, check));
    try testing.expect(!checkMatches(generate(io), salt, check));
    // The same key under a different salt is a different check value, so a
    // record cannot be moved between two files that share a key.
    try testing.expect(!checkMatches(key, randomSalt(io), check));
}

test "a passphrase derives the same key from the same salt and not otherwise" {
    const a = testing.allocator;
    var threaded: Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    // Deliberately cheap parameters: this test proves the wiring, not the cost.
    const cheap: KdfParams = .{ .t = 1, .m_kib = 256, .p = 1 };
    const salt = randomSalt(io);

    const k1 = try deriveFromPassphrase(a, io, "correct horse battery", salt, cheap);
    const k2 = try deriveFromPassphrase(a, io, "correct horse battery", salt, cheap);
    try testing.expectEqualSlices(u8, &k1, &k2);

    const k3 = try deriveFromPassphrase(a, io, "correct horse batteru", salt, cheap);
    try testing.expect(!std.mem.eql(u8, &k1, &k3));

    const k4 = try deriveFromPassphrase(a, io, "correct horse battery", randomSalt(io), cheap);
    try testing.expect(!std.mem.eql(u8, &k1, &k4));

    try testing.expectError(error.EmptyPassphrase, deriveFromPassphrase(a, io, "", salt, cheap));
}

test "a key file round-trips and refuses to overwrite" {
    const a = testing.allocator;
    var threaded: Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var seed: [8]u8 = undefined;
    io.random(&seed);
    const dir = try std.fmt.allocPrint(a, "/tmp/hkm-vault-{x}", .{std.mem.readInt(u64, &seed, .little)});
    defer a.free(dir);
    try Dir.cwd().createDirPath(io, dir);
    const path = try std.fs.path.join(a, &.{ dir, "realm.key" });
    defer a.free(path);
    defer {
        Dir.cwd().deleteFile(io, path) catch {};
        Dir.cwd().deleteDir(io, dir) catch {};
    }

    const key = generate(io);
    try writeKeyFile(io, path, key);
    const got = try readKeyFile(a, io, path);
    try testing.expectEqualSlices(u8, &key, &got.key);
    // Written 0600, so nothing to warn about.
    try testing.expect(!got.world_readable);

    // A second write must not clobber the first: that file is the only copy of
    // the key a realm was encrypted with.
    try testing.expectError(error.PathAlreadyExists, writeKeyFile(io, path, generate(io)));

    // Garbage is rejected rather than hashed into a plausible key.
    try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "not hex\n" });
    try testing.expectError(error.BadKeyFile, readKeyFile(a, io, path));
}

test "a secret resolves to a key, and none is an error" {
    const a = testing.allocator;
    var threaded: Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    const salt = randomSalt(io);
    const cheap: KdfParams = .{ .t = 1, .m_kib = 256, .p = 1 };
    const key = generate(io);

    const direct: Secret = .{ .key = key };
    try testing.expectEqualSlices(u8, &key, &(try direct.resolve(a, io, salt, cheap)));
    try testing.expectEqual(Kdf.raw, direct.kdf());

    const phrase: Secret = .{ .passphrase = "open sesame" };
    try testing.expectEqual(Kdf.argon2id, phrase.kdf());
    _ = try phrase.resolve(a, io, salt, cheap);

    const nothing: Secret = .none;
    try testing.expect(!nothing.given());
    try testing.expectError(error.KeyRequired, nothing.resolve(a, io, salt, cheap));
}
