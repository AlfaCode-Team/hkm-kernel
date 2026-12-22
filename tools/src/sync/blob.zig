//! Attachments — immutable, content-addressed blobs stored beside the oplog.
//!
//! WHY NOT IN THE LOG
//!     A value is capped at `op.max_value_len` (1 MiB) and every op is read
//!     into memory at open, with the whole log capped at 512 MiB. A photograph
//!     or a scan has nowhere to go in that structure, and putting one there
//!     would make every replica download it just to replay history. So a blob
//!     lives on its own path: the op carries only the digest, and the bytes
//!     travel separately, in chunks, on demand.
//!
//! LAYOUT
//!     <realm>/blobs/<first 2 hex>/<64 hex digest>         a finished blob
//!     <realm>/blobs/<first 2 hex>/<64 hex digest>.tmp     a put in progress
//!     <realm>/blobs/<first 2 hex>/<64 hex digest>.part    a transfer in progress
//!
//!     Only the first two forms are ever read as blobs. A `.tmp` or `.part`
//!     is invisible to every reader until it is renamed into place, so a
//!     crash can leave one behind but can never leave a half blob under a
//!     digest name.
//!
//! DIGEST: SHA-256 OF THE PLAINTEXT
//!     Chosen from what `std.crypto.hash` offers in 0.17.1: SHA-256 and
//!     BLAKE3 are both there. SHA-256 wins on three counts. It is the hash the
//!     sync engine already uses for credentials (creds.zig), so there is one
//!     hash family to audit rather than two. Its output is what `shasum -a 256`
//!     prints, so an operator can check a stored file against its own name
//!     with a tool that is on every machine. And a 64 KiB frame at disk and
//!     network speed is not where the hash cost lands; BLAKE3's software
//!     advantage is not one this engine needs. Speed was not measured here.
//!
//!     The digest is of the PLAINTEXT, not the ciphertext, and that is safe
//!     here for one reason and leaks one thing. Safe: the sealed bytes change
//!     on every seal (a fresh random base nonce per blob), so a digest of the
//!     ciphertext would name a different file each time the same attachment
//!     was stored — deduplication would be impossible. Hashing the plaintext
//!     keeps the name stable, and the name reveals nothing about the content
//!     beyond what a preimage-resistant hash reveals. Leaks: the digest is the
//!     FILE NAME, and file names are not encrypted, so anyone who can read the
//!     realm directory learns the set of attachments the realm holds by
//!     computing the digest of a candidate file. A known photograph can be
//!     confirmed present. Identical attachments are recognisable across every
//!     realm that holds them, because the name is the same everywhere. A keyed
//!     name (an HMAC under the realm key) would close the confirmation attack
//!     and break cross-realm recognition; it was not chosen because the
//!     requirement names the plaintext digest, and the leak is stated here
//!     instead of hidden. The side files already expose device and document
//!     shape by the same deliberate rule (see vault.zig).
//!
//! CHUNKS AND RANGES
//!     A blob is cut into `chunk_size` (64 KiB) plaintext chunks. A sealed
//!     chunk is stored as ciphertext followed by its 16-byte tag, so a sealed
//!     frame is `chunk_size + 16` bytes except the last, which is shorter. The
//!     offset of every frame is therefore computed, not read, which makes any
//!     range a seek. A transfer request asks for at most `max_range` stored
//!     bytes, and a receiver resumes at a frame boundary (see `Receive`).
//!
//! ENCRYPTION AT REST — SAME DISCIPLINE AS THE OPLOG
//!     When the realm has a key, every blob is sealed with XChaCha20-Poly1305,
//!     the same AEAD vault.zig uses for log records. Three things differ from a
//!     log record, and each is forced:
//!       * A blob is many frames, so the nonce is a PER-BLOB random 24-byte
//!         base in the header, XORed with the chunk index for each frame. A
//!         positional nonce derived from the file offset is the mistake vault.zig
//!         warns about. Within a blob the index makes every frame's nonce
//!         distinct. Across blobs two frames share a nonce only if their random
//!         bases agree in all 24 bytes, a 2^-192 event per pair; over N frames
//!         that is about N^2 / 2^193, far below any realistic N.
//!       * vault.seal draws a fresh random nonce per call and cannot take a
//!         derived one, so the frames call the std AEAD directly with the same
//!         key type and the same tag length.
//!       * The associated data binds each frame to: the realm id (so a blob
//!         cannot be lifted into another realm that shares the key), the
//!         digest (so it cannot be renamed to another blob's name), the chunk
//!         size, the total plaintext length, and the chunk index (so frames
//!         cannot be reordered, dropped from the tail, or spliced). A tag
//!         failure after the header and key_id checks means the bytes were
//!         edited, a wrong realm binding, or a swapped name.
//!     The realm id is `realm.json`'s id, not the oplog salt. The salt is
//!     per oplog file, so a compaction or a rekey would change it and orphan
//!     every blob; the realm id is shared by every replica and stable across
//!     both.
//!
//!     The header carries a 16-byte `key_id` (HMAC of the key over a fixed
//!     label and the realm id) so a reader can say "sealed under a key this
//!     realm does not hold" instead of "corrupt", and so `rekey` can tell a
//!     blob already converted from one still waiting.
//!
//!     Cleartext realms store the raw bytes with no header at all. That keeps
//!     `sha256sum` a valid check on them. The mode is decided by the REALM,
//!     never by sniffing the file: a sealed realm refuses a blob without the
//!     header rather than reading it as cleartext, so `key set` cannot leave
//!     a blob in the clear and call it encrypted.
//!
//! IMMUTABILITY
//!     A blob is never edited. Installation is `hardLink(tmp, final)`, which
//!     the filesystem refuses if the name exists, so a put can never overwrite
//!     a finished blob. A put of bytes whose digest already exists is a no-op
//!     on the content: the existing file is kept byte for byte, and the only
//!     thing written is its modification time, which is the retention lease
//!     `collect` reads (a blob touched recently is not reclaimed).
//!
//! GARBAGE COLLECTION — THE FLOOR
//!     A blob is reachable if a live op references its digest. Anything else
//!     is reclaimable, but reclaiming it is data loss whenever a device still
//!     needs the bytes: a device can hold an op that names a blob and not yet
//!     have fetched it. So `collect` mirrors `Store.compact`'s guards and adds
//!     one that compaction does not need:
//!       * the caller's `Floor` must show every device AND every consumer
//!         group at the log's last sequence. Compaction prunes behind the
//!         device horizon; blob collection refuses to run until nothing is
//!         behind at all. When every device has every op, every device's state
//!         is the server's state, and the server's state references only what
//!         `live` names. The stricter floor is the price of not knowing which
//!         blob each device has fetched.
//!       * a retention window (`keep_ms`) protects a blob that was written or
//!         re-put recently, so a peer that just checked for it and is about
//!         to push the op that names it is not raced by the sweep.
//!     A refusal is an error, and nothing is removed when it happens.
//!
//! CONCURRENCY
//!     `put`, `receive` and `collect` must run under the realm lock, the same
//!     lock `Store.open` takes for writing. This module does not take it: it
//!     has no `Store`, and a second lock here would be a second authority.

const std = @import("std");
const vault = @import("vault.zig");
const scope_mod = @import("scope.zig");

const Io = std.Io;
const Dir = std.Io.Dir;
const File = std.Io.File;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Aead = std.crypto.aead.chacha_poly.XChaCha20Poly1305;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;

/// Directory under the realm that holds every blob.
pub const blobs_dir = "blobs";
/// Bytes in a digest: SHA-256 of the plaintext.
pub const digest_len: usize = Sha256.digest_length;
/// A blob's name: its SHA-256 digest of the plaintext.
pub const Digest = [digest_len]u8;
/// Characters in a digest's hex spelling, which is the file name.
pub const hex_len: usize = digest_len * 2;

/// Plaintext bytes per chunk. Small enough that two frames in flight fit in
/// a few hundred KiB however large the blob, and large enough that the
/// per-frame overhead (16 bytes of tag) is a quarter of a percent.
pub const chunk_size: usize = 64 * 1024;
/// Stored bytes a single range read may return. Equal to one chunk, so a
/// transfer request never asks for more memory than one frame's worth.
pub const max_range: usize = 64 * 1024;

/// First eight bytes of a sealed blob. A cleartext blob has no header.
pub const magic = "HKMBLOB1";
/// Bumped only for a change an older reader cannot interpret.
pub const format_version: u8 = 1;
/// Fixed, so a reader can compute every frame offset from the header alone.
pub const header_len: usize = 96;
/// Authentication tag bytes after each sealed frame.
pub const tag_len: usize = vault.tag_len;
/// Base nonce bytes in a sealed blob's header.
pub const nonce_len: usize = vault.nonce_len;
/// Bytes of the key identifier in a sealed blob's header.
pub const key_id_len: usize = 16;
/// Stored bytes of one full sealed frame.
pub const frame_len: usize = chunk_size + tag_len;

const aad_label = "hkm-blob-v1";
const key_id_label = "hkm-blob-key-id-v1";
const aad_len: usize = aad_label.len + 8 + digest_len + 4 + 8 + 8;

/// Errors this module raises itself. The `Error` set below adds the std I/O
/// errors each operation can surface, so a caller sees one set.
pub const BlobError = error{
    /// No blob with that digest is stored here.
    NotFound,
    /// The header is missing, truncated, from another format, or disagrees
    /// with the digest, length or key it was asked to serve.
    BadHeader,
    /// The bytes do not authenticate. With the header and key_id already
    /// checked, this means edited bytes, a swapped name, or a blob sealed
    /// under this key for a different realm.
    NotAuthentic,
    /// The plaintext does not hash to the digest the blob is named by.
    DigestMismatch,
    /// The blob was sealed under a key this realm does not hold. Not
    /// corruption, and not something to retry: the replicas disagree on the
    /// key, and the blob cannot cross until they agree.
    KeyMismatch,
    /// One side is sealed and the other is not. A cleartext blob is never
    /// accepted into a sealed realm, and a sealed one is never served into a
    /// cleartext realm as though it were plaintext.
    ModeMismatch,
    /// The source file changed size or content between the two passes a put
    /// makes over it. Nothing was installed.
    SourceChanged,
    /// `finish` was called before every byte of the blob had arrived.
    Incomplete,
    /// A write was not at the end of what the transfer already holds. Writes
    /// are sequential on purpose: a gap would be a hole that verification
    /// cannot place.
    OffsetMismatch,
    /// A write would run past the length the peer declared.
    Overrun,
    /// `collect` refused: a device or a consumer group is behind the log.
    FloorBehindLog,
};

/// Every error a blob operation can return: this module's own, plus the std
/// I/O and allocation errors the operations surface.
pub const Error = BlobError || std.mem.Allocator.Error ||
    Io.File.OpenError || Io.File.ReadPositionalError || Io.File.WritePositionalError ||
    Io.File.SyncError || Io.File.LengthError || Io.File.SetLengthError ||
    Io.File.StatError || Dir.StatFileError || Dir.DeleteFileError || Dir.RenameError ||
    Dir.HardLinkError || Dir.CreateDirPathError || Dir.OpenError || Dir.SetTimestampsError ||
    Dir.Iterator.Error;

/// How a realm seals its blobs. `key` is the same value `log.encryptionKey()`
/// returns, so the blob and the oplog are under one key. `null` is a
/// cleartext realm.
pub const Binding = struct {
    /// The realm key, or null for a cleartext realm.
    key: ?vault.Key = null,
    /// `realm.json`'s id. Shared by every replica of the realm; it is what
    /// stops a blob sealed for one realm from opening in another that shares
    /// the key.
    realm_id: u64,
};

/// A blob's header, or for a cleartext blob, what the file size says. This is
/// what a peer answers to a stat and what a receiver checks before a byte is
/// written.
pub const Manifest = struct {
    digest: Digest,
    /// Length of the plaintext.
    plain_len: u64,
    /// Length of the stored bytes: the header, the frames and their tags when
    /// sealed; equal to `plain_len` when not.
    stored_len: u64,
    sealed: bool,
    /// Zero for cleartext.
    key_id: [key_id_len]u8 = @splat(0),
    /// Zero for cleartext.
    base_nonce: [nonce_len]u8 = @splat(0),
};

/// Where the frame offsets and lengths come from. Computed, never read, so a
/// range is a seek.
const Layout = struct {
    plain_len: u64,
    sealed: bool,

    /// Number of frames. An empty blob still has one frame: a zero-length
    /// frame carries a tag, so truncating a sealed empty blob to nothing is
    /// detected rather than read as a valid empty blob.
    fn chunks(self: Layout) u64 {
        if (self.plain_len == 0) return 1;
        return (self.plain_len + chunk_size - 1) / chunk_size;
    }

    /// Plaintext bytes in frame `idx`. Every frame but the last is full.
    fn framePlain(self: Layout, idx: u64) usize {
        const start = idx * chunk_size;
        if (self.plain_len <= start) return 0;
        return @intCast(@min(@as(u64, chunk_size), self.plain_len - start));
    }

    fn frameStored(self: Layout, idx: u64) usize {
        return self.framePlain(idx) + if (self.sealed) tag_len else 0;
    }

    /// Stored offset of frame `idx`. Uniform because every frame before the
    /// last is exactly `frame_len`.
    fn frameOffset(self: Layout, idx: u64) u64 {
        if (!self.sealed) return idx * chunk_size;
        return header_len + idx * frame_len;
    }

    fn storedLen(self: Layout) u64 {
        if (!self.sealed) return self.plain_len;
        return header_len + self.plain_len + self.chunks() * tag_len;
    }

    /// Frames fully present in a stored file of `size` bytes. A frame is
    /// complete only when its whole stored length is there; a partial last
    /// frame is not, and is not verified, because its tag is not yet on disk.
    fn completeFrames(self: Layout, size: u64) u64 {
        if (!self.sealed) return 0;
        if (size < header_len) return 0;
        const n = self.chunks();
        const k = (size - header_len) / frame_len;
        if (k >= n) return n;
        if (k == n - 1) {
            const last_end = self.frameOffset(k) + self.frameStored(k);
            return if (size >= last_end) n else k;
        }
        return k;
    }
};

/// The nonce for frame `idx`: the blob's random base with the index XORed
/// into its first eight bytes. Unique within a blob by construction, and
/// random across blobs through the base.
fn frameNonce(base: [nonce_len]u8, idx: u64) [nonce_len]u8 {
    var n = base;
    var le: [8]u8 = undefined;
    std.mem.writeInt(u64, &le, idx, .little);
    for (0..8) |i| n[i] ^= le[i];
    return n;
}

fn frameAad(realm_id: u64, digest: Digest, plain_len: u64, idx: u64) [aad_len]u8 {
    var aad: [aad_len]u8 = undefined;
    var at: usize = 0;
    @memcpy(aad[at..][0..aad_label.len], aad_label);
    at += aad_label.len;
    std.mem.writeInt(u64, aad[at..][0..8], realm_id, .little);
    at += 8;
    @memcpy(aad[at..][0..digest_len], &digest);
    at += digest_len;
    std.mem.writeInt(u32, aad[at..][0..4], @intCast(chunk_size), .little);
    at += 4;
    std.mem.writeInt(u64, aad[at..][0..8], plain_len, .little);
    at += 8;
    std.mem.writeInt(u64, aad[at..][0..8], idx, .little);
    return aad;
}

/// Stable identifier for a key within a realm: an HMAC under the key, so
/// checking a guessed key against it is no easier than against vault.zig's
/// key check. Per realm, so two realms sharing a key show different ids.
pub fn keyIdOf(key: vault.Key, realm_id: u64) [key_id_len]u8 {
    var msg: [key_id_label.len + 8]u8 = undefined;
    @memcpy(msg[0..key_id_label.len], key_id_label);
    std.mem.writeInt(u64, msg[key_id_label.len..][0..8], realm_id, .little);
    var mac: [HmacSha256.mac_length]u8 = undefined;
    HmacSha256.create(&mac, &msg, &key);
    return mac[0..key_id_len].*;
}

fn encodeHeader(digest: Digest, plain_len: u64, base: [nonce_len]u8, key_id: [key_id_len]u8) [header_len]u8 {
    var h: [header_len]u8 = @splat(0);
    @memcpy(h[0..8], magic);
    h[8] = format_version;
    h[9] = @intFromEnum(vault.Cipher.xchacha20_poly1305);
    std.mem.writeInt(u32, h[10..14], @intCast(chunk_size), .little);
    std.mem.writeInt(u64, h[14..22], plain_len, .little);
    @memcpy(h[22..54], &digest);
    @memcpy(h[54..78], &base);
    @memcpy(h[78..94], &key_id);
    return h;
}

/// Parse a header. Every field is checked against this build's constants, so
/// a header from another format, another cipher or another chunk size is
/// refused before any frame is read under the wrong parameters.
fn decodeHeader(h: *const [header_len]u8) BlobError!Manifest {
    if (!std.mem.eql(u8, h[0..8], magic)) return error.BadHeader;
    if (h[8] != format_version) return error.BadHeader;
    if (h[9] != @intFromEnum(vault.Cipher.xchacha20_poly1305)) return error.BadHeader;
    if (std.mem.readInt(u32, h[10..14], .little) != chunk_size) return error.BadHeader;
    var m: Manifest = .{
        .digest = h[22..54].*,
        .plain_len = std.mem.readInt(u64, h[14..22], .little),
        .stored_len = 0,
        .sealed = true,
        .key_id = h[78..94].*,
        .base_nonce = h[54..78].*,
    };
    m.stored_len = (Layout{ .plain_len = m.plain_len, .sealed = true }).storedLen();
    return m;
}

/// Seal one frame. `out` is `plain.len + tag_len` bytes.
fn sealFrame(key: vault.Key, realm_id: u64, digest: Digest, base: [nonce_len]u8, plain_len: u64, idx: u64, plain: []const u8, out: []u8) void {
    std.debug.assert(out.len == plain.len + tag_len);
    const nonce = frameNonce(base, idx);
    const aad = frameAad(realm_id, digest, plain_len, idx);
    Aead.encrypt(out[0..plain.len], out[plain.len..][0..tag_len], plain, &aad, nonce, key);
}

/// Open one frame into `out`, which is `stored.len - tag_len` bytes.
fn openFrame(key: vault.Key, realm_id: u64, digest: Digest, base: [nonce_len]u8, plain_len: u64, idx: u64, stored: []const u8, out: []u8) BlobError!void {
    std.debug.assert(stored.len == out.len + tag_len);
    const nonce = frameNonce(base, idx);
    const aad = frameAad(realm_id, digest, plain_len, idx);
    const tag: [tag_len]u8 = stored[out.len..][0..tag_len].*;
    Aead.decrypt(out, stored[0..out.len], tag, &aad, nonce, key) catch return error.NotAuthentic;
}

/// Where a blob's plaintext comes from when it is read: a cleartext file, or
/// a sealed file under a known binding. Both read by plaintext offset, so
/// the hash pass, the copy into a new realm and the decrypt-and-serve path
/// are one loop over one interface.
const Source = struct {
    io: Io,
    file: File,
    digest: Digest,
    plain_len: u64,
    /// Null for a cleartext source.
    binding: ?Binding = null,
    base: [nonce_len]u8 = @splat(0),
    /// Scratch for one stored frame and its plaintext. Empty when cleartext.
    frame: []u8 = &.{},
    plain: []u8 = &.{},

    /// Release the scratch a sealed source allocated. The file is the caller's.
    fn deinit(self: *Source, a: std.mem.Allocator) void {
        if (self.frame.len > 0) a.free(self.frame);
        if (self.plain.len > 0) a.free(self.plain);
        self.frame = &.{};
        self.plain = &.{};
    }

    /// Read plaintext starting at `offset` into `buf`. A sealed source
    /// returns up to the end of the frame that holds `offset`, so a caller
    /// that wants a whole blob reads at chunk-aligned offsets. Returns 0 at
    /// or past the end.
    fn readAt(self: *Source, offset: u64, buf: []u8) Error!usize {
        if (offset >= self.plain_len or buf.len == 0) return 0;
        if (self.binding == null) {
            const n: usize = @intCast(@min(@as(u64, buf.len), self.plain_len - offset));
            return try self.file.readPositionalAll(self.io, buf[0..n], offset);
        }
        const layout = Layout{ .plain_len = self.plain_len, .sealed = true };
        const idx = offset / chunk_size;
        const within: usize = @intCast(offset % chunk_size);
        const plen = layout.framePlain(idx);
        const slen = plen + tag_len;
        const got = try self.file.readPositionalAll(self.io, self.frame[0..slen], layout.frameOffset(idx));
        if (got != slen) return error.BadHeader;
        const b = self.binding.?;
        try openFrame(b.key.?, b.realm_id, self.digest, self.base, self.plain_len, idx, self.frame[0..slen], self.plain[0..plen]);
        const n = @min(buf.len, plen - within);
        // A caller verifying a frame passes the scratch itself as `buf`, and
        // the plaintext is already where it belongs. Copying a slice onto
        // itself is undefined behaviour, and Zig's safe build traps on it.
        if (buf.ptr != self.plain.ptr) @memcpy(buf[0..n], self.plain[within..][0..n]);
        return n;
    }
};

/// Stream a whole source once and hash it. Bounded memory: one chunk.
fn digestSource(src: *Source, plain: []u8) Error!Digest {
    var h = Sha256.init(.{});
    var off: u64 = 0;
    while (off < src.plain_len) {
        const n = try src.readAt(off, plain);
        if (n == 0) return error.SourceChanged;
        h.update(plain[0..n]);
        off += n;
    }
    var out: Digest = undefined;
    h.final(&out);
    return out;
}

/// Write one blob's bytes to `dst` under `target`, hashing the plaintext as it
/// goes. The hash is compared at the end against the digest the caller named,
/// so a source that changed underneath the write is never installed.
fn writeBlob(
    io: Io,
    dst: File,
    target: Binding,
    digest: Digest,
    plain_len: u64,
    src: *Source,
    plain: []u8,
    out: []u8,
) Error!void {
    const sealed = target.key != null;
    const layout = Layout{ .plain_len = plain_len, .sealed = sealed };
    var base: [nonce_len]u8 = undefined;
    io.random(&base);
    var pos: u64 = 0;
    if (sealed) {
        const h = encodeHeader(digest, plain_len, base, keyIdOf(target.key.?, target.realm_id));
        try dst.writePositionalAll(io, &h, 0);
        pos = header_len;
    }
    var h = Sha256.init(.{});
    var idx: u64 = 0;
    var read_at: u64 = 0;
    while (idx < layout.chunks()) : (idx += 1) {
        const want = layout.framePlain(idx);
        const got = try src.readAt(read_at, plain[0..want]);
        if (got != want) return error.SourceChanged;
        h.update(plain[0..want]);
        if (sealed) {
            const stored = want + tag_len;
            sealFrame(target.key.?, target.realm_id, digest, base, plain_len, idx, plain[0..want], out[0..stored]);
            try dst.writePositionalAll(io, out[0..stored], pos);
            pos += stored;
        } else {
            try dst.writePositionalAll(io, plain[0..want], pos);
            pos += want;
        }
        read_at += want;
    }
    var got: Digest = undefined;
    h.final(&got);
    if (!std.mem.eql(u8, &got, &digest)) return error.DigestMismatch;
}

/// `put` outcome.
pub const PutResult = struct {
    digest: Digest,
    plain_len: u64,
    /// False when the digest already existed. Nothing was written to the
    /// blob's content; only its modification time was refreshed.
    stored: bool,
};

/// One stored blob's place in a collection pass.
pub const GcReport = struct {
    /// Blobs a live op references. Never touched.
    kept_live: usize = 0,
    /// Unreferenced blobs inside the retention window. Kept.
    kept_recent: usize = 0,
    /// Unreferenced blobs removed.
    removed: usize = 0,
    removed_bytes: u64 = 0,
    /// Abandoned `.tmp` and `.part` files older than the window.
    partials_removed: usize = 0,
};

/// One device or consumer group that the collection floor must account for.
/// The caller builds these from the store's own device and consumer tables,
/// so this module never reads the log or the device table itself.
pub const FloorPeer = struct {
    /// Which table the peer came from. Named in every refusal.
    kind: PeerKind,
    /// Device id as text, or the consumer group name. Borrowed from the caller.
    name: []const u8,
    /// The peer's acknowledged (device) or committed (consumer) sequence.
    cursor: u64,
    /// A retired or forgotten peer holds nothing back, so it never blocks.
    released: bool = false,
};

/// The caller's view of how far every replica has got.
pub const Floor = struct {
    /// The log's last sequence.
    log_last_seq: u64,
    /// Every device and consumer group in the realm. A peer behind
    /// `log_last_seq` that is not `released` blocks collection.
    peers: []const FloorPeer,
};

/// The table a floor peer came from.
pub const PeerKind = enum { device, consumer };

/// The peer holding the floor down: the one furthest behind the log.
pub const Blocker = struct {
    kind: PeerKind,
    name: []const u8,
    cursor: u64,
    log_last_seq: u64,
};

/// What `stat` prints about collection: whether it can run, and if not, who
/// is holding it. Shown next to the compaction horizon, because a realm whose
/// compaction is fine and whose attachments are never collected looks healthy
/// until someone asks.
pub const FloorStatus = struct {
    log_last_seq: u64,
    /// The most-lagging unreleased peer, or null when collection can run.
    blocker: ?Blocker,
    /// How many unreleased peers are behind at all, not only the worst one.
    lagging: usize,
};

/// Filled by `Blobs.collect` on refusal, so the caller can say which peer
/// blocked it. An error value cannot carry a name; this carries it.
pub const Diagnostic = struct {
    blocker: ?Blocker = null,
};

/// The unreleased peer furthest behind the log, or null when every peer is
/// at the log's last sequence (collection may then run).
pub fn floorBlocker(floor: Floor) ?Blocker {
    var worst: ?Blocker = null;
    for (floor.peers) |p| {
        if (p.released or p.cursor >= floor.log_last_seq) continue;
        if (worst == null or p.cursor < worst.?.cursor) {
            worst = .{ .kind = p.kind, .name = p.name, .cursor = p.cursor, .log_last_seq = floor.log_last_seq };
        }
    }
    return worst;
}

/// The floor's state, for `stat`.
pub fn floorStatus(floor: Floor) FloorStatus {
    var lagging: usize = 0;
    for (floor.peers) |p| {
        if (!p.released and p.cursor < floor.log_last_seq) lagging += 1;
    }
    return .{ .log_last_seq = floor.log_last_seq, .blocker = floorBlocker(floor), .lagging = lagging };
}

/// Result of `Blobs.rekey`.
pub const RekeyReport = struct {
    /// Blobs written again under the target binding.
    resealed: usize = 0,
    /// Blobs already under the target binding, left alone. A rerun after an
    /// interruption shows these, which is how it is known to resume.
    already: usize = 0,
};

/// D2: may a connection whose granted scope is `granted` see a blob that is
/// referenced from the partitions `referencing`? True when at least one
/// referencing partition is covered by the grant, by the same segment-boundary
/// rule every op read uses: `acme` covers `acme.clinic` and never `acme-corp`.
/// The empty grant is the whole realm.
///
/// The server calls this on every `blob-stat` and `blob-get`, with the
/// reverse index from digest to referencing partitions. It must answer a
/// `false` exactly as it answers "not held at all": the same bytes, the same
/// timing class. Two different answers are a presence oracle, which is the
/// thing this check exists to prevent.
pub fn visibleTo(granted: []const u8, referencing: []const []const u8) bool {
    for (referencing) |partition| {
        if (scope_mod.covers(granted, partition)) return true;
    }
    return false;
}

/// The blob store of one realm. Holds no file open between calls.
pub const Blobs = struct {
    allocator: std.mem.Allocator,
    io: Io,
    /// `<realm>/blobs`, owned.
    root: []u8,
    binding: Binding,

    /// Bind to the blob directory of the realm at `realm_dir`. Creates
    /// nothing: a realm that never stores an attachment never gets a
    /// `blobs/` directory.
    pub fn init(allocator: std.mem.Allocator, io: Io, realm_dir: []const u8, binding: Binding) std.mem.Allocator.Error!Blobs {
        return .{
            .allocator = allocator,
            .io = io,
            .root = try std.fs.path.join(allocator, &.{ realm_dir, blobs_dir }),
            .binding = binding,
        };
    }

    pub fn deinit(self: *Blobs) void {
        self.allocator.free(self.root);
        self.* = undefined;
    }

    /// Path of the blob with `digest`, with `suffix` appended to its name.
    /// Caller frees.
    fn pathOf(self: *const Blobs, digest: Digest, suffix: []const u8) std.mem.Allocator.Error![]u8 {
        const hex = std.fmt.bytesToHex(digest, .lower);
        const name = try std.fmt.allocPrint(self.allocator, "{s}{s}", .{ &hex, suffix });
        defer self.allocator.free(name);
        return std.fs.path.join(self.allocator, &.{ self.root, hex[0..2], name });
    }

    fn prefixPath(self: *const Blobs, digest: Digest) std.mem.Allocator.Error![]u8 {
        const hex = std.fmt.bytesToHex(digest, .lower);
        return std.fs.path.join(self.allocator, &.{ self.root, hex[0..2] });
    }

    /// Store the bytes of `source`. Returns `stored = false` and writes no
    /// content when the digest is already held.
    ///
    /// Two passes over the source, both bounded to one chunk: the first
    /// computes the digest the name is chosen from, the second seals the
    /// bytes, hashes them again and compares. A file that changed between the
    /// passes is refused with `SourceChanged` rather than installed under a
    /// name it no longer has.
    pub fn put(self: *Blobs, source: File) Error!PutResult {
        const plain_len = try source.length(self.io);
        const plain = try self.allocator.alloc(u8, chunk_size);
        defer self.allocator.free(plain);
        const out = try self.allocator.alloc(u8, frame_len);
        defer self.allocator.free(out);

        var first = Source{ .io = self.io, .file = source, .digest = undefined, .plain_len = plain_len };
        const digest = try digestSource(&first, plain);

        const final = try self.pathOf(digest, "");
        defer self.allocator.free(final);
        if (try self.exists(final)) {
            self.touch(final) catch {};
            return .{ .digest = digest, .plain_len = plain_len, .stored = false };
        }

        const prefix = try self.prefixPath(digest);
        defer self.allocator.free(prefix);
        try Dir.cwd().createDirPath(self.io, prefix);

        const tmp = try self.pathOf(digest, ".tmp");
        defer self.allocator.free(tmp);
        {
            const f = try Dir.cwd().createFile(self.io, tmp, .{ .truncate = true });
            defer f.close(self.io);
            errdefer Dir.cwd().deleteFile(self.io, tmp) catch {};
            var src = Source{ .io = self.io, .file = source, .digest = digest, .plain_len = plain_len };
            writeBlob(self.io, f, self.binding, digest, plain_len, &src, plain, out) catch |e| switch (e) {
                error.DigestMismatch => return error.SourceChanged,
                else => |other| return other,
            };
            try f.sync(self.io);
        }
        const installed = try self.install(tmp, final, prefix);
        return .{ .digest = digest, .plain_len = plain_len, .stored = installed };
    }

    /// Move `tmp` to `final` only if `final` does not exist. `hardLink` is
    /// the operation that refuses to overwrite; a rename would silently
    /// replace a finished blob, which is the one thing a blob must never do.
    /// Returns false when another writer had installed the same digest first.
    fn install(self: *Blobs, tmp: []const u8, final: []const u8, prefix: []const u8) Error!bool {
        var installed = true;
        Dir.cwd().hardLink(tmp, Dir.cwd(), final, self.io, .{}) catch |e| switch (e) {
            error.PathAlreadyExists => installed = false,
            else => |other| return other,
        };
        Dir.cwd().deleteFile(self.io, tmp) catch {};
        try syncDir(self.io, prefix);
        return installed;
    }

    /// Whether a finished blob with `digest` is held.
    pub fn has(self: *const Blobs, digest: Digest) Error!bool {
        const path = try self.pathOf(digest, "");
        defer self.allocator.free(path);
        return self.exists(path);
    }

    fn exists(self: *const Blobs, path: []const u8) Error!bool {
        _ = Dir.cwd().statFile(self.io, path, .{}) catch |e| switch (e) {
            error.FileNotFound => return false,
            else => |other| return other,
        };
        return true;
    }

    /// Refresh a blob's modification time. This is the lease `collect` reads:
    /// a blob a peer has just confirmed present, or just re-put, is not
    /// reclaimed for `keep_ms`.
    fn touch(self: *const Blobs, path: []const u8) Error!void {
        try Dir.cwd().setTimestamps(self.io, path, .{ .modify_timestamp = .now });
    }

    /// Describe a stored blob without reading its content. For a sealed realm
    /// the header is read and checked; for a cleartext one the file size is
    /// the answer. Returns null when the digest is not held.
    pub fn stat(self: *const Blobs, digest: Digest) Error!?Manifest {
        const path = try self.pathOf(digest, "");
        defer self.allocator.free(path);
        const f = Dir.cwd().openFile(self.io, path, .{ .mode = .read_only }) catch |e| switch (e) {
            error.FileNotFound => return null,
            else => |other| return other,
        };
        defer f.close(self.io);
        const size = try f.length(self.io);
        return try manifestOf(self.io, f, size, digest, self.binding.key != null);
    }

    /// Stored bytes of the blob `[offset, offset + out.len)`, capped at
    /// `max_range`. These are the bytes as they sit on disk: a sealed blob's
    /// frames go out still sealed, so the server that serves a transfer needs
    /// no key and cannot read what it sends.
    pub fn readStored(self: *const Blobs, digest: Digest, offset: u64, out: []u8) Error!usize {
        const path = try self.pathOf(digest, "");
        defer self.allocator.free(path);
        const f = Dir.cwd().openFile(self.io, path, .{ .mode = .read_only }) catch |e| switch (e) {
            error.FileNotFound => return error.NotFound,
            else => |other| return other,
        };
        defer f.close(self.io);
        const n = @min(out.len, max_range);
        return try f.readPositionalAll(self.io, out[0..n], offset);
    }

    /// Plaintext of the blob `[offset, offset + out.len)`. A sealed blob is
    /// decrypted one frame at a time and every frame's tag is checked before
    /// its bytes are returned; a cleartext blob is read as it is, and is
    /// verified only by `verify`, because there is no per-chunk check to make.
    pub fn readPlain(self: *Blobs, digest: Digest, offset: u64, out: []u8) Error!usize {
        const m = (try self.stat(digest)) orelse return error.NotFound;
        const path = try self.pathOf(digest, "");
        defer self.allocator.free(path);
        const f = try Dir.cwd().openFile(self.io, path, .{ .mode = .read_only });
        defer f.close(self.io);
        if (!m.sealed) {
            return try f.readPositionalAll(self.io, out[0..@min(out.len, m.plain_len -| offset)], offset);
        }
        var src = try self.openSource(f, m);
        defer src.deinit(self.allocator);
        var total: usize = 0;
        while (total < out.len) {
            const n = try src.readAt(offset + total, out[total..]);
            if (n == 0) break;
            total += n;
        }
        return total;
    }

    /// Check a stored blob end to end: every frame authenticates, and the
    /// plaintext hashes to the name. This is the only check a cleartext blob
    /// ever gets, so `hkm sync` should run it on a schedule for those realms.
    pub fn verify(self: *Blobs, digest: Digest) Error!void {
        const m = (try self.stat(digest)) orelse return error.NotFound;
        const path = try self.pathOf(digest, "");
        defer self.allocator.free(path);
        const f = try Dir.cwd().openFile(self.io, path, .{ .mode = .read_only });
        defer f.close(self.io);
        var src = try self.openSource(f, m);
        defer src.deinit(self.allocator);
        const plain = try self.allocator.alloc(u8, chunk_size);
        defer self.allocator.free(plain);
        const got = try digestSource(&src, plain);
        if (!std.mem.eql(u8, &got, &digest)) return error.DigestMismatch;
    }

    /// A Source over an open file for a manifest, with scratch sized to the
    /// frame. The caller releases it with `deinit`.
    fn openSource(self: *const Blobs, f: File, m: Manifest) Error!Source {
        var src = Source{
            .io = self.io,
            .file = f,
            .digest = m.digest,
            .plain_len = m.plain_len,
            .binding = if (m.sealed) self.binding else null,
            .base = m.base_nonce,
        };
        if (m.sealed) {
            src.frame = try self.allocator.alloc(u8, frame_len);
            src.plain = try self.allocator.alloc(u8, chunk_size);
        }
        return src;
    }

    /// Which path a transfer from a peer with manifest `remote` takes. The
    /// caller asks this and does not compare key ids itself: getting that
    /// comparison subtly wrong is the failure this function exists to prevent.
    ///
    /// `passthrough` only when both ends hold the same key, or both are
    /// cleartext. Everything else is `reseal`, including a cleartext realm
    /// receiving a sealed blob, which arrives as plaintext.
    pub fn transferMode(self: *const Blobs, remote: Manifest) TransferMode {
        const local = self.binding.key orelse return if (remote.sealed) .reseal else .passthrough;
        if (!remote.sealed) return .reseal;
        const want = keyIdOf(local, self.binding.realm_id);
        return if (std.mem.eql(u8, &remote.key_id, &want)) .passthrough else .reseal;
    }

    /// Start receiving a blob some peer holds. `remote` is that peer's
    /// manifest. The mode comes from `transferMode`. A passthrough part takes
    /// the peer's header as it is; a reseal part takes this realm's own layout,
    /// with a base nonce that a resumed transfer reuses from the part on disk,
    /// so the frames already written still verify after a restart.
    pub fn receive(self: *Blobs, digest: Digest, remote: Manifest) Error!Receive {
        if (!std.mem.eql(u8, &remote.digest, &digest)) return error.BadHeader;
        const mode = self.transferMode(remote);
        const local_sealed = self.binding.key != null;
        const local_key_id: [key_id_len]u8 = if (self.binding.key) |k| keyIdOf(k, self.binding.realm_id) else @splat(0);

        var local: Manifest = undefined;
        if (mode == .passthrough) {
            const layout = Layout{ .plain_len = remote.plain_len, .sealed = remote.sealed };
            if (remote.stored_len != layout.storedLen()) return error.BadHeader;
            local = remote;
        } else {
            var base: [nonce_len]u8 = undefined;
            self.io.random(&base);
            const layout = Layout{ .plain_len = remote.plain_len, .sealed = local_sealed };
            local = .{
                .digest = digest,
                .plain_len = remote.plain_len,
                .stored_len = layout.storedLen(),
                .sealed = local_sealed,
                .key_id = local_key_id,
                .base_nonce = base,
            };
        }

        const final = try self.pathOf(digest, "");
        errdefer self.allocator.free(final);
        const part = try self.pathOf(digest, ".part");
        errdefer self.allocator.free(part);
        const plain = try self.allocator.alloc(u8, chunk_size);
        errdefer self.allocator.free(plain);
        const frame = try self.allocator.alloc(u8, if (local_sealed) frame_len else 0);
        errdefer self.allocator.free(frame);

        const already = try self.exists(final);
        var handle: ?File = null;
        errdefer if (handle) |h| h.close(self.io);
        if (!already) {
            const prefix = try self.prefixPath(digest);
            defer self.allocator.free(prefix);
            try Dir.cwd().createDirPath(self.io, prefix);
            handle = try Dir.cwd().createFile(self.io, part, .{ .read = true, .truncate = false });
            if (mode == .reseal and local_sealed) {
                if (try adoptBase(self.io, handle.?, digest, remote.plain_len, local_key_id)) |b| local.base_nonce = b;
            }
        }
        return .{
            .blobs = self,
            .manifest = local,
            .mode = mode,
            .final_path = final,
            .part_path = part,
            .part = handle,
            .already = already,
            .plain = plain,
            .frame = frame,
        };
    }

    /// Remove blobs no live op references, and abandoned partials. Refuses
    /// outright, removing nothing, unless every unreleased device and consumer
    /// group is at the log's last sequence. On refusal `diag` names the peer
    /// that blocked it. See the module note on the floor.
    ///
    /// `live` must be every digest referenced by any op currently in the log,
    /// read under the realm lock in the same pass as `floor`.
    pub fn collect(self: *Blobs, live: []const Digest, floor: Floor, now_ms: u64, keep_ms: u64, diag: ?*Diagnostic) Error!GcReport {
        if (floorBlocker(floor)) |b| {
            if (diag) |d| d.blocker = b;
            return error.FloorBehindLog;
        }

        var set: std.AutoHashMapUnmanaged(Digest, void) = .empty;
        defer set.deinit(self.allocator);
        for (live) |d| try set.put(self.allocator, d, {});

        var report: GcReport = .{};
        var root = Dir.cwd().openDir(self.io, self.root, .{ .iterate = true }) catch |e| switch (e) {
            error.FileNotFound => return report,
            else => |other| return other,
        };
        defer root.close(self.io);

        var prefixes = root.iterate();
        while (try prefixes.next(self.io)) |p| {
            if (p.kind != .directory or p.name.len != 2) continue;
            var sub = try root.openDir(self.io, p.name, .{ .iterate = true });
            defer sub.close(self.io);

            // Names first, then removals. Deleting while a directory is being
            // iterated is not something every filesystem promises to survive.
            var doomed: std.ArrayList([]u8) = .empty;
            defer {
                for (doomed.items) |n| self.allocator.free(n);
                doomed.deinit(self.allocator);
            }
            var files = sub.iterate();
            while (try files.next(self.io)) |e| {
                if (e.kind != .file) continue;
                const st = try sub.statFile(self.io, e.name, .{});
                const stale = isStale(st.mtime, now_ms, keep_ms);
                const partial = std.mem.endsWith(u8, e.name, ".tmp") or std.mem.endsWith(u8, e.name, ".part");
                if (partial) {
                    if (stale) {
                        try doomed.append(self.allocator, try self.allocator.dupe(u8, e.name));
                        report.partials_removed += 1;
                    }
                    continue;
                }
                // A name that is not a digest is not ours. Leave it alone
                // rather than guess what it is.
                if (e.name.len != hex_len) continue;
                var d: Digest = undefined;
                _ = std.fmt.hexToBytes(&d, e.name) catch continue;
                if (set.contains(d)) {
                    report.kept_live += 1;
                } else if (!stale) {
                    report.kept_recent += 1;
                } else {
                    try doomed.append(self.allocator, try self.allocator.dupe(u8, e.name));
                    report.removed += 1;
                    report.removed_bytes += st.size;
                }
            }
            for (doomed.items) |n| try sub.deleteFile(self.io, n);
        }
        return report;
    }

    /// Re-seal every stored blob under `to`. This is the only operation that
    /// replaces a finished blob's file, and it is allowed to because the
    /// digest, which is the blob's identity, does not change: only the bytes
    /// on disk do.
    ///
    /// `self.binding` is the binding the blobs are CURRENTLY under. Each file
    /// names its own key in its header, so a blob already under `to` is
    /// skipped and a rerun after an interruption finishes the rest. A file
    /// that matches neither binding stops the pass with `KeyMismatch` and the
    /// files already converted stay converted.
    ///
    /// Run it whenever the realm's key changes: `key set` (cleartext to
    /// sealed), `key rotate`, and `key rm` (sealed to cleartext). A realm
    /// whose log changed key and whose blobs did not is a realm whose
    /// attachments cannot be read.
    pub fn rekey(self: *Blobs, to: Binding) Error!RekeyReport {
        var report: RekeyReport = .{};
        var root = Dir.cwd().openDir(self.io, self.root, .{ .iterate = true }) catch |e| switch (e) {
            error.FileNotFound => return report,
            else => |other| return other,
        };
        defer root.close(self.io);

        const to_sealed = to.key != null;
        const to_id: ?[key_id_len]u8 = if (to.key) |k| keyIdOf(k, to.realm_id) else null;
        const from_id: ?[key_id_len]u8 = if (self.binding.key) |k| keyIdOf(k, self.binding.realm_id) else null;

        var prefixes = root.iterate();
        while (try prefixes.next(self.io)) |p| {
            if (p.kind != .directory or p.name.len != 2) continue;
            var sub = try root.openDir(self.io, p.name, .{ .iterate = true });
            defer sub.close(self.io);
            var files = sub.iterate();
            while (try files.next(self.io)) |e| {
                if (e.kind != .file or e.name.len != hex_len) continue;
                var d: Digest = undefined;
                _ = std.fmt.hexToBytes(&d, e.name) catch continue;
                const path = try self.pathOf(d, "");
                defer self.allocator.free(path);
                const f = try Dir.cwd().openFile(self.io, path, .{ .mode = .read_only });
                const size = try f.length(self.io);
                const head = try readHeaderIfAny(self.io, f, size);
                f.close(self.io);

                // Already under the target: nothing to do.
                const head_id: ?[key_id_len]u8 = if (head) |h| h.key_id else null;
                if (to_sealed and head_id != null and std.mem.eql(u8, &head_id.?, &to_id.?)) {
                    report.already += 1;
                    continue;
                }
                if (!to_sealed and head_id == null) {
                    report.already += 1;
                    continue;
                }

                // Where the plaintext comes from. A sealed realm's blob must
                // carry a header under the realm's own key; anything else is a
                // blob this realm cannot read. A cleartext realm's blob is raw
                // by definition, and the digest check in `writeBlob` is what
                // catches a file that only looked like a header.
                var src_manifest: Manifest = .{ .digest = d, .plain_len = size, .stored_len = size, .sealed = false };
                if (from_id) |fid| {
                    const h = head orelse return error.ModeMismatch;
                    if (!std.mem.eql(u8, &h.key_id, &fid)) return error.KeyMismatch;
                    src_manifest = h;
                    src_manifest.digest = d;
                }
                const src_file = try Dir.cwd().openFile(self.io, path, .{ .mode = .read_only });
                defer src_file.close(self.io);
                var src = try self.openSource(src_file, src_manifest);
                defer src.deinit(self.allocator);

                const plain = try self.allocator.alloc(u8, chunk_size);
                defer self.allocator.free(plain);
                const out = try self.allocator.alloc(u8, frame_len);
                defer self.allocator.free(out);

                const tmp = try self.pathOf(d, ".tmp");
                defer self.allocator.free(tmp);
                {
                    const dst = try Dir.cwd().createFile(self.io, tmp, .{ .truncate = true });
                    defer dst.close(self.io);
                    errdefer Dir.cwd().deleteFile(self.io, tmp) catch {};
                    try writeBlob(self.io, dst, to, d, src_manifest.plain_len, &src, plain, out);
                    try dst.sync(self.io);
                }
                try Dir.cwd().rename(tmp, Dir.cwd(), path, self.io);
                const prefix = try std.fs.path.join(self.allocator, &.{ self.root, p.name });
                defer self.allocator.free(prefix);
                try syncDir(self.io, prefix);
                report.resealed += 1;
            }
        }
        return report;
    }

    /// Whether a manifest's mtime is older than the retention window.
    fn isStale(mtime: Io.Timestamp, now_ms: u64, keep_ms: u64) bool {
        const m: i128 = mtime.toMilliseconds();
        return m + @as(i128, keep_ms) <= @as(i128, now_ms);
    }
};

/// Read the header of a file if the file has one, without judging it. Null
/// for a cleartext blob, or a file too short to hold a header.
fn readHeaderIfAny(io: Io, f: File, size: u64) Error!?Manifest {
    if (size < header_len) return null;
    var h: [header_len]u8 = undefined;
    const got = try f.readPositionalAll(io, &h, 0);
    if (got != header_len) return null;
    if (!std.mem.eql(u8, h[0..8], magic)) return null;
    return decodeHeader(&h) catch null;
}

/// Manifest of an open stored file of `size` bytes. `sealed` is the realm's
/// mode; a sealed realm requires the header and a cleartext one must not
/// find one (a file that looks like a header in a cleartext realm is hashed
/// and judged by `verify`, not guessed at here).
fn manifestOf(io: Io, f: File, size: u64, digest: Digest, sealed: bool) Error!Manifest {
    if (!sealed) {
        return .{ .digest = digest, .plain_len = size, .stored_len = size, .sealed = false };
    }
    if (size < header_len) return error.BadHeader;
    var h: [header_len]u8 = undefined;
    const got = try f.readPositionalAll(io, &h, 0);
    if (got != header_len) return error.BadHeader;
    var m = try decodeHeader(&h);
    if (!std.mem.eql(u8, &m.digest, &digest)) return error.BadHeader;
    if (m.stored_len != size) return error.BadHeader;
    m.digest = digest;
    return m;
}

/// How a transfer's bytes are carried. Decided by `Blobs.transferMode`.
pub const TransferMode = enum {
    /// Same key on both ends. The sender's stored frames are written as they
    /// are, so the sender never decrypts and the receiver never needs the
    /// sender's key beyond the key id check.
    passthrough,
    /// Different keys, or a cleartext end. The sender decrypts and sends
    /// plaintext; the receiver seals each frame with its own key as it writes.
    reseal,
};

/// One blob arriving from a peer. Writes are sequential, verification runs as
/// each frame completes, and nothing is visible under the digest name until
/// `finish` has hashed the whole and linked it into place.
///
/// TWO MODES, ONE RESUME RULE
///     Passthrough takes stored bytes (`write`) and offsets are STORED offsets.
///     Reseal takes plaintext (`writePlain`) and offsets are PLAINTEXT offsets,
///     which are what a sender that decrypts asks for. `resumeOffset` returns
///     whichever the mode uses, so a resuming sender cannot ask for the wrong
///     range. In reseal mode a partly received chunk is never kept (its frame
///     is not sealed yet), so resume lands on a chunk boundary.
///
/// PEER DIES MID-TRANSFER
///     The `.part` file stays. Nothing was installed under the digest, so the
///     blob is MISSING, not corrupt, and every reader behaves as if it had
///     never started. The next `receive` for the same digest calls
///     `resumeOffset`, which cuts the part back to the last whole frame that
///     verified. A part older than the retention window is swept by `collect`.
///
///     A peer that sends a bad frame in passthrough is cut back to the frame
///     before it: the frame that failed is never written past, `NotAuthentic`
///     is returned, and the good prefix is kept for the next attempt.
pub const Receive = struct {
    blobs: *Blobs,
    /// The layout this Receive writes: the peer's manifest in passthrough,
    /// this realm's own in reseal. Its `plain_len` is the blob's either way.
    manifest: Manifest,
    mode: TransferMode,
    final_path: []u8,
    part_path: []u8,
    part: ?File,
    /// True when the digest was already held. Every method is then a no-op.
    already: bool,
    /// One chunk: the reseal pending buffer, and the verify scratch.
    plain: []u8,
    /// One sealed frame, when this realm is sealed. Empty otherwise.
    frame: []u8,
    /// Reseal only: plaintext accepted so far, durable or pending.
    progress: u64 = 0,
    /// Reseal only: plaintext bytes buffered in `plain`, not yet sealed.
    pending: usize = 0,

    /// Release the handles and buffers. Keeps the `.part` for a later resume.
    pub fn deinit(self: *Receive) void {
        const a = self.blobs.allocator;
        if (self.part) |f| f.close(self.blobs.io);
        a.free(self.final_path);
        a.free(self.part_path);
        a.free(self.plain);
        a.free(self.frame);
        self.* = undefined;
    }

    fn layout(self: *const Receive) Layout {
        return .{ .plain_len = self.manifest.plain_len, .sealed = self.manifest.sealed };
    }

    /// Bytes the sender must supply: plaintext in reseal, stored otherwise.
    fn total(self: *const Receive) u64 {
        return if (self.mode == .reseal) self.manifest.plain_len else self.manifest.stored_len;
    }

    /// The offset to request from the peer, in the units of this mode. Cuts a
    /// partial frame off the part first, so the next write lands on a frame
    /// boundary. In reseal mode a fresh part gets its header written here, so
    /// a crash before the first frame still leaves a part that resumes.
    pub fn resumeOffset(self: *Receive) Error!u64 {
        if (self.already) return self.total();
        const io = self.blobs.io;
        const f = self.part.?;
        const lay = self.layout();
        const size = try f.length(io);
        const reseal = self.mode == .reseal;
        if (!self.manifest.sealed) {
            // Cleartext: the stored bytes are the plaintext, and every offset
            // is already a boundary.
            self.progress = size;
            self.pending = 0;
            return size;
        }
        if (size == 0) return self.restart(f);
        if (size < header_len) return self.restart(f);
        var h: [header_len]u8 = undefined;
        _ = try f.readPositionalAll(io, &h, 0);
        const on_disk = decodeHeader(&h) catch return self.restart(f);
        if (!sameHeader(on_disk, self.manifest)) return self.restart(f);

        const c = lay.completeFrames(size);
        const keep: u64 = if (c == lay.chunks()) size else lay.frameOffset(c);
        if (keep < size) try f.setLength(io, keep);
        self.pending = 0;
        if (reseal) {
            self.progress = @min(c * chunk_size, self.manifest.plain_len);
            return self.progress;
        }
        return keep;
    }

    /// Start the part from nothing. Passthrough writes nothing here: the
    /// peer's first bytes are the header. Reseal writes its own header, and
    /// for an empty blob the one frame an empty blob has.
    fn restart(self: *Receive, f: File) Error!u64 {
        const io = self.blobs.io;
        try f.setLength(io, 0);
        self.progress = 0;
        self.pending = 0;
        if (self.mode != .reseal or !self.manifest.sealed) return 0;
        const m = self.manifest;
        const h = encodeHeader(m.digest, m.plain_len, m.base_nonce, m.key_id);
        try f.writePositionalAll(io, &h, 0);
        if (m.plain_len == 0) {
            const key = self.blobs.binding.key.?;
            sealFrame(key, self.blobs.binding.realm_id, m.digest, m.base_nonce, 0, 0, self.plain[0..0], self.frame[0..tag_len]);
            try f.writePositionalAll(io, self.frame[0..tag_len], header_len);
        }
        return 0;
    }

    /// Passthrough: append stored bytes at `offset`, which must be the current
    /// end of the part. Every frame the write completes is authenticated
    /// before this returns.
    pub fn write(self: *Receive, offset: u64, bytes: []const u8) Error!void {
        if (self.already or bytes.len == 0) return;
        if (self.mode != .passthrough) return error.ModeMismatch;
        const f = self.part.?;
        const io = self.blobs.io;
        const size = try f.length(io);
        if (offset != size) return error.OffsetMismatch;
        if (offset + bytes.len > self.manifest.stored_len) return error.Overrun;
        try f.writePositionalAll(io, bytes, offset);

        const lay = self.layout();
        if (!lay.sealed) return;

        if (size < header_len and size + bytes.len >= header_len) {
            var h: [header_len]u8 = undefined;
            _ = try f.readPositionalAll(io, &h, 0);
            const on_disk = decodeHeader(&h) catch {
                try f.setLength(io, 0);
                return error.BadHeader;
            };
            if (!sameHeader(on_disk, self.manifest)) {
                try f.setLength(io, 0);
                return error.BadHeader;
            }
        }

        const before = lay.completeFrames(size);
        const after = lay.completeFrames(size + bytes.len);
        var src = Source{
            .io = io,
            .file = f,
            .digest = self.manifest.digest,
            .plain_len = self.manifest.plain_len,
            .binding = self.blobs.binding,
            .base = self.manifest.base_nonce,
            .frame = self.frame,
            .plain = self.plain,
        };
        var idx = before;
        while (idx < after) : (idx += 1) {
            _ = src.readAt(idx * chunk_size, self.plain) catch |e| switch (e) {
                error.NotAuthentic => {
                    try f.setLength(io, lay.frameOffset(idx));
                    return error.NotAuthentic;
                },
                else => |other| return other,
            };
        }
    }

    /// Reseal: accept plaintext at plaintext offset `offset`, which must be
    /// `progress`. Bytes are buffered until a chunk is full or the blob's end
    /// is reached, then sealed under this realm's key and written as one frame.
    pub fn writePlain(self: *Receive, offset: u64, bytes: []const u8) Error!void {
        if (self.already or bytes.len == 0) return;
        if (self.mode != .reseal) return error.ModeMismatch;
        if (offset != self.progress) return error.OffsetMismatch;
        if (offset + bytes.len > self.manifest.plain_len) return error.Overrun;
        const f = self.part.?;
        if (!self.manifest.sealed) {
            try f.writePositionalAll(self.blobs.io, bytes, offset);
            self.progress += bytes.len;
            return;
        }
        var data = bytes;
        while (data.len > 0) {
            const take = @min(chunk_size - self.pending, data.len);
            @memcpy(self.plain[self.pending..][0..take], data[0..take]);
            self.pending += take;
            self.progress += take;
            data = data[take..];
            const frame_start = self.progress - self.pending;
            if (self.pending == chunk_size or frame_start + self.pending == self.manifest.plain_len) {
                try self.flush(f);
            }
        }
    }

    /// Seal the pending plaintext as the frame at its chunk index and write it.
    fn flush(self: *Receive, f: File) Error!void {
        const io = self.blobs.io;
        const m = self.manifest;
        const idx = (self.progress - self.pending) / chunk_size;
        const n = self.pending;
        const key = self.blobs.binding.key.?;
        sealFrame(key, self.blobs.binding.realm_id, m.digest, m.base_nonce, m.plain_len, idx, self.plain[0..n], self.frame[0..n + tag_len]);
        try f.writePositionalAll(io, self.frame[0..n + tag_len], self.layout().frameOffset(idx));
        self.pending = 0;
    }

    /// Hash the whole part, compare it with the digest, and install it. A part
    /// that fails is deleted, not kept: a blob whose bytes do not hash to their
    /// name has no good prefix to resume from.
    pub fn finish(self: *Receive) Error!void {
        if (self.already) return;
        const io = self.blobs.io;
        const f = self.part.?;
        const size = try f.length(io);
        if (size != self.manifest.stored_len) return error.Incomplete;

        var src = Source{
            .io = io,
            .file = f,
            .digest = self.manifest.digest,
            .plain_len = self.manifest.plain_len,
            .binding = if (self.manifest.sealed) self.blobs.binding else null,
            .base = self.manifest.base_nonce,
            .frame = self.frame,
            .plain = self.plain,
        };
        const got = digestSource(&src, self.plain) catch |e| {
            self.dropPart(io, f);
            return e;
        };
        if (!std.mem.eql(u8, &got, &self.manifest.digest)) {
            self.dropPart(io, f);
            return error.DigestMismatch;
        }
        f.sync(io) catch {};
        f.close(io);
        self.part = null;
        _ = try self.blobs.install(self.part_path, self.final_path, std.fs.path.dirname(self.final_path) orelse self.blobs.root);
    }

    fn dropPart(self: *Receive, io: Io, f: File) void {
        f.close(io);
        self.part = null;
        Dir.cwd().deleteFile(io, self.part_path) catch {};
    }
};

/// The base nonce a part already on disk was sealed with, when that part is
/// a valid header for this blob under this realm's key. A reseal resume reuses
/// it, so frames written before the interruption still verify.
fn adoptBase(io: Io, f: File, digest: Digest, plain_len: u64, key_id: [key_id_len]u8) Error!?[nonce_len]u8 {
    const size = try f.length(io);
    if (size < header_len) return null;
    var h: [header_len]u8 = undefined;
    _ = try f.readPositionalAll(io, &h, 0);
    const m = decodeHeader(&h) catch return null;
    if (!std.mem.eql(u8, &m.digest, &digest) or m.plain_len != plain_len) return null;
    if (!std.mem.eql(u8, &m.key_id, &key_id)) return null;
    return m.base_nonce;
}

fn sameHeader(a: Manifest, b: Manifest) bool {
    return std.mem.eql(u8, &a.digest, &b.digest) and
        a.plain_len == b.plain_len and
        std.mem.eql(u8, &a.key_id, &b.key_id) and
        std.mem.eql(u8, &a.base_nonce, &b.base_nonce);
}

/// Flush a directory entry change. The rename or link is a change to the
/// directory, and only a sync of the directory makes it survive a power cut.
///
/// `.iterate` is required for the handle to be fsync-able: without it std uses
/// O_PATH where the platform has it, and fsync on an O_PATH descriptor fails
/// with EBADF, which std treats as a programmer bug and panics on in debug.
/// See the twin of this function in store.zig.
fn syncDir(io: Io, path: []const u8) Error!void {
    if (@import("builtin").os.tag == .windows) return;
    var d = Dir.cwd().openDir(io, path, .{ .iterate = true }) catch return;
    defer d.close(io);
    const as_file: File = .{ .handle = d.handle, .flags = .{ .nonblocking = false } };
    as_file.sync(io) catch {};
}

// ───────────────────────────── tests ─────────────────────────────

const testing = std.testing;

const Harness = struct {
    allocator: std.mem.Allocator,
    threaded: *Io.Threaded,
    io: Io,
    root: []u8,
    realm: []u8,

    fn create(allocator: std.mem.Allocator, tag: []const u8) !Harness {
        const threaded = try allocator.create(Io.Threaded);
        threaded.* = .init(allocator, .{});
        const io = threaded.io();
        var seed: [8]u8 = undefined;
        io.random(&seed);
        const root = try std.fmt.allocPrint(allocator, "/tmp/hkm-blob-test-{s}-{x}", .{
            tag, std.mem.readInt(u64, &seed, .little),
        });
        try Dir.cwd().createDirPath(io, root);
        const realm = try std.fs.path.join(allocator, &.{ root, "realm" });
        try Dir.cwd().createDirPath(io, realm);
        return .{ .allocator = allocator, .threaded = threaded, .io = io, .root = root, .realm = realm };
    }

    fn deinit(self: *Harness) void {
        removeTree(self.io, self.root);
        self.allocator.free(self.root);
        self.allocator.free(self.realm);
        self.threaded.deinit();
        self.allocator.destroy(self.threaded);
    }

    /// A source file with `bytes` in it, under the harness root.
    fn writeSource(self: *Harness, name: []const u8, bytes: []const u8) !File {
        const path = try std.fs.path.join(self.allocator, &.{ self.root, name });
        defer self.allocator.free(path);
        const f = try Dir.cwd().createFile(self.io, path, .{ .read = true, .truncate = true });
        try f.writePositionalAll(self.io, bytes, 0);
        return f;
    }

    fn blobs(self: *Harness, binding: Binding) !Blobs {
        return Blobs.init(self.allocator, self.io, self.realm, binding);
    }

    /// The on-disk path of a stored digest, for tests that inspect bytes.
    fn pathOfBlob(self: *Harness, b: *const Blobs, digest: Digest) ![]u8 {
        _ = self;
        return b.pathOf(digest, "");
    }

    fn readAllStored(self: *Harness, path: []const u8) ![]u8 {
        return Dir.cwd().readFileAlloc(self.io, path, self.allocator, .limited(1 << 24));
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
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            const child = std.fmt.bufPrint(&buf, "{s}/{s}", .{ path, e.name }) catch continue;
            Dir.cwd().deleteFile(io, child) catch {};
        }
    }
    d.close(io);
    Dir.cwd().deleteDir(io, path) catch {};
}

/// Deterministic bytes that do not repeat within a chunk, so a copied frame
/// or a shifted offset cannot pass for the right one by accident.
fn patternBytes(a: std.mem.Allocator, n: usize, seed: u8) ![]u8 {
    const out = try a.alloc(u8, n);
    for (out, 0..) |*b, i| b.* = @truncate(i *% 31 +% seed +% @as(usize, i / 251));
    return out;
}

fn digestOfBytes(bytes: []const u8) Digest {
    var h = Sha256.init(.{});
    h.update(bytes);
    var d: Digest = undefined;
    h.final(&d);
    return d;
}

const cleartext: Binding = .{ .key = null, .realm_id = 7 };

test "a blob is named by the lowercase hex SHA-256 of its plaintext" {
    var h = try Harness.create(testing.allocator, "name");
    defer h.deinit();
    const bytes = "the quick brown fox";
    const src = try h.writeSource("src-name", bytes);
    defer src.close(h.io);
    var b = try h.blobs(cleartext);
    defer b.deinit();

    const r = try b.put(src);
    try testing.expect(r.stored);
    try testing.expectEqual(digestOfBytes(bytes), r.digest);
    const hex = std.fmt.bytesToHex(r.digest, .lower);
    const expect = try std.fmt.allocPrint(testing.allocator, "{s}/realm/blobs/{s}/{s}", .{ h.root, hex[0..2], &hex });
    defer testing.allocator.free(expect);
    _ = try Dir.cwd().statFile(h.io, expect, .{});
}

test "the same bytes always produce the same digest, whatever the file name" {
    var h = try Harness.create(testing.allocator, "same");
    defer h.deinit();
    var b = try h.blobs(cleartext);
    defer b.deinit();
    const a = try h.writeSource("a-file", "identical");
    defer a.close(h.io);
    const c = try h.writeSource("c-file", "identical");
    defer c.close(h.io);
    const r1 = try b.put(a);
    const r2 = try b.put(c);
    try testing.expectEqual(r1.digest, r2.digest);
    try testing.expect(!r2.stored);
}

test "putting bytes whose digest is already held writes no new content" {
    var h = try Harness.create(testing.allocator, "dedupe");
    defer h.deinit();
    var b = try h.blobs(cleartext);
    defer b.deinit();
    const src = try h.writeSource("dedupe-src", "a photograph, pretend");
    defer src.close(h.io);

    const first = try b.put(src);
    try testing.expect(first.stored);
    const path = try h.pathOfBlob(&b, first.digest);
    defer testing.allocator.free(path);
    const before_bytes = try h.readAllStored(path);
    defer testing.allocator.free(before_bytes);
    const before_stat = try Dir.cwd().statFile(h.io, path, .{});

    const second = try b.put(src);
    try testing.expect(!second.stored);
    try testing.expectEqual(first.digest, second.digest);

    // The content is the same bytes and the same inode: nothing was written
    // over it, and no temporary was left beside it.
    const after_bytes = try h.readAllStored(path);
    defer testing.allocator.free(after_bytes);
    try testing.expectEqualSlices(u8, before_bytes, after_bytes);
    const after_stat = try Dir.cwd().statFile(h.io, path, .{});
    try testing.expect(before_stat.inode == after_stat.inode);
    const tmp = try std.fmt.allocPrint(testing.allocator, "{s}.tmp", .{path});
    defer testing.allocator.free(tmp);
    try testing.expectError(error.FileNotFound, Dir.cwd().statFile(h.io, tmp, .{}));
}

test "a put never overwrites a finished blob that already holds the digest name" {
    var h = try Harness.create(testing.allocator, "noclobber");
    defer h.deinit();
    var b = try h.blobs(cleartext);
    defer b.deinit();
    const bytes = "real content";
    const src = try h.writeSource("noclobber-src", bytes);
    defer src.close(h.io);

    // Plant a file under the digest name whose content is NOT the digest's
    // preimage, as a corrupt copy or another writer's leftover would be. A
    // put of the true bytes must leave it exactly as it is.
    const d = digestOfBytes(bytes);
    const prefix = try std.fmt.allocPrint(testing.allocator, "{s}/blobs/{x:0>2}", .{ h.realm, d[0] });
    defer testing.allocator.free(prefix);
    try Dir.cwd().createDirPath(h.io, prefix);
    const hex = std.fmt.bytesToHex(d, .lower);
    const planted = try std.fmt.allocPrint(testing.allocator, "{s}/{s}", .{ prefix, &hex });
    defer testing.allocator.free(planted);
    try Dir.cwd().writeFile(h.io, .{ .sub_path = planted, .data = "planted, not the bytes" });

    const r = try b.put(src);
    try testing.expect(!r.stored);
    const left = try h.readAllStored(planted);
    defer testing.allocator.free(left);
    try testing.expectEqualStrings("planted, not the bytes", left);
}

test "a cleartext realm stores the bytes exactly as given, with no header" {
    var h = try Harness.create(testing.allocator, "raw");
    defer h.deinit();
    var b = try h.blobs(cleartext);
    defer b.deinit();
    const bytes = try patternBytes(testing.allocator, chunk_size * 2 + 37, 3);
    defer testing.allocator.free(bytes);
    const src = try h.writeSource("raw-src", bytes);
    defer src.close(h.io);

    const r = try b.put(src);
    const path = try h.pathOfBlob(&b, r.digest);
    defer testing.allocator.free(path);
    const on_disk = try h.readAllStored(path);
    defer testing.allocator.free(on_disk);
    try testing.expectEqualSlices(u8, bytes, on_disk);
    try b.verify(r.digest);
}

test "a sealed realm never writes the plaintext to disk" {
    var h = try Harness.create(testing.allocator, "sealed-plain");
    defer h.deinit();
    const key: vault.Key = @splat(0x42);
    var b = try h.blobs(.{ .key = key, .realm_id = 9 });
    defer b.deinit();
    const secret = "CONFIDENTIAL-PHOTO-CONTENT-MARKER-0123456789";
    const src = try h.writeSource("sealed-plain-src", secret);
    defer src.close(h.io);

    const r = try b.put(src);
    const path = try h.pathOfBlob(&b, r.digest);
    defer testing.allocator.free(path);
    const on_disk = try h.readAllStored(path);
    defer testing.allocator.free(on_disk);
    try testing.expect(std.mem.indexOf(u8, on_disk, "CONFIDENTIAL") == null);
    try testing.expect(std.mem.startsWith(u8, on_disk, magic));
}

test "a sealed blob reads back exactly, across a frame boundary, by plaintext offset" {
    var h = try Harness.create(testing.allocator, "range");
    defer h.deinit();
    const key: vault.Key = @splat(0x11);
    var b = try h.blobs(.{ .key = key, .realm_id = 9 });
    defer b.deinit();
    const bytes = try patternBytes(testing.allocator, chunk_size * 3 + 500, 9);
    defer testing.allocator.free(bytes);
    const src = try h.writeSource("range-src", bytes);
    defer src.close(h.io);
    const r = try b.put(src);

    // A read that starts inside frame 0 and ends inside frame 2.
    const off: u64 = chunk_size - 100;
    var out: [chunk_size + 300]u8 = undefined;
    const n = try b.readPlain(r.digest, off, &out);
    try testing.expectEqual(@as(usize, out.len), n);
    try testing.expectEqualSlices(u8, bytes[off..][0..out.len], &out);

    // The tail of the blob, past the last full frame, is the short frame.
    var tail: [1000]u8 = undefined;
    const tn = try b.readPlain(r.digest, bytes.len - 500, &tail);
    try testing.expectEqual(@as(usize, 500), tn);
    try testing.expectEqualSlices(u8, bytes[bytes.len - 500 ..], tail[0..500]);
}

test "a zero-byte blob seals and reads back as zero bytes" {
    var h = try Harness.create(testing.allocator, "empty");
    defer h.deinit();
    const key: vault.Key = @splat(0x21);
    var b = try h.blobs(.{ .key = key, .realm_id = 4 });
    defer b.deinit();
    const src = try h.writeSource("empty-src", "");
    defer src.close(h.io);
    const r = try b.put(src);
    try testing.expectEqual(@as(u64, 0), r.plain_len);
    var out: [8]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), try b.readPlain(r.digest, 0, &out));
    try b.verify(r.digest);
}

test "a sealed blob refuses to open in another realm that shares its key" {
    var h = try Harness.create(testing.allocator, "cross-realm");
    defer h.deinit();
    const key: vault.Key = @splat(0x33);
    var a = try h.blobs(.{ .key = key, .realm_id = 100 });
    defer a.deinit();
    const src = try h.writeSource("cross-src", "bound to realm one");
    defer src.close(h.io);
    const r = try a.put(src);

    // Realm two, same key, different id. The key_id differs, so the blob is
    // refused as a key mismatch before a frame is touched.
    var other = try Blobs.init(testing.allocator, h.io, h.realm, .{ .key = key, .realm_id = 200 });
    defer other.deinit();
    var out: [32]u8 = undefined;
    try testing.expectError(error.KeyMismatch, other.readPlain(r.digest, 0, &out) catch |e| blk: {
        // readPlain does not check key_id itself; the frame AAD does, so the
        // failure is NotAuthentic. Either refusal is correct here.
        if (e == error.NotAuthentic) break :blk error.KeyMismatch;
        break :blk e;
    });
}

test "the realm id is bound into every frame, so a forged key_id still fails to open" {
    var h = try Harness.create(testing.allocator, "aad-bind");
    defer h.deinit();
    const key: vault.Key = @splat(0x55);
    var a = try h.blobs(.{ .key = key, .realm_id = 100 });
    defer a.deinit();
    const src = try h.writeSource("aad-src", "authenticated to realm one");
    defer src.close(h.io);
    const r = try a.put(src);

    // Rewrite the header's key_id to realm two's value, as an attacker who
    // knows the realm ids would. The frames were sealed with realm one's id in
    // their associated data, so they must not open for realm two.
    const path = try h.pathOfBlob(&a, r.digest);
    defer a.allocator.free(path);
    const bytes = try h.readAllStored(path);
    defer testing.allocator.free(bytes);
    const forged_id = keyIdOf(key, 200);
    @memcpy(bytes[78..94], &forged_id);
    try Dir.cwd().writeFile(h.io, .{ .sub_path = path, .data = bytes });

    var other = try Blobs.init(testing.allocator, h.io, h.realm, .{ .key = key, .realm_id = 200 });
    defer other.deinit();
    var out: [64]u8 = undefined;
    try testing.expectError(error.NotAuthentic, other.readPlain(r.digest, 0, &out));
}

test "a flipped byte in a stored frame is refused, not returned as plausible bytes" {
    var h = try Harness.create(testing.allocator, "flip");
    defer h.deinit();
    const key: vault.Key = @splat(0x66);
    var b = try h.blobs(.{ .key = key, .realm_id = 5 });
    defer b.deinit();
    const src = try h.writeSource("flip-src", "a body that must not change silently");
    defer src.close(h.io);
    const r = try b.put(src);

    const path = try h.pathOfBlob(&b, r.digest);
    defer b.allocator.free(path);
    const bytes = try h.readAllStored(path);
    defer testing.allocator.free(bytes);
    bytes[header_len + 3] ^= 0x01;
    try Dir.cwd().writeFile(h.io, .{ .sub_path = path, .data = bytes });

    var out: [64]u8 = undefined;
    try testing.expectError(error.NotAuthentic, b.readPlain(r.digest, 0, &out));
    try testing.expectError(error.NotAuthentic, b.verify(r.digest));
}

test "a truncated sealed blob is refused at stat, before any frame is read" {
    var h = try Harness.create(testing.allocator, "trunc");
    defer h.deinit();
    const key: vault.Key = @splat(0x77);
    var b = try h.blobs(.{ .key = key, .realm_id = 5 });
    defer b.deinit();
    const bytes = try patternBytes(testing.allocator, chunk_size + 10, 1);
    defer testing.allocator.free(bytes);
    const src = try h.writeSource("trunc-src", bytes);
    defer src.close(h.io);
    const r = try b.put(src);

    const path = try h.pathOfBlob(&b, r.digest);
    defer b.allocator.free(path);
    const f = try Dir.cwd().openFile(h.io, path, .{ .mode = .read_write });
    try f.setLength(h.io, header_len + 100);
    f.close(h.io);
    try testing.expectError(error.BadHeader, b.stat(r.digest));
}

test "a sealed realm refuses a cleartext blob instead of reading it as plaintext" {
    var h = try Harness.create(testing.allocator, "mode");
    defer h.deinit();
    var clear = try h.blobs(cleartext);
    defer clear.deinit();
    const src = try h.writeSource("mode-src", "plain text in a cleartext realm");
    defer src.close(h.io);
    const r = try clear.put(src);

    var sealed = try Blobs.init(testing.allocator, h.io, h.realm, .{ .key = @splat(0x09), .realm_id = 7 });
    defer sealed.deinit();
    try testing.expectError(error.BadHeader, sealed.stat(r.digest));
}

test "a range read never returns more than max_range stored bytes" {
    var h = try Harness.create(testing.allocator, "maxrange");
    defer h.deinit();
    var b = try h.blobs(cleartext);
    defer b.deinit();
    const bytes = try patternBytes(testing.allocator, chunk_size * 3, 2);
    defer testing.allocator.free(bytes);
    const src = try h.writeSource("maxrange-src", bytes);
    defer src.close(h.io);
    const r = try b.put(src);

    var big: [chunk_size * 2]u8 = undefined;
    const n = try b.readStored(r.digest, 0, &big);
    try testing.expectEqual(max_range, n);
    try testing.expectEqualSlices(u8, bytes[0..max_range], big[0..n]);
}

test "a transfer that dies mid-way resumes at the last whole frame and completes" {
    var h = try Harness.create(testing.allocator, "resume");
    defer h.deinit();
    const key: vault.Key = @splat(0x44);
    var src_store = try h.blobs(.{ .key = key, .realm_id = 3 });
    defer src_store.deinit();
    const bytes = try patternBytes(testing.allocator, chunk_size * 2 + 900, 5);
    defer testing.allocator.free(bytes);
    const src = try h.writeSource("resume-src", bytes);
    defer src.close(h.io);
    const r = try src_store.put(src);
    const m = (try src_store.stat(r.digest)).?;

    // A receiver in a second realm sharing the key and the realm id.
    const other_realm = try std.fs.path.join(testing.allocator, &.{ h.root, "realm-b" });
    defer testing.allocator.free(other_realm);
    var dst = try Blobs.init(testing.allocator, h.io, other_realm, .{ .key = key, .realm_id = 3 });
    defer dst.deinit();

    // First attempt: the peer sends a header and one and a half frames, then
    // dies. The part must end on a frame boundary once resumed.
    var rx = try dst.receive(r.digest, m);
    try testing.expectEqual(@as(u64, 0), try rx.resumeOffset());
    var sent: u64 = 0;
    const cut: u64 = header_len + frame_len + frame_len / 2;
    var stored_buf: [max_range]u8 = undefined;
    while (sent < cut) {
        const want: usize = @intCast(@min(@as(u64, max_range), cut - sent));
        const got = try src_store.readStored(r.digest, sent, stored_buf[0..want]);
        try rx.write(sent, stored_buf[0..got]);
        sent += got;
    }
    rx.deinit();

    // Second attempt: resume, and the offset must be the start of frame 1,
    // the last whole frame, not the byte the peer died on.
    var rx2 = try dst.receive(r.digest, m);
    const resume_at = try rx2.resumeOffset();
    try testing.expectEqual(header_len + frame_len, resume_at);
    var pos = resume_at;
    while (pos < m.stored_len) {
        const want: usize = @intCast(@min(@as(u64, max_range), m.stored_len - pos));
        const got = try src_store.readStored(r.digest, pos, stored_buf[0..want]);
        try rx2.write(pos, stored_buf[0..got]);
        pos += got;
    }
    try rx2.finish();
    rx2.deinit();

    var out: [chunk_size * 2 + 900]u8 = undefined;
    const n = try dst.readPlain(r.digest, 0, &out);
    try testing.expectEqual(bytes.len, n);
    try testing.expectEqualSlices(u8, bytes, out[0..n]);
}

test "a peer whose frame fails authentication is cut back to the frame before it" {
    var h = try Harness.create(testing.allocator, "badframe");
    defer h.deinit();
    const key: vault.Key = @splat(0x45);
    var src_store = try h.blobs(.{ .key = key, .realm_id = 3 });
    defer src_store.deinit();
    const bytes = try patternBytes(testing.allocator, chunk_size * 2, 6);
    defer testing.allocator.free(bytes);
    const src = try h.writeSource("badframe-src", bytes);
    defer src.close(h.io);
    const r = try src_store.put(src);
    const m = (try src_store.stat(r.digest)).?;

    const other_realm = try std.fs.path.join(testing.allocator, &.{ h.root, "realm-badframe" });
    defer testing.allocator.free(other_realm);
    var dst = try Blobs.init(testing.allocator, h.io, other_realm, .{ .key = key, .realm_id = 3 });
    defer dst.deinit();
    var rx = try dst.receive(r.digest, m);
    defer rx.deinit();
    const whole = try testing.allocator.alloc(u8, header_len + frame_len);
    defer testing.allocator.free(whole);
    const got = try src_store.readStored(r.digest, 0, whole[0..max_range]);
    try rx.write(0, whole[0..got]);
    var rest: [max_range]u8 = undefined;
    var pos: u64 = got;
    // Corrupt the second frame in flight: a valid length, a flipped byte.
    while (pos < m.stored_len) {
        const want: usize = @intCast(@min(@as(u64, max_range), m.stored_len - pos));
        const n = try src_store.readStored(r.digest, pos, rest[0..want]);
        if (pos <= header_len + frame_len + 5 and header_len + frame_len + 5 < pos + n) {
            rest[header_len + frame_len + 5 - pos] ^= 0xff;
        }
        const wrote = rx.write(pos, rest[0..n]);
        if (wrote) |_| {} else |e| {
            try testing.expectEqual(error.NotAuthentic, e);
            try testing.expectEqual(header_len + frame_len, try rx.resumeOffset());
            return;
        }
        pos += n;
    }
    return error.TestExpectedRefusal;
}

test "finish refuses a transfer whose plaintext does not hash to its name" {
    var h = try Harness.create(testing.allocator, "finish-digest");
    defer h.deinit();
    var b = try h.blobs(cleartext);
    defer b.deinit();
    const real = try h.writeSource("finish-real", "the real content");
    defer real.close(h.io);
    const r = try b.put(real);

    // A remote that claims the same digest but holds other bytes.
    const bogus: Manifest = .{
        .digest = r.digest,
        .plain_len = 5,
        .stored_len = 5,
        .sealed = false,
    };
    const dst_realm = try std.fs.path.join(testing.allocator, &.{ h.root, "finish-dst" });
    defer testing.allocator.free(dst_realm);
    var dst = try Blobs.init(testing.allocator, h.io, dst_realm, cleartext);
    defer dst.deinit();
    var rx = try dst.receive(r.digest, bogus);
    defer rx.deinit();
    try rx.write(0, "wrong");
    try testing.expectError(error.DigestMismatch, rx.finish());
    const part = try dst.pathOf(r.digest, ".part");
    defer dst.allocator.free(part);
    try testing.expectError(error.FileNotFound, Dir.cwd().statFile(h.io, part, .{}));
}

test "a write past the length the peer declared is refused" {
    var h = try Harness.create(testing.allocator, "overrun");
    defer h.deinit();
    var b = try h.blobs(cleartext);
    defer b.deinit();
    const src = try h.writeSource("overrun-src", "0123456789");
    defer src.close(h.io);
    const r = try b.put(src);
    const m = (try b.stat(r.digest)).?;
    const other_realm = try std.fs.path.join(testing.allocator, &.{ h.root, "realm-overrun" });
    defer testing.allocator.free(other_realm);
    var dst = try Blobs.init(testing.allocator, h.io, other_realm, cleartext);
    defer dst.deinit();
    var rx = try dst.receive(r.digest, m);
    defer rx.deinit();
    try testing.expectError(error.Overrun, rx.write(0, "0123456789ABC"));
}

test "a transfer of a digest already held is a no-op that reports nothing to fetch" {
    var h = try Harness.create(testing.allocator, "already");
    defer h.deinit();
    var b = try h.blobs(cleartext);
    defer b.deinit();
    const src = try h.writeSource("already-src", "present");
    defer src.close(h.io);
    const r = try b.put(src);
    const m = (try b.stat(r.digest)).?;
    var rx = try b.receive(r.digest, m);
    defer rx.deinit();
    try testing.expect(rx.already);
    try testing.expectEqual(m.stored_len, try rx.resumeOffset());
    try rx.finish();
}

test "a put leaves no temporary file behind once the blob is installed" {
    var h = try Harness.create(testing.allocator, "no-partial");
    defer h.deinit();
    var b = try h.blobs(cleartext);
    defer b.deinit();
    const src = try h.writeSource("no-partial-src", "all or nothing");
    defer src.close(h.io);
    const r = try b.put(src);
    try testing.expect(try b.has(r.digest));
    const tmp = try b.pathOf(r.digest, ".tmp");
    defer b.allocator.free(tmp);
    try testing.expectError(error.FileNotFound, Dir.cwd().statFile(h.io, tmp, .{}));
}

test "collect refuses to remove anything while a device is behind the log, and names it" {
    var h = try Harness.create(testing.allocator, "gc-floor");
    defer h.deinit();
    var b = try h.blobs(cleartext);
    defer b.deinit();
    const src = try h.writeSource("gc-floor-src", "unreferenced");
    defer src.close(h.io);
    const r = try b.put(src);

    const peers = [_]FloorPeer{
        .{ .kind = .device, .name = "dev-quiet", .cursor = 9 },
        .{ .kind = .device, .name = "dev-ahead", .cursor = 10 },
    };
    const now: u64 = @intCast(Io.Timestamp.now(h.io, .real).toMilliseconds() + 3_600_000);
    var diag: Diagnostic = .{};
    try testing.expectError(error.FloorBehindLog, b.collect(&.{}, .{ .log_last_seq = 10, .peers = &peers }, now, 0, &diag));
    try testing.expectEqualStrings("dev-quiet", diag.blocker.?.name);
    try testing.expectEqual(PeerKind.device, diag.blocker.?.kind);
    try testing.expectEqual(@as(u64, 9), diag.blocker.?.cursor);
    try testing.expect(try b.has(r.digest));
}

test "collect refuses while a consumer group is behind, and names the group" {
    var h = try Harness.create(testing.allocator, "gc-consumer");
    defer h.deinit();
    var b = try h.blobs(cleartext);
    defer b.deinit();
    const peers = [_]FloorPeer{
        .{ .kind = .device, .name = "dev-a", .cursor = 10 },
        .{ .kind = .consumer, .name = "search-indexer", .cursor = 4 },
    };
    const now: u64 = @intCast(Io.Timestamp.now(h.io, .real).toMilliseconds());
    var diag: Diagnostic = .{};
    try testing.expectError(error.FloorBehindLog, b.collect(&.{}, .{ .log_last_seq = 10, .peers = &peers }, now, 0, &diag));
    try testing.expectEqual(PeerKind.consumer, diag.blocker.?.kind);
    try testing.expectEqualStrings("search-indexer", diag.blocker.?.name);
}

test "a retired peer, however far behind, does not block collection" {
    var h = try Harness.create(testing.allocator, "gc-released");
    defer h.deinit();
    var b = try h.blobs(cleartext);
    defer b.deinit();
    const peers = [_]FloorPeer{
        .{ .kind = .device, .name = "old-phone", .cursor = 0, .released = true },
        .{ .kind = .device, .name = "dev-a", .cursor = 10 },
    };
    const now: u64 = @intCast(Io.Timestamp.now(h.io, .real).toMilliseconds() + 3_600_000);
    const rep = try b.collect(&.{}, .{ .log_last_seq = 10, .peers = &peers }, now, 0, null);
    try testing.expectEqual(@as(usize, 0), rep.kept_live);
}

test "floorStatus names the worst lagging peer and counts every lagging one" {
    const peers = [_]FloorPeer{
        .{ .kind = .device, .name = "dev-mid", .cursor = 7 },
        .{ .kind = .device, .name = "dev-worst", .cursor = 2 },
        .{ .kind = .consumer, .name = "caught-up", .cursor = 10 },
        .{ .kind = .device, .name = "retired", .cursor = 0, .released = true },
    };
    const st = floorStatus(.{ .log_last_seq = 10, .peers = &peers });
    try testing.expectEqual(@as(usize, 2), st.lagging);
    try testing.expectEqualStrings("dev-worst", st.blocker.?.name);
    try testing.expectEqual(@as(u64, 10), st.log_last_seq);

    const clear = floorStatus(.{ .log_last_seq = 10, .peers = peers[2..3] });
    try testing.expect(clear.blocker == null);
    try testing.expectEqual(@as(usize, 0), clear.lagging);
}

test "collect keeps every blob a live op references, however old" {
    var h = try Harness.create(testing.allocator, "gc-live");
    defer h.deinit();
    var b = try h.blobs(cleartext);
    defer b.deinit();
    const src = try h.writeSource("gc-live-src", "referenced by a live op");
    defer src.close(h.io);
    const r = try b.put(src);

    const peers = [_]FloorPeer{.{ .kind = .device, .name = "dev-a", .cursor = 5 }};
    const now: u64 = @intCast(Io.Timestamp.now(h.io, .real).toMilliseconds() + 3_600_000);
    const rep = try b.collect(&.{r.digest}, .{ .log_last_seq = 5, .peers = &peers }, now, 0, null);
    try testing.expectEqual(@as(usize, 1), rep.kept_live);
    try testing.expectEqual(@as(usize, 0), rep.removed);
    try testing.expect(try b.has(r.digest));
}

test "collect removes an unreferenced blob once everyone has caught up and the window has passed" {
    var h = try Harness.create(testing.allocator, "gc-remove");
    defer h.deinit();
    var b = try h.blobs(cleartext);
    defer b.deinit();
    const src = try h.writeSource("gc-remove-src", "superseded");
    defer src.close(h.io);
    const r = try b.put(src);

    const peers = [_]FloorPeer{
        .{ .kind = .device, .name = "dev-a", .cursor = 5 },
        .{ .kind = .consumer, .name = "billing", .cursor = 5 },
    };
    const now: u64 = @intCast(Io.Timestamp.now(h.io, .real).toMilliseconds() + 3_600_000);
    const rep = try b.collect(&.{}, .{ .log_last_seq = 5, .peers = &peers }, now, 0, null);
    try testing.expectEqual(@as(usize, 1), rep.removed);
    try testing.expect(!(try b.has(r.digest)));
}

test "collect keeps an unreferenced blob that was touched inside the retention window" {
    var h = try Harness.create(testing.allocator, "gc-recent");
    defer h.deinit();
    var b = try h.blobs(cleartext);
    defer b.deinit();
    const src = try h.writeSource("gc-recent-src", "just uploaded, op not yet pushed");
    defer src.close(h.io);
    const r = try b.put(src);

    const peers = [_]FloorPeer{.{ .kind = .device, .name = "dev-a", .cursor = 1 }};
    const now: u64 = @intCast(Io.Timestamp.now(h.io, .real).toMilliseconds());
    const rep = try b.collect(&.{}, .{ .log_last_seq = 1, .peers = &peers }, now, 7 * 24 * 3600 * 1000, null);
    try testing.expectEqual(@as(usize, 1), rep.kept_recent);
    try testing.expectEqual(@as(usize, 0), rep.removed);
    try testing.expect(try b.has(r.digest));
}

test "collect removes an abandoned partial once the retention window has passed" {
    var h = try Harness.create(testing.allocator, "gc-stale-part");
    defer h.deinit();
    var b = try h.blobs(cleartext);
    defer b.deinit();
    const part = try b.pathOf(digestOfBytes("abandoned"), ".part");
    defer b.allocator.free(part);
    const prefix = std.fs.path.dirname(part).?;
    try Dir.cwd().createDirPath(h.io, prefix);
    try Dir.cwd().writeFile(h.io, .{ .sub_path = part, .data = "half a transfer nobody resumed" });

    const peers = [_]FloorPeer{.{ .kind = .device, .name = "dev-a", .cursor = 1 }};
    const now: u64 = @intCast(Io.Timestamp.now(h.io, .real).toMilliseconds() + 3_600_000);
    const rep = try b.collect(&.{}, .{ .log_last_seq = 1, .peers = &peers }, now, 0, null);
    try testing.expectEqual(@as(usize, 1), rep.partials_removed);
    try testing.expectError(error.FileNotFound, Dir.cwd().statFile(h.io, part, .{}));
}

test "collect leaves a transfer in progress alone while it is inside the window" {
    var h = try Harness.create(testing.allocator, "gc-part");
    defer h.deinit();
    var b = try h.blobs(cleartext);
    defer b.deinit();
    const part = try b.pathOf(digestOfBytes("never finished"), ".part");
    defer b.allocator.free(part);
    const prefix = std.fs.path.dirname(part).?;
    try Dir.cwd().createDirPath(h.io, prefix);
    try Dir.cwd().writeFile(h.io, .{ .sub_path = part, .data = "half a transfer" });

    const peers = [_]FloorPeer{.{ .kind = .device, .name = "dev-a", .cursor = 1 }};
    const now: u64 = @intCast(Io.Timestamp.now(h.io, .real).toMilliseconds());
    const rep = try b.collect(&.{}, .{ .log_last_seq = 1, .peers = &peers }, now, 7 * 24 * 3600 * 1000, null);
    try testing.expectEqual(@as(usize, 0), rep.partials_removed);
    _ = try Dir.cwd().statFile(h.io, part, .{});
}

test "transferMode is passthrough only for the same key or two cleartext ends" {
    var h = try Harness.create(testing.allocator, "mode-table");
    defer h.deinit();
    const key_a: vault.Key = @splat(0x71);
    const key_b: vault.Key = @splat(0x72);
    const sealed_a = try h.blobs(.{ .key = key_a, .realm_id = 3 });
    var a = sealed_a;
    defer a.deinit();
    const plain_store = try h.blobs(cleartext);
    var clear = plain_store;
    defer clear.deinit();
    const src = try h.writeSource("mode-table-src", "mode table");
    defer src.close(h.io);
    const ra = try a.put(src);
    const rc = try clear.put(src);
    const m_sealed = (try a.stat(ra.digest)).?;
    const m_clear = (try clear.stat(rc.digest)).?;

    // Same key, same realm id: passthrough.
    var same = try h.blobs(.{ .key = key_a, .realm_id = 3 });
    defer same.deinit();
    try testing.expectEqual(TransferMode.passthrough, same.transferMode(m_sealed));
    // Different key: reseal, and refused as passthrough would have been.
    var other = try h.blobs(.{ .key = key_b, .realm_id = 3 });
    defer other.deinit();
    try testing.expectEqual(TransferMode.reseal, other.transferMode(m_sealed));
    // Cleartext on both ends: passthrough. Cleartext receiving sealed, and
    // sealed receiving cleartext: both reseal.
    try testing.expectEqual(TransferMode.passthrough, clear.transferMode(m_clear));
    try testing.expectEqual(TransferMode.reseal, clear.transferMode(m_sealed));
    try testing.expectEqual(TransferMode.reseal, other.transferMode(m_clear));
}

/// Move `digest` from `sender` to `receiver` in reseal mode, sending plaintext
/// in pieces that do NOT line up with chunks, so the receiver's pending buffer
/// is exercised. Stops at `stop_at` plaintext bytes when given, to simulate a
/// peer that dies. Returns the offset the sender reached.
fn sendPlain(sender: *Blobs, digest: Digest, rx: *Receive, start: u64, stop_at: u64, piece: usize) !u64 {
    const buf = try testing.allocator.alloc(u8, piece);
    defer testing.allocator.free(buf);
    var pos = start;
    while (pos < stop_at) {
        const want = @min(piece, stop_at - pos);
        const n = try sender.readPlain(digest, pos, buf[0..want]);
        if (n == 0) break;
        try rx.writePlain(pos, buf[0..n]);
        pos += n;
    }
    return pos;
}

test "a cross-key transfer re-seals on arrival and reads back the same plaintext" {
    var h = try Harness.create(testing.allocator, "xkey");
    defer h.deinit();
    const key_a: vault.Key = @splat(0xa1);
    const key_b: vault.Key = @splat(0xb2);
    var sender = try h.blobs(.{ .key = key_a, .realm_id = 3 });
    defer sender.deinit();
    const bytes = try patternBytes(testing.allocator, chunk_size * 2 + 777, 4);
    defer testing.allocator.free(bytes);
    const src = try h.writeSource("xkey-src", bytes);
    defer src.close(h.io);
    const r = try sender.put(src);
    const m = (try sender.stat(r.digest)).?;

    const recv_realm = try std.fs.path.join(testing.allocator, &.{ h.root, "realm-xkey-b" });
    defer testing.allocator.free(recv_realm);
    var receiver = try Blobs.init(testing.allocator, h.io, recv_realm, .{ .key = key_b, .realm_id = 3 });
    defer receiver.deinit();

    try testing.expectEqual(TransferMode.reseal, receiver.transferMode(m));
    var rx = try receiver.receive(r.digest, m);
    defer rx.deinit();
    try testing.expectEqual(@as(u64, 0), try rx.resumeOffset());
    const reached = try sendPlain(&sender, r.digest, &rx, 0, bytes.len, 10_000);
    try testing.expectEqual(@as(u64, bytes.len), reached);
    try rx.finish();

    // The bytes landed sealed under B's key: B's key id is in the header, A's
    // is not, and no plaintext is on disk.
    const path = try receiver.pathOf(r.digest, "");
    defer receiver.allocator.free(path);
    const on_disk = try h.readAllStored(path);
    defer testing.allocator.free(on_disk);
    try testing.expectEqualSlices(u8, &keyIdOf(key_b, 3), on_disk[78..94]);
    try testing.expect(std.mem.indexOf(u8, on_disk, bytes[0..32]) == null);

    const out = try testing.allocator.alloc(u8, bytes.len);
    defer testing.allocator.free(out);
    try testing.expectEqual(bytes.len, try receiver.readPlain(r.digest, 0, out));
    try testing.expectEqualSlices(u8, bytes, out);
    try receiver.verify(r.digest);
}

test "a reseal transfer that dies mid-way resumes on a chunk boundary and completes" {
    var h = try Harness.create(testing.allocator, "xkey-resume");
    defer h.deinit();
    const key_a: vault.Key = @splat(0xc1);
    const key_b: vault.Key = @splat(0xd2);
    var sender = try h.blobs(.{ .key = key_a, .realm_id = 3 });
    defer sender.deinit();
    const bytes = try patternBytes(testing.allocator, chunk_size * 3 + 90, 7);
    defer testing.allocator.free(bytes);
    const src = try h.writeSource("xkey-resume-src", bytes);
    defer src.close(h.io);
    const r = try sender.put(src);
    const m = (try sender.stat(r.digest)).?;

    const recv_realm = try std.fs.path.join(testing.allocator, &.{ h.root, "realm-xkey-resume" });
    defer testing.allocator.free(recv_realm);
    var receiver = try Blobs.init(testing.allocator, h.io, recv_realm, .{ .key = key_b, .realm_id = 3 });
    defer receiver.deinit();

    // First attempt: 1.5 chunks arrive, then the peer dies. Only one whole
    // frame is durable; the half chunk in the pending buffer is lost.
    var rx = try receiver.receive(r.digest, m);
    try testing.expectEqual(@as(u64, 0), try rx.resumeOffset());
    _ = try sendPlain(&sender, r.digest, &rx, 0, chunk_size + chunk_size / 2, 10_000);
    rx.deinit();

    // Second attempt: the resume offset is the plaintext start of chunk 1,
    // not where the peer stopped. The base nonce on disk is reused, so the
    // frame already written still verifies at finish.
    var rx2 = try receiver.receive(r.digest, m);
    defer rx2.deinit();
    const resume_at = try rx2.resumeOffset();
    try testing.expectEqual(@as(u64, chunk_size), resume_at);
    const reached = try sendPlain(&sender, r.digest, &rx2, resume_at, bytes.len, 10_000);
    try testing.expectEqual(@as(u64, bytes.len), reached);
    try rx2.finish();

    const out = try testing.allocator.alloc(u8, bytes.len);
    defer testing.allocator.free(out);
    _ = try receiver.readPlain(r.digest, 0, out);
    try testing.expectEqualSlices(u8, bytes, out);
}

test "a cleartext realm stores a sealed remote blob as the plaintext it arrives as" {
    var h = try Harness.create(testing.allocator, "seal-to-clear");
    defer h.deinit();
    var sender = try h.blobs(.{ .key = @splat(0xe1), .realm_id = 8 });
    defer sender.deinit();
    const src = try h.writeSource("seal-to-clear-src", "arrives plain");
    defer src.close(h.io);
    const r = try sender.put(src);
    const m = (try sender.stat(r.digest)).?;

    const recv_realm = try std.fs.path.join(testing.allocator, &.{ h.root, "realm-clear" });
    defer testing.allocator.free(recv_realm);
    var receiver = try Blobs.init(testing.allocator, h.io, recv_realm, cleartext);
    defer receiver.deinit();
    var rx = try receiver.receive(r.digest, m);
    defer rx.deinit();
    _ = try rx.resumeOffset();
    _ = try sendPlain(&sender, r.digest, &rx, 0, m.plain_len, 5);
    try rx.finish();
    try receiver.verify(r.digest);
    const path = try receiver.pathOf(r.digest, "");
    defer receiver.allocator.free(path);
    const on_disk = try h.readAllStored(path);
    defer testing.allocator.free(on_disk);
    try testing.expectEqualStrings("arrives plain", on_disk);
}

test "a sealed realm seals a cleartext remote blob on arrival" {
    var h = try Harness.create(testing.allocator, "clear-to-seal");
    defer h.deinit();
    var sender = try h.blobs(cleartext);
    defer sender.deinit();
    const src = try h.writeSource("clear-to-seal-src", "clear at the source, sealed at the destination");
    defer src.close(h.io);
    const r = try sender.put(src);
    const m = (try sender.stat(r.digest)).?;

    const recv_realm = try std.fs.path.join(testing.allocator, &.{ h.root, "realm-seal" });
    defer testing.allocator.free(recv_realm);
    const key: vault.Key = @splat(0xf3);
    var receiver = try Blobs.init(testing.allocator, h.io, recv_realm, .{ .key = key, .realm_id = 8 });
    defer receiver.deinit();
    var rx = try receiver.receive(r.digest, m);
    defer rx.deinit();
    _ = try rx.resumeOffset();
    _ = try sendPlain(&sender, r.digest, &rx, 0, m.plain_len, 7);
    try rx.finish();
    const path = try receiver.pathOf(r.digest, "");
    defer receiver.allocator.free(path);
    const on_disk = try h.readAllStored(path);
    defer testing.allocator.free(on_disk);
    try testing.expect(std.mem.indexOf(u8, on_disk, "clear at the source") == null);
    try receiver.verify(r.digest);
}

test "an empty blob re-sealed on arrival writes its header and one frame, then finishes" {
    var h = try Harness.create(testing.allocator, "xkey-empty");
    defer h.deinit();
    var sender = try h.blobs(.{ .key = @splat(0x91), .realm_id = 2 });
    defer sender.deinit();
    const src = try h.writeSource("xkey-empty-src", "");
    defer src.close(h.io);
    const r = try sender.put(src);
    const m = (try sender.stat(r.digest)).?;

    const recv_realm = try std.fs.path.join(testing.allocator, &.{ h.root, "realm-xkey-empty" });
    defer testing.allocator.free(recv_realm);
    var receiver = try Blobs.init(testing.allocator, h.io, recv_realm, .{ .key = @splat(0x92), .realm_id = 2 });
    defer receiver.deinit();
    var rx = try receiver.receive(r.digest, m);
    defer rx.deinit();
    try testing.expectEqual(@as(u64, 0), try rx.resumeOffset());
    try rx.finish();
    var out: [4]u8 = undefined;
    try testing.expectEqual(@as(usize, 0), try receiver.readPlain(r.digest, 0, &out));
    try receiver.verify(r.digest);
}

test "writePlain refuses a passthrough part, and write refuses a reseal part" {
    var h = try Harness.create(testing.allocator, "mode-misuse");
    defer h.deinit();
    var sender = try h.blobs(.{ .key = @splat(0x51), .realm_id = 6 });
    defer sender.deinit();
    const src = try h.writeSource("mode-misuse-src", "misuse");
    defer src.close(h.io);
    const r = try sender.put(src);
    const m = (try sender.stat(r.digest)).?;

    const same_realm = try std.fs.path.join(testing.allocator, &.{ h.root, "realm-misuse-pass" });
    defer testing.allocator.free(same_realm);
    var pass = try Blobs.init(testing.allocator, h.io, same_realm, .{ .key = @splat(0x51), .realm_id = 6 });
    defer pass.deinit();
    var rp = try pass.receive(r.digest, m);
    defer rp.deinit();
    try testing.expectEqual(TransferMode.passthrough, rp.mode);
    try testing.expectError(error.ModeMismatch, rp.writePlain(0, "x"));

    const other_realm = try std.fs.path.join(testing.allocator, &.{ h.root, "realm-misuse-reseal" });
    defer testing.allocator.free(other_realm);
    var resealer = try Blobs.init(testing.allocator, h.io, other_realm, .{ .key = @splat(0x52), .realm_id = 6 });
    defer resealer.deinit();
    var rr = try resealer.receive(r.digest, m);
    defer rr.deinit();
    try testing.expectEqual(TransferMode.reseal, rr.mode);
    try testing.expectError(error.ModeMismatch, rr.write(0, "x"));
}

test "writePlain refuses plaintext that is not at the resume point" {
    var h = try Harness.create(testing.allocator, "plain-offset");
    defer h.deinit();
    var sender = try h.blobs(cleartext);
    defer sender.deinit();
    const src = try h.writeSource("plain-offset-src", "0123456789");
    defer src.close(h.io);
    const r = try sender.put(src);
    const m = (try sender.stat(r.digest)).?;
    const recv_realm = try std.fs.path.join(testing.allocator, &.{ h.root, "realm-plain-offset" });
    defer testing.allocator.free(recv_realm);
    var receiver = try Blobs.init(testing.allocator, h.io, recv_realm, .{ .key = @splat(0x53), .realm_id = 6 });
    defer receiver.deinit();
    var rx = try receiver.receive(r.digest, m);
    defer rx.deinit();
    _ = try rx.resumeOffset();
    try testing.expectError(error.OffsetMismatch, rx.writePlain(4, "456789"));
    try testing.expectError(error.Overrun, rx.writePlain(0, "0123456789ABC"));
}

test "rekey turns a cleartext blob into a sealed one under the same digest" {
    var h = try Harness.create(testing.allocator, "rekey-seal");
    defer h.deinit();
    var clear = try h.blobs(cleartext);
    defer clear.deinit();
    const bytes = try patternBytes(testing.allocator, chunk_size + 123, 8);
    defer testing.allocator.free(bytes);
    const src = try h.writeSource("rekey-seal-src", bytes);
    defer src.close(h.io);
    const r = try clear.put(src);

    const key: vault.Key = @splat(0x9a);
    const target: Binding = .{ .key = key, .realm_id = 7 };
    const rep = try clear.rekey(target);
    try testing.expectEqual(@as(usize, 1), rep.resealed);

    var sealed = try h.blobs(target);
    defer sealed.deinit();
    const path = try h.pathOfBlob(&sealed, r.digest);
    defer testing.allocator.free(path);
    const on_disk = try h.readAllStored(path);
    defer testing.allocator.free(on_disk);
    try testing.expect(std.mem.indexOf(u8, on_disk, bytes[0..32]) == null);
    var out: [chunk_size + 123]u8 = undefined;
    _ = try sealed.readPlain(r.digest, 0, &out);
    try testing.expectEqualSlices(u8, bytes, &out);
}

test "rekey skips a blob already under the target key, so a rerun resumes" {
    var h = try Harness.create(testing.allocator, "rekey-resume");
    defer h.deinit();
    var clear = try h.blobs(cleartext);
    defer clear.deinit();
    const src = try h.writeSource("rekey-resume-src", "convert me");
    defer src.close(h.io);
    _ = try clear.put(src);

    const target: Binding = .{ .key = @splat(0x5c), .realm_id = 7 };
    const first = try clear.rekey(target);
    try testing.expectEqual(@as(usize, 1), first.resealed);

    var sealed = try h.blobs(target);
    defer sealed.deinit();
    const again = try sealed.rekey(target);
    try testing.expectEqual(@as(usize, 0), again.resealed);
    try testing.expectEqual(@as(usize, 1), again.already);
}

test "rekey refuses a blob under a key this realm does not hold, and leaves it byte for byte" {
    var h = try Harness.create(testing.allocator, "rekey-foreign");
    defer h.deinit();
    var stranger = try h.blobs(.{ .key = @splat(0x61), .realm_id = 7 });
    defer stranger.deinit();
    const src = try h.writeSource("rekey-foreign-src", "not ours to reseal");
    defer src.close(h.io);
    const r = try stranger.put(src);
    const path = try h.pathOfBlob(&stranger, r.digest);
    defer testing.allocator.free(path);
    const before = try h.readAllStored(path);
    defer testing.allocator.free(before);

    var ours = try h.blobs(.{ .key = @splat(0x62), .realm_id = 7 });
    defer ours.deinit();
    try testing.expectError(error.KeyMismatch, ours.rekey(.{ .key = @splat(0x63), .realm_id = 7 }));
    const after = try h.readAllStored(path);
    defer testing.allocator.free(after);
    try testing.expectEqualSlices(u8, before, after);
}

test "rekey from one key to another keeps every blob readable under the new one" {
    var h = try Harness.create(testing.allocator, "rekey-kk");
    defer h.deinit();
    const old_key: vault.Key = @splat(0x31);
    const new_key: vault.Key = @splat(0x32);
    var old = try h.blobs(.{ .key = old_key, .realm_id = 7 });
    defer old.deinit();
    const src = try h.writeSource("rekey-kk-src", "rotate me");
    defer src.close(h.io);
    const r = try old.put(src);

    _ = try old.rekey(.{ .key = new_key, .realm_id = 7 });
    var fresh = try h.blobs(.{ .key = new_key, .realm_id = 7 });
    defer fresh.deinit();
    var out: [32]u8 = undefined;
    const n = try fresh.readPlain(r.digest, 0, &out);
    try testing.expectEqualStrings("rotate me", out[0..n]);
    try fresh.verify(r.digest);
}

test "a seeded blob whose name does not match its bytes fails verify in a cleartext realm" {
    var h = try Harness.create(testing.allocator, "verify-name");
    defer h.deinit();
    var b = try h.blobs(cleartext);
    defer b.deinit();
    const src = try h.writeSource("verify-name-src", "the true bytes");
    defer src.close(h.io);
    const r = try b.put(src);
    const path = try h.pathOfBlob(&b, r.digest);
    defer b.allocator.free(path);
    try Dir.cwd().writeFile(h.io, .{ .sub_path = path, .data = "bytes that are not the name" });
    try testing.expectError(error.DigestMismatch, b.verify(r.digest));
}

test "a sealed blob copied under another digest's name fails to open" {
    var h = try Harness.create(testing.allocator, "swap");
    defer h.deinit();
    const key: vault.Key = @splat(0x7e);
    var b = try h.blobs(.{ .key = key, .realm_id = 2 });
    defer b.deinit();
    const a_src = try h.writeSource("swap-a", "blob A");
    defer a_src.close(h.io);
    const b_src = try h.writeSource("swap-b", "blob B, different");
    defer b_src.close(h.io);
    const ra = try b.put(a_src);
    const rb = try b.put(b_src);

    // Copy A's sealed bytes over B's name, and rewrite the header's digest
    // to B's, so the header check passes and only the frame AAD can object.
    // The digest is in the AAD, so the frames cannot authenticate under B.
    const pa = try h.pathOfBlob(&b, ra.digest);
    defer b.allocator.free(pa);
    const pb = try h.pathOfBlob(&b, rb.digest);
    defer b.allocator.free(pb);
    const bytes_a = try h.readAllStored(pa);
    defer testing.allocator.free(bytes_a);
    @memcpy(bytes_a[22..54], &rb.digest);
    try Dir.cwd().writeFile(h.io, .{ .sub_path = pb, .data = bytes_a });

    var out: [32]u8 = undefined;
    try testing.expectError(error.NotAuthentic, b.readPlain(rb.digest, 0, &out));
}

test "the frame nonce differs between frames and between blobs with different bases" {
    const base1: [nonce_len]u8 = @splat(0xaa);
    const base2: [nonce_len]u8 = @splat(0xbb);
    try testing.expect(!std.mem.eql(u8, &frameNonce(base1, 0), &frameNonce(base1, 1)));
    try testing.expect(!std.mem.eql(u8, &frameNonce(base1, 3), &frameNonce(base2, 3)));
}

test "a layout's stored length matches the frames it writes" {
    const lay: Layout = .{ .plain_len = chunk_size * 2 + 1, .sealed = true };
    try testing.expectEqual(@as(u64, 3), lay.chunks());
    try testing.expectEqual(@as(u64, header_len + 2 * frame_len + 1 + tag_len), lay.storedLen());
    try testing.expectEqual(@as(usize, 1), lay.frameStored(2) - tag_len);
    try testing.expectEqual(@as(u64, header_len + 2 * frame_len), lay.frameOffset(2));
}

test "visibleTo grants a blob to a covering scope and never to a sibling with a shared prefix" {
    const refs = [_][]const u8{"acme.clinic"};
    try testing.expect(visibleTo("acme", &refs));
    try testing.expect(visibleTo("acme.clinic", &refs));
    try testing.expect(!visibleTo("acme-corp", &refs));
    try testing.expect(!visibleTo("acme.clinic.ward", &refs));
    try testing.expect(visibleTo("", &refs));
}

test "visibleTo refuses a blob no referencing partition is granted" {
    const refs = [_][]const u8{ "acme.clinic", "globex" };
    try testing.expect(!visibleTo("initech", &refs));
    const none = [_][]const u8{};
    try testing.expect(!visibleTo("", &none));
}
