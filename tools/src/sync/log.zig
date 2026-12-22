//! The oplog — an append-only, crash-safe, tamper-evident file of ops.
//!
//! This file is the whole durability story, so it is worth being explicit about
//! what each part is for.
//!
//! RECORD FRAMING
//!     [u32 payload_len][u32 crc32(payload)][u64 chain][payload…]
//!
//!   * `crc32` catches the ordinary disaster: a record half-written when the
//!     power went, a bad sector, a truncated copy. Recovery stops at the first
//!     record that fails and the torn tail is dropped — a partial op is not an
//!     op, and keeping it would corrupt the fold on every replica that
//!     replicated it.
//!   * `chain` is `Wyhash(previous_chain, payload)`. The CRC proves a record is
//!     intact; the chain proves the SEQUENCE is intact. Rewriting one op in
//!     place — the easiest way to tamper with a history that is otherwise
//!     append-only — keeps every CRC valid and breaks every chain value after
//!     it, which is what `hkm sync verify` reports. Firebase and Atlas offer
//!     nothing comparable on the client: the local store is a mutable database
//!     file, so "has this device's history been edited" is not a question that
//!     can be asked, let alone answered.
//!
//! WHY THE WHOLE LOG IS READ AT OPEN
//!     Opening scans every record to build the sequence index and the op-id
//!     index, and keeps the bytes in memory. That is a real limit, stated
//!     rather than hidden: a log is bounded by `max_bytes` (512 MiB by
//!     default), and compaction is what keeps it there. The engine is built for
//!     device-sized working sets — a branch, a tenant, a phone — not for a
//!     warehouse. In exchange, a pull by cursor is a slice and a materialise is
//!     a fold over memory, with no page cache to miss and no B-tree to balance.
//!
//! WHY OPS ARE STORED AS OFFSETS, NOT AS DECODED STRUCTS
//!     A decoded `Op` borrows its strings from the byte buffer. The buffer
//!     grows on append, a growth can move it, and every borrowed slice would
//!     then dangle. Entries hold (seq, offset, len) and decode on demand, so
//!     there is no pointer to invalidate. This was a deliberate second attempt;
//!     the first stored `Op` values and was a use-after-free waiting for the
//!     first realloc.

const std = @import("std");
const op_mod = @import("op.zig");
const ids = @import("ids.zig");
const scope_mod = @import("scope.zig");
const vault = @import("vault.zig");

const Io = std.Io;
const Dir = std.Io.Dir;
const File = std.Io.File;
const Op = op_mod.Op;

pub const magic = "HKMSYNCL";
pub const format_version: u8 = 1;
/// The header of the IN-MEMORY image, and of a cleartext file. An entry's
/// `offset` indexes the image, so this constant never changes with the
/// on-disk format.
pub const file_header_len: usize = 32;
pub const record_header_len: usize = 16;

/// The most index slots `parsePlain` will reserve up front from a file's size.
/// Past this it lets the maps grow as they go: the reservation is an
/// optimisation, and an optimisation must not be the thing that fails an open.
pub const max_reserved_records: usize = 4 << 20;

/// ENCRYPTION AT REST, IN ONE PLACE
///
/// An encrypted log is a different file format with a different magic, and it
/// is NOT a different in-memory structure. `bytes` always holds the cleartext
/// image — the 32-byte header above and `[len][crc][chain][payload]` records —
/// so the index, the binary search, `opAt`, the chain, `verify`, compaction
/// and every caller are the code that was already there. Only two seams know
/// about the key: the write path seals a record on its way to the file, and
/// `parseSealed` opens it on the way back.
///
/// On disk a record becomes
///
///     [u32 sealed_len][nonce 24][ciphertext][tag 16]
///
/// where the ciphertext covers the record header AND the payload. The length
/// has to stay in the clear — nothing can find the next record without it —
/// but the CRC and the chain must not, because a 32-bit checksum of a known
/// plaintext is a way to confirm a guess about what a record says.
///
/// `[u64 offset][u32 sealed_len]` plus the file's salt is the associated data,
/// so a record cannot be moved within the file, nor transplanted into another
/// file that happens to share a key.
pub const sealed_magic = "HKMSYNCE";
pub const sealed_format_version: u8 = 1;
pub const sealed_header_len: usize = 64;
/// The cleartext length prefix that precedes every sealed record.
pub const sealed_len_prefix: usize = 4;
/// Bytes a record costs on disk over its cleartext form.
pub const sealed_record_overhead: usize = sealed_len_prefix + vault.overhead;

/// Hard ceiling on a log file. Reached, `append` fails rather than growing a
/// file the open path would later refuse to read — a log that cannot be
/// reopened is worse than a write that was rejected.
pub const default_max_bytes: usize = 512 << 20;

pub const SyncMode = enum {
    /// fsync after every append batch. The default, and the only setting under
    /// which "the device was told the write landed" is true.
    always,
    /// Leave it to the OS. For bulk import and for tests, where the whole log
    /// is rebuilt if the machine dies mid-run.
    never,
};

pub const Options = struct {
    sync: SyncMode = .always,
    max_bytes: usize = default_max_bytes,
    /// Open without the ability to append, and WITHOUT repairing a torn tail.
    /// `hkm sync verify` uses this: a diagnostic that silently edits the thing
    /// it was asked to inspect is not a diagnostic.
    read_only: bool = false,
    /// The key, or the passphrase to derive it from. `.none` means a
    /// cleartext log.
    ///
    /// A mismatch between this and the file is an ERROR both ways round:
    /// `KeyRequired` for an encrypted file opened without a secret, and
    /// `NotEncrypted` for a cleartext file opened with one. The second
    /// direction is the one that matters — a caller passing a key believes
    /// its writes are being encrypted, and quietly appending cleartext to a
    /// cleartext log would make that belief false.
    secret: vault.Secret = .none,
};

pub const OpenError = error{
    NotAnOplog,
    UnsupportedFormatVersion,
    LogTooLarge,
    /// A COMPLETE record failed its checksum or its chain. Opening for append
    /// refuses rather than repairing, because repairing means truncating every
    /// record behind the damage. See `Recovery.corrupt_at_offset`.
    LogCorrupt,
    /// The file is encrypted and no secret was given.
    KeyRequired,
    /// The secret given does not match the key check value in the header.
    WrongKey,
    /// A secret was given for a file that is not encrypted.
    NotEncrypted,
    /// A COMPLETE sealed record failed its authentication tag, after the key
    /// check had already passed. That is not a wrong key and not a crash: the
    /// bytes were edited. Surfaces through `Recovery.corrupt_at_offset`, like
    /// a CRC failure in a cleartext log.
    LogTampered,
    UnsupportedCipher,
    UnsupportedKdf,
    /// Deriving a key from a passphrase failed — out of memory for Argon2's
    /// arena, or parameters a future version wrote that this one rejects.
    KeyDerivationFailed,
} || std.mem.Allocator.Error || File.OpenError || File.ReadPositionalError ||
    File.WritePositionalError || File.SetLengthError || File.LengthError || File.SyncError;

pub const AppendError = error{
    LogFull,
    ReadOnlyLog,
} || std.mem.Allocator.Error || File.WritePositionalError || File.SyncError ||
    op_mod.ValidateError;

/// Where one record lives. Enough to decode it; nothing that can dangle.
pub const Entry = struct {
    seq: u64,
    /// Offset of the record's payload (past its 16-byte header).
    offset: u64,
    len: u32,
};

const OpKey = struct { device: u64, dev_seq: u64 };

pub const AppendResult = struct {
    seq: u64,
    /// False when the op was already in the log. The caller treats this as
    /// success: a device re-sending after a lost acknowledgement is the normal
    /// case, not an error.
    appended: bool,
};

pub const Recovery = struct {
    /// Bytes dropped from a torn tail at open. Non-zero means this replica
    /// died mid-append and the incomplete record was discarded.
    dropped_bytes: u64 = 0,
    /// Where a COMPLETE record failed verification, when one did.
    ///
    /// The distinction between this and `dropped_bytes` is the difference
    /// between a crash and corruption, and it decides whether an append-mode
    /// open may repair the file. A record whose payload is not all there was
    /// never a complete op: dropping it loses nothing, because nothing after
    /// it can exist either. A record that is ALL there and still fails its
    /// checksum is bit-rot, a bad sector or a tamper — and everything after it
    /// is intact history. Repairing that case truncated the lot: one flipped
    /// byte early in a 60-op log, one ordinary `set`, and 56 documents were
    /// gone with an exit status of zero.
    corrupt_at_offset: ?u64 = null,
    /// Bytes that would be lost by truncating to the good prefix. Reported so
    /// `hkm sync verify --repair` can state the price before charging it.
    corrupt_tail_bytes: u64 = 0,
    /// Records dropped because they decoded but duplicated an op id already
    /// seen. Non-zero means a log was concatenated or restored twice.
    duplicate_records: u64 = 0,
};

pub const Log = struct {
    allocator: std.mem.Allocator,
    io: Io,
    file: File,
    options: Options,
    /// Entire file contents, file header included, so an entry's `offset` is a
    /// direct index into it.
    bytes: std.ArrayList(u8) = .empty,
    entries: std.ArrayList(Entry) = .empty,
    index: std.AutoHashMapUnmanaged(OpKey, u64) = .empty,
    next_seq: u64 = 1,
    chain: u64 = 0,
    recovery: Recovery = .{},
    /// The derived key, when the FILE is encrypted. Null is a cleartext log,
    /// and is what every predicate in this file tests.
    key: ?vault.Key = null,
    salt: [vault.salt_len]u8 = @splat(0),
    kdf: vault.Kdf = .raw,
    kdf_params: vault.KdfParams = .default,
    /// Bytes the FILE holds. Equal to `bytes.items.len` on a cleartext log,
    /// and larger by `sealed_record_overhead` per record on an encrypted one.
    /// This — not the image size — is what `max_bytes` governs, because it is
    /// the number that fills a disk.
    disk_len: u64 = 0,
    /// A torn tail that is STILL on the disk. `recovery.dropped_bytes` says
    /// one was found; this says it has not been trimmed yet, which is the
    /// question `verify` has to answer. Append-mode open trims and zeroes it;
    /// a read-only open leaves both set.
    unrepaired_tail_bytes: u64 = 0,
    /// Scratch for sealing one record on its way to the disk. A field rather
    /// than a local so a push of 500 ops is 500 seals and not 500 mallocs.
    seal_buf: std.ArrayList(u8) = .empty,

    /// Open (creating if absent) the log at `path`, verify every record, and
    /// repair a torn tail unless opened read-only.
    pub fn open(allocator: std.mem.Allocator, io: Io, path: []const u8, options: Options) OpenError!Log {
        const file = if (options.read_only)
            try Dir.cwd().openFile(io, path, .{ .mode = .read_only })
        else
            try Dir.cwd().createFile(io, path, .{ .read = true, .truncate = false });
        errdefer file.close(io);

        var self: Log = .{
            .allocator = allocator,
            .io = io,
            .file = file,
            .options = options,
        };
        errdefer self.deinitBuffers();

        const size = try file.length(io);
        if (size > options.max_bytes) return error.LogTooLarge;

        if (size == 0) {
            if (options.read_only) return error.NotAnOplog;
            if (options.secret.given()) {
                try self.createSealed();
            } else {
                try self.createPlain();
            }
        } else {
            // The format is decided by the first eight bytes, so it is settled
            // — and the key resolved and checked — before the whole file is
            // read. A wrong key must not cost a 512 MiB read first.
            var probe: [sealed_header_len]u8 = @splat(0);
            const want = @min(probe.len, @as(usize, @intCast(size)));
            if (want < file_header_len) return error.NotAnOplog;
            const probed = try file.readPositionalAll(io, probe[0..want], 0);
            if (probed < file_header_len) return error.NotAnOplog;

            if (std.mem.eql(u8, probe[0..8], sealed_magic)) {
                if (probed < sealed_header_len) return error.NotAnOplog;
                try self.adoptSealedHeader(probe[0..sealed_header_len].*);
                try self.readAndParseSealed(@intCast(size));
            } else if (std.mem.eql(u8, probe[0..8], magic)) {
                if (options.secret.given()) return error.NotEncrypted;
                try self.bytes.resize(allocator, @intCast(size));
                const got = try file.readPositionalAll(io, self.bytes.items, 0);
                // A short read on a regular file means the file shrank under
                // us — another process is writing the same log. Treat what we
                // got as the file, so recovery reasons about bytes that
                // actually exist.
                self.bytes.shrinkRetainingCapacity(got);
                self.disk_len = self.bytes.items.len;
                try self.parsePlain();
            } else return error.NotAnOplog;
        }
        return self;
    }

    /// True when the FILE is encrypted. The in-memory image never is.
    pub fn encrypted(self: *const Log) bool {
        return self.key != null;
    }

    /// The key this log is encrypted with, for a caller that must write a
    /// SECOND file under the same key — compaction's temp log, and the
    /// rewrite behind `hkm sync key rotate`. Handing back the derived key
    /// rather than the original `Secret` means a passphrase is stretched once
    /// per process, not once per file.
    pub fn encryptionKey(self: *const Log) ?vault.Key {
        return self.key;
    }

    /// Bytes on disk, which is what `max_bytes` bounds.
    pub fn diskBytes(self: *const Log) u64 {
        return self.disk_len;
    }

    fn diskHeaderLen(self: *const Log) usize {
        return if (self.encrypted()) sealed_header_len else file_header_len;
    }

    fn createPlain(self: *Log) OpenError!void {
        var h: [file_header_len]u8 = @splat(0);
        @memcpy(h[0..8], magic);
        h[8] = format_version;
        try self.bytes.appendSlice(self.allocator, &h);
        try self.file.writePositionalAll(self.io, &h, 0);
        self.disk_len = h.len;
        if (self.options.sync == .always) try self.file.sync(self.io);
    }

    fn createSealed(self: *Log) OpenError!void {
        self.salt = vault.randomSalt(self.io);
        self.kdf = self.options.secret.kdf();
        self.kdf_params = .default;
        self.key = try self.resolveKey();

        // The IMAGE still starts with the cleartext header, so every offset in
        // `entries` means the same thing it has always meant.
        var image: [file_header_len]u8 = @splat(0);
        @memcpy(image[0..8], magic);
        image[8] = format_version;
        try self.bytes.appendSlice(self.allocator, &image);

        const h = self.sealedHeaderBytes();
        try self.file.writePositionalAll(self.io, &h, 0);
        self.disk_len = h.len;
        if (self.options.sync == .always) try self.file.sync(self.io);
    }

    /// `magic(8) | version | cipher | kdf | lanes | t(4) | m_kib(4) | zero(4)
    ///  | salt(16) | key_check(16) | zero(8)`
    fn sealedHeaderBytes(self: *const Log) [sealed_header_len]u8 {
        var h: [sealed_header_len]u8 = @splat(0);
        @memcpy(h[0..8], sealed_magic);
        h[8] = sealed_format_version;
        h[9] = @intFromEnum(vault.Cipher.xchacha20_poly1305);
        h[10] = @intFromEnum(self.kdf);
        h[11] = self.kdf_params.p;
        std.mem.writeInt(u32, h[12..16], self.kdf_params.t, .little);
        std.mem.writeInt(u32, h[16..20], self.kdf_params.m_kib, .little);
        @memcpy(h[24..40], &self.salt);
        @memcpy(h[40..56], &vault.keyCheck(self.key.?, self.salt));
        return h;
    }

    fn adoptSealedHeader(self: *Log, h: [sealed_header_len]u8) OpenError!void {
        if (h[8] != sealed_format_version) return error.UnsupportedFormatVersion;
        if (h[9] != @intFromEnum(vault.Cipher.xchacha20_poly1305)) return error.UnsupportedCipher;
        self.kdf = @enumFromInt(h[10]);
        switch (self.kdf) {
            .raw, .argon2id => {},
            else => return error.UnsupportedKdf,
        }
        self.kdf_params = .{
            .p = h[11],
            .t = std.mem.readInt(u32, h[12..16], .little),
            .m_kib = std.mem.readInt(u32, h[16..20], .little),
        };
        self.salt = h[24..40].*;

        if (!self.options.secret.given()) return error.KeyRequired;
        const k = try self.resolveKey();
        // Before a single record is touched, so "wrong key" is never reported
        // as "corrupt log" — and so a tag failure LATER means what it says.
        if (!vault.checkMatches(k, self.salt, h[40..56].*)) return error.WrongKey;
        self.key = k;
    }

    fn resolveKey(self: *Log) OpenError!vault.Key {
        return self.options.secret.resolve(
            self.allocator,
            self.io,
            self.salt,
            self.kdf_params,
        ) catch |e| switch (e) {
            error.KeyRequired => error.KeyRequired,
            error.OutOfMemory => error.OutOfMemory,
            else => error.KeyDerivationFailed,
        };
    }

    /// The associated data binding a sealed record to its place.
    ///
    /// Position and file identity. The chain, which is inside the sealed
    /// bytes, binds the record to its PREDECESSOR; this binds it to an offset
    /// in one particular file, so a record cannot be slid along the file or
    /// lifted into another realm's log that shares the key.
    fn sealedAad(self: *const Log, offset: u64, sealed_len: u32) [12 + vault.salt_len]u8 {
        var aad: [12 + vault.salt_len]u8 = undefined;
        std.mem.writeInt(u64, aad[0..8], offset, .little);
        std.mem.writeInt(u32, aad[8..12], sealed_len, .little);
        @memcpy(aad[12..], &self.salt);
        return aad;
    }

    /// Insert a decoded record into both indexes, or count it as a duplicate.
    ///
    /// Shared by the cleartext and the sealed parse so the de-duplication
    /// rule, the `next_seq` watermark and the entry layout cannot drift apart
    /// between two copies of the same loop.
    fn indexRecord(self: *Log, o: Op, payload_at: usize, len: u32) std.mem.Allocator.Error!void {
        const key: OpKey = .{ .device = o.device.raw, .dev_seq = o.dev_seq };
        if (self.index.get(key) != null) {
            self.recovery.duplicate_records += 1;
            return;
        }
        try self.index.put(self.allocator, key, o.seq);
        try self.entries.append(self.allocator, .{
            .seq = o.seq,
            .offset = payload_at,
            .len = len,
        });
        if (o.seq >= self.next_seq) self.next_seq = o.seq + 1;
    }

    /// How many records the image holds, by following the length fields and
    /// nothing else.
    ///
    /// No CRC, no chain, no decode — so this is a pointer chase over the
    /// file rather than a second parse, and it stops on exactly the same two
    /// conditions the real loop stops on (a zero length, or a payload running
    /// past the end), which is what keeps it from over-counting a torn tail.
    /// A record the real pass then REJECTS on its checksum or chain only
    /// makes the reservation slightly too large, which is harmless.
    fn countRecords(buf: []const u8) usize {
        var at: usize = file_header_len;
        var n: usize = 0;
        while (at + record_header_len <= buf.len) {
            const len = std.mem.readInt(u32, buf[at..][0..4], .little);
            const payload_at = at + record_header_len;
            if (len == 0 or payload_at + len > buf.len) break;
            n += 1;
            at = payload_at + len;
        }
        return n;
    }

    /// Walk the records, build both indexes, and drop a torn or corrupt tail.
    fn parsePlain(self: *Log) OpenError!void {
        const buf = self.bytes.items;
        if (buf.len < file_header_len) return error.NotAnOplog;
        if (!std.mem.eql(u8, buf[0..8], magic)) return error.NotAnOplog;
        if (buf[8] != format_version) return error.UnsupportedFormatVersion;

        // Size both indexes once, instead of letting them double their way up.
        // A profile of a 500k-op open put ~39% of the whole parse in
        // `indexRecord`, and most of THAT in the op-id map's `grow` —
        // rehashing every key already inserted, log n times over.
        //
        // The count comes from `countRecords`, a walk of the length fields
        // only. Estimating it from the file size instead was tried and
        // REVERTED: dividing by a conservative minimum record size
        // over-counted by ~4x on an ordinary log, which bought 6% of open
        // time and cost 77% more peak RSS (95 -> 168 MiB on a 47 MB log).
        // On a device, resident memory is the binding constraint, so an
        // exact count from a cheap second pass is the better trade.
        const est = @min(countRecords(buf), max_reserved_records);
        try self.entries.ensureTotalCapacity(self.allocator, est);
        try self.index.ensureTotalCapacity(self.allocator, @intCast(est));

        var at: usize = file_header_len;
        var chain: u64 = 0;
        var good_end: usize = file_header_len;
        // Set when the parse stopped at a record that was entirely present and
        // still did not verify. `null` means the stop was a short tail, which
        // is what a crash mid-append leaves behind.
        var corrupt_at: ?usize = null;

        while (at + record_header_len <= buf.len) {
            const len = std.mem.readInt(u32, buf[at..][0..4], .little);
            const crc = std.mem.readInt(u32, buf[at + 4 ..][0..4], .little);
            const claimed_chain = std.mem.readInt(u64, buf[at + 8 ..][0..8], .little);

            const payload_at = at + record_header_len;
            // A length pointing past the end is the signature of a torn write:
            // the header landed, the payload did not.
            if (len == 0 or payload_at + len > buf.len) break;
            const payload = buf[payload_at..][0..len];

            if (std.hash.Crc32.hash(payload) != crc) {
                corrupt_at = at;
                break;
            }
            const expect_chain = chainOf(chain, payload);
            // The chain is checked at OPEN, not only by `verify`: a replica
            // must not serve a history it can already see has been edited.
            if (claimed_chain != expect_chain) {
                corrupt_at = at;
                break;
            }

            const o = op_mod.Op.decode(payload) catch {
                corrupt_at = at;
                break;
            };

            try self.indexRecord(o, payload_at, len);

            chain = expect_chain;
            at = payload_at + len;
            good_end = at;
        }

        self.chain = chain;

        if (corrupt_at) |bad| {
            self.recovery.corrupt_at_offset = bad;
            self.recovery.corrupt_tail_bytes = buf.len - bad;
            // READ-ONLY still opens, with the good prefix in `entries` and the
            // damaged bytes left in `bytes`, so `verify` can report on them and
            // an operator can see exactly what is at stake. APPEND-MODE
            // refuses: the only repair available here is truncation, and
            // truncating intact history is not a decision a tool makes on an
            // operator's behalf as a side effect of some unrelated write.
            // `hkm sync verify --repair` is the deliberate way to do it.
            if (!self.options.read_only) return error.LogCorrupt;
            return;
        }

        if (good_end != buf.len) {
            self.recovery.dropped_bytes = buf.len - good_end;
            self.unrepaired_tail_bytes = self.recovery.dropped_bytes;
            // READ-ONLY KEEPS THE BAD BYTES, in memory as well as on disk.
            // Shrinking the buffer here would hide the damage from `verify`,
            // which walks these bytes to produce its report — the diagnostic
            // would then have destroyed its own evidence and called the log
            // clean. Only the appendable path trims, and it trims both the
            // buffer and the file so the next append does not write after a
            // hole.
            if (!self.options.read_only) {
                self.bytes.shrinkRetainingCapacity(good_end);
                try self.file.setLength(self.io, good_end);
                self.disk_len = good_end;
                self.unrepaired_tail_bytes = 0;
                if (self.options.sync == .always) try self.file.sync(self.io);
            }
        }
    }

    /// Read an encrypted file and turn it into the cleartext image, in ONE
    /// buffer.
    ///
    /// The file is read into `bytes` and rewritten in place, because the image
    /// is always shorter: the header sheds 32 bytes and every record sheds
    /// `sealed_record_overhead`. So the write cursor starts 32 bytes behind
    /// the read cursor and falls a further 44 bytes behind per record — it can
    /// never overtake, and the assertion in the loop says so. The alternative,
    /// a raw copy alongside the image, would want a gigabyte resident to open
    /// a log at the 512 MiB ceiling.
    fn readAndParseSealed(self: *Log, size: usize) OpenError!void {
        try self.bytes.resize(self.allocator, size);
        const got = try self.file.readPositionalAll(self.io, self.bytes.items, 0);
        self.bytes.shrinkRetainingCapacity(got);
        self.disk_len = got;
        try self.parseSealed();
    }

    fn parseSealed(self: *Log) OpenError!void {
        const key = self.key.?;
        const buf = self.bytes.items;

        // One record's cleartext. The AEAD may not decrypt into memory that
        // overlaps its own ciphertext, and for a large record the destination
        // inside `buf` does overlap the source — so the cleartext lands here
        // and is copied into place.
        var scratch: std.ArrayList(u8) = .empty;
        defer scratch.deinit(self.allocator);

        // The image header. A cleartext log's own, so that nothing downstream
        // — `verify`, compaction, an entry offset — can tell the difference.
        @memset(buf[0..file_header_len], 0);
        @memcpy(buf[0..8], magic);
        buf[8] = format_version;

        var read_at: usize = sealed_header_len;
        var write_at: usize = file_header_len;
        var chain: u64 = 0;
        var good_disk_end: usize = sealed_header_len;
        var corrupt_at: ?usize = null;

        while (read_at + sealed_len_prefix <= buf.len) {
            const sealed_len = std.mem.readInt(u32, buf[read_at..][0..4], .little);
            const body_at = read_at + sealed_len_prefix;
            // Too short to hold even an empty record, or claiming more bytes
            // than the file has: the length prefix landed and the body did
            // not. A torn tail, exactly as in a cleartext log.
            if (sealed_len <= vault.overhead + record_header_len or
                body_at + sealed_len > buf.len)
            {
                break;
            }
            const clear_len = sealed_len - vault.overhead;
            const payload_len: u32 = @intCast(clear_len - record_header_len);

            try scratch.resize(self.allocator, clear_len);
            const aad = self.sealedAad(read_at, sealed_len);
            vault.unseal(key, buf[body_at..][0..sealed_len], &aad, scratch.items) catch {
                // The key already matched the header's check value, so this is
                // not a wrong key and it is not a crash. These bytes were
                // edited — in the record, in its length prefix, or in its
                // position.
                corrupt_at = read_at;
                break;
            };

            const len = std.mem.readInt(u32, scratch.items[0..4], .little);
            const crc = std.mem.readInt(u32, scratch.items[4..8], .little);
            const claimed_chain = std.mem.readInt(u64, scratch.items[8..16], .little);
            const payload = scratch.items[record_header_len..];

            // Belt and braces behind the tag: a record that authenticated but
            // disagrees with itself means this code wrote it wrongly, not that
            // somebody attacked it. Still refuse to serve it.
            if (len != payload_len or std.hash.Crc32.hash(payload) != crc) {
                corrupt_at = read_at;
                break;
            }
            const expect_chain = chainOf(chain, payload);
            if (claimed_chain != expect_chain) {
                corrupt_at = read_at;
                break;
            }
            const o = op_mod.Op.decode(payload) catch {
                corrupt_at = read_at;
                break;
            };

            const next_read = body_at + sealed_len;
            // The write never reaches into bytes that have not been read.
            std.debug.assert(write_at + clear_len <= next_read);
            @memcpy(buf[write_at..][0..clear_len], scratch.items);
            try self.indexRecord(o, write_at + record_header_len, len);

            chain = expect_chain;
            write_at += clear_len;
            read_at = next_read;
            good_disk_end = read_at;
        }

        self.chain = chain;
        // The image holds the good prefix and nothing else: a record that did
        // not authenticate was never written into it, so — unlike a cleartext
        // log — there is no damaged tail here for `verify` to walk. That is
        // why `verify` reads `recovery` for an encrypted log.
        self.bytes.shrinkRetainingCapacity(write_at);

        if (corrupt_at) |bad| {
            self.recovery.corrupt_at_offset = bad;
            self.recovery.corrupt_tail_bytes = self.disk_len - bad;
            if (!self.options.read_only) return error.LogCorrupt;
            return;
        }

        if (good_disk_end != self.disk_len) {
            self.recovery.dropped_bytes = self.disk_len - good_disk_end;
            self.unrepaired_tail_bytes = self.recovery.dropped_bytes;
            if (!self.options.read_only) {
                try self.file.setLength(self.io, good_disk_end);
                self.disk_len = good_disk_end;
                self.unrepaired_tail_bytes = 0;
                if (self.options.sync == .always) try self.file.sync(self.io);
            }
        }
    }

    fn deinitBuffers(self: *Log) void {
        self.seal_buf.deinit(self.allocator);
        self.bytes.deinit(self.allocator);
        self.entries.deinit(self.allocator);
        self.index.deinit(self.allocator);
    }

    pub fn close(self: *Log) void {
        self.file.close(self.io);
        self.deinitBuffers();
        self.* = undefined;
    }

    pub fn count(self: *const Log) usize {
        return self.entries.items.len;
    }

    pub fn lastSeq(self: *const Log) u64 {
        return self.next_seq - 1;
    }

    pub fn sizeBytes(self: *const Log) usize {
        return self.bytes.items.len;
    }

    pub fn has(self: *const Log, device: ids.DeviceId, dev_seq: u64) bool {
        return self.index.contains(.{ .device = device.raw, .dev_seq = dev_seq });
    }

    /// Append one op, assigning it the next sequence number.
    ///
    /// Already present (by op id), it is NOT written again and the existing
    /// sequence comes back. That is the whole of the exactly-once story: the
    /// transport may repeat itself as much as it likes.
    pub fn append(self: *Log, o: Op) AppendError!AppendResult {
        if (self.options.read_only) return error.ReadOnlyLog;
        try o.validate();

        const key: OpKey = .{ .device = o.device.raw, .dev_seq = o.dev_seq };
        if (self.index.get(key)) |seq| return .{ .seq = seq, .appended = false };

        var stamped = o;
        stamped.seq = self.next_seq;

        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(self.allocator);
        try stamped.encodeInto(self.allocator, &payload);

        const chain = chainOf(self.chain, payload.items);
        var header: [record_header_len]u8 = undefined;
        std.mem.writeInt(u32, header[0..4], @intCast(payload.items.len), .little);
        std.mem.writeInt(u32, header[4..8], std.hash.Crc32.hash(payload.items), .little);
        std.mem.writeInt(u64, header[8..16], chain, .little);

        const offset = self.bytes.items.len;
        const clear_len = record_header_len + payload.items.len;
        // The ceiling is on the FILE, not the image: it exists to stop a log
        // growing past what the open path will read back, and on an encrypted
        // log the file is the larger of the two.
        const disk_cost = clear_len + if (self.encrypted()) sealed_record_overhead else 0;
        if (self.disk_len + disk_cost > self.options.max_bytes) {
            return error.LogFull;
        }

        // Memory first: a failed allocation must not leave a record on disk
        // that the in-memory index does not know about.
        try self.bytes.appendSlice(self.allocator, &header);
        try self.bytes.appendSlice(self.allocator, payload.items);
        errdefer self.bytes.shrinkRetainingCapacity(offset);

        if (self.key) |k| {
            const sealed_len: u32 = @intCast(clear_len + vault.overhead);
            try self.seal_buf.resize(self.allocator, sealed_len_prefix + sealed_len);
            const framed = self.seal_buf.items;
            std.mem.writeInt(u32, framed[0..4], sealed_len, .little);
            // The offset in the associated data is the offset actually written
            // to, so a record that is moved will not open.
            const aad = self.sealedAad(self.disk_len, sealed_len);
            vault.seal(
                self.io,
                k,
                self.bytes.items[offset..],
                &aad,
                framed[sealed_len_prefix..],
            );
            try self.file.writePositionalAll(self.io, framed, self.disk_len);
            self.disk_len += framed.len;
        } else {
            try self.file.writePositionalAll(self.io, self.bytes.items[offset..], offset);
            self.disk_len = self.bytes.items.len;
        }
        if (self.options.sync == .always) try self.file.sync(self.io);

        try self.index.put(self.allocator, key, stamped.seq);
        try self.entries.append(self.allocator, .{
            .seq = stamped.seq,
            .offset = offset + record_header_len,
            .len = @intCast(payload.items.len),
        });
        self.chain = chain;
        self.next_seq += 1;

        return .{ .seq = stamped.seq, .appended = true };
    }

    /// Append many ops with ONE fsync at the end.
    ///
    /// The fsync is the expensive part of an append — milliseconds, against
    /// microseconds for the write — so a push of 500 ops that fsyncs 500 times
    /// is two orders of magnitude slower than it needs to be. Batching is
    /// still crash-safe: a batch interrupted half way leaves a prefix of valid
    /// records plus a torn tail, which is exactly what recovery handles.
    pub fn appendBatch(self: *Log, ops: []const Op, accepted_seqs: ?[]u64) AppendError!BatchResult {
        if (self.options.read_only) return error.ReadOnlyLog;
        const saved_sync = self.options.sync;
        self.options.sync = .never;
        defer self.options.sync = saved_sync;

        var result: BatchResult = .{};
        // Written to by the loop and read by the defer, so a batch that fails
        // part way still flushes the records it did write. Without this, an
        // interrupted batch left bytes in the page cache that no later call
        // would ever flush: the sender's retry deduplicates every op, reports
        // success, and the writes are one power cut from gone.
        var wrote_any = false;
        errdefer if (saved_sync == .always and wrote_any) self.file.sync(self.io) catch {};

        for (ops, 0..) |o, i| {
            const r = try self.append(o);
            if (accepted_seqs) |out| out[i] = r.seq;
            if (r.appended) {
                result.appended += 1;
                wrote_any = true;
            } else result.duplicates += 1;
        }

        if (saved_sync == .always and wrote_any) try self.file.sync(self.io);
        return result;
    }

    pub const BatchResult = struct { appended: usize = 0, duplicates: usize = 0 };

    pub fn opAt(self: *const Log, entry: Entry) op_mod.DecodeError!Op {
        return Op.decode(self.bytes.items[@intCast(entry.offset)..][0..entry.len]);
    }

    /// Index of the first entry with `seq > since`.
    ///
    /// Entries are appended in increasing sequence order, so this is a binary
    /// search rather than a scan. It matters because a long poll asks this
    /// question every poll interval for every connection: a linear scan from
    /// the start of a 200k-op log, 20 times a second, per device, is the
    /// difference between a server that idles and one that burns a core doing
    /// nothing. Compaction rewrites the log in order, so the invariant holds
    /// after it too.
    pub fn firstAfter(self: *const Log, since: u64) usize {
        if (since == 0) return 0;
        var lo: usize = 0;
        var hi: usize = self.entries.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.entries.items[mid].seq <= since) lo = mid + 1 else hi = mid;
        }
        return lo;
    }

    /// Ops with `seq > since`, up to `limit`, duplicated into `arena`.
    ///
    /// Duplicated because the caller outlives the lock we are under and the
    /// buffer can move; the arena is the caller's request scope.
    pub fn collectSince(
        self: *const Log,
        arena: std.mem.Allocator,
        since: u64,
        limit: usize,
        filter: Filter,
    ) ![]Op {
        var out: std.ArrayList(Op) = .empty;
        errdefer out.deinit(arena);
        for (self.entries.items[self.firstAfter(since)..]) |e| {
            if (out.items.len >= limit) break;
            const o = self.opAt(e) catch continue;
            if (!filter.matches(o)) continue;
            try out.append(arena, try o.dupe(arena));
        }
        return out.toOwnedSlice(arena);
    }

    /// Every op touching one document, for a materialise.
    ///
    /// Scoped by PARTITION as well as by collection and document id, because
    /// the three together are what identifies a document. Folding across
    /// partitions mixed two tenants' values into one answer and let either of
    /// them read the other's.
    pub fn collectDoc(
        self: *const Log,
        arena: std.mem.Allocator,
        partition: []const u8,
        collection: []const u8,
        doc: []const u8,
    ) ![]Op {
        var out: std.ArrayList(Op) = .empty;
        errdefer out.deinit(arena);
        for (self.entries.items) |e| {
            const o = self.opAt(e) catch continue;
            if (!std.mem.eql(u8, o.partition, partition)) continue;
            if (!std.mem.eql(u8, o.collection, collection)) continue;
            if (!std.mem.eql(u8, o.doc, doc)) continue;
            try out.append(arena, try o.dupe(arena));
        }
        return out.toOwnedSlice(arena);
    }

    pub const Verification = struct {
        records: usize = 0,
        ok: bool = true,
        /// Sequence number of the first bad record, when there is one.
        failed_at_seq: ?u64 = null,
        reason: []const u8 = "",
        /// Bytes of an INCOMPLETE trailing record.
        ///
        /// Reported separately from `ok`, because the two mean different
        /// things to whoever is reading the report. A torn tail is what a
        /// crash during an append looks like: every complete record before it
        /// is intact, the partial one was never a complete op, and the next
        /// write trims it. A checksum or chain failure INSIDE the log is not
        /// recoverable and is not expected to happen — conflating the two
        /// would either cry corruption at every power cut or shrug at real
        /// tampering.
        torn_tail_bytes: u64 = 0,
    };

    /// Re-check every CRC and re-derive the whole chain from zero.
    ///
    /// `open` already does this, so this is not redundant work for a freshly
    /// opened log — it is the operator-facing form of it, with a report. It
    /// exists separately because `verify` must be runnable against a log the
    /// process is NOT otherwise going to accept.
    pub fn verify(self: *const Log) Verification {
        var v = self.verifyImage();
        if (!self.encrypted()) return v;
        // An encrypted log's image holds ONLY records that authenticated, so
        // the walk above cannot see damage on the disk — a record that failed
        // its tag was never put into the image to be walked. `parse` is what
        // saw it, and this is where that gets reported.
        if (self.recovery.corrupt_at_offset != null) {
            v.ok = false;
            // Deliberately not reported: which op it was. A record that does
            // not authenticate does not decode, so there is no sequence number
            // to name, and inventing one would be a guess.
            v.failed_at_seq = null;
            v.reason = "a record failed its authentication tag — the file was edited";
        } else if (self.unrepaired_tail_bytes > 0) {
            v.torn_tail_bytes = self.unrepaired_tail_bytes;
            v.reason = "the last record is incomplete — this replica died mid-append";
        }
        return v;
    }

    fn verifyImage(self: *const Log) Verification {
        var v: Verification = .{};
        var chain: u64 = 0;
        var at: usize = file_header_len;
        const buf = self.bytes.items;

        while (at + record_header_len <= buf.len) {
            const len = std.mem.readInt(u32, buf[at..][0..4], .little);
            const crc = std.mem.readInt(u32, buf[at + 4 ..][0..4], .little);
            const claimed = std.mem.readInt(u64, buf[at + 8 ..][0..8], .little);
            const payload_at = at + record_header_len;
            if (len == 0 or payload_at + len > buf.len) {
                // An incomplete record at the END of the file: a torn tail.
                v.torn_tail_bytes = buf.len - at;
                v.reason = "the last record is incomplete — this replica died mid-append";
                return v;
            }
            const payload = buf[payload_at..][0..len];
            const o = Op.decode(payload) catch {
                v.ok = false;
                v.reason = "record does not decode as an op";
                return v;
            };
            if (std.hash.Crc32.hash(payload) != crc) {
                v.ok = false;
                v.failed_at_seq = o.seq;
                v.reason = "checksum mismatch — the record's bytes changed";
                return v;
            }
            chain = chainOf(chain, payload);
            if (claimed != chain) {
                v.ok = false;
                v.failed_at_seq = o.seq;
                v.reason = "chain mismatch — a record was inserted, removed or rewritten";
                return v;
            }
            v.records += 1;
            at = payload_at + len;
        }
        if (at != buf.len) {
            // Fewer bytes than even a record header: still a torn tail.
            v.torn_tail_bytes = buf.len - at;
            v.reason = "trailing bytes shorter than a record header";
        }
        return v;
    }
};

/// What a log's header says, read WITHOUT opening the log.
///
/// Sixty-four bytes, one open and one read. `hkm sync key show` asks "is this
/// realm encrypted, and does my key open it" — answering that by opening the
/// store would read the whole oplog into memory, up to half a gigabyte, to
/// print two lines. It also has to work when the answer is "and your key is
/// wrong", which an open cannot do without failing.
pub const Info = struct {
    encrypted: bool,
    /// Bytes on disk.
    size: u64,
    cipher: vault.Cipher = .xchacha20_poly1305,
    kdf: vault.Kdf = .raw,
    kdf_params: vault.KdfParams = .default,
    salt: [vault.salt_len]u8 = @splat(0),
    key_check: [vault.check_len]u8 = @splat(0),

    /// Whether `secret` is the key this log was written with. False for a
    /// cleartext log whatever is passed, and for a secret that resolves but
    /// does not match.
    pub fn opensWith(
        self: Info,
        allocator: std.mem.Allocator,
        io: Io,
        secret: vault.Secret,
    ) bool {
        if (!self.encrypted) return false;
        const k = secret.resolve(allocator, io, self.salt, self.kdf_params) catch return false;
        return vault.checkMatches(k, self.salt, self.key_check);
    }
};

pub fn inspect(io: Io, path: []const u8) !Info {
    const f = try Dir.cwd().openFile(io, path, .{ .mode = .read_only });
    defer f.close(io);
    const size = try f.length(io);
    var h: [sealed_header_len]u8 = @splat(0);
    const want = @min(h.len, @as(usize, @intCast(size)));
    if (want < file_header_len) return error.NotAnOplog;
    const got = try f.readPositionalAll(io, h[0..want], 0);
    if (got < file_header_len) return error.NotAnOplog;

    if (std.mem.eql(u8, h[0..8], magic)) return .{ .encrypted = false, .size = size };
    if (!std.mem.eql(u8, h[0..8], sealed_magic)) return error.NotAnOplog;
    if (got < sealed_header_len) return error.NotAnOplog;
    if (h[8] != sealed_format_version) return error.UnsupportedFormatVersion;
    return .{
        .encrypted = true,
        .size = size,
        .cipher = @enumFromInt(h[9]),
        .kdf = @enumFromInt(h[10]),
        .kdf_params = .{
            .p = h[11],
            .t = std.mem.readInt(u32, h[12..16], .little),
            .m_kib = std.mem.readInt(u32, h[16..20], .little),
        },
        .salt = h[24..40].*,
        .key_check = h[40..56].*,
    };
}

/// Truncate a damaged log to its last verified record.
///
/// Deliberately NOT part of `open`. Append-mode open refuses a corrupt log
/// precisely because the only repair available is to throw away everything
/// behind the damage, and that is a decision with a price: an operator should
/// be told the number of records and bytes at stake and then say yes. This is
/// the function behind `hkm sync verify --repair`, and the only caller.
pub fn repairTruncate(io: Io, path: []const u8, keep_bytes: u64) !void {
    const f = try Dir.cwd().createFile(io, path, .{ .read = true, .truncate = false });
    defer f.close(io);
    try f.setLength(io, keep_bytes);
    try f.sync(io);
}

/// What a pull or a subscription is allowed to see.
///
/// Empty fields mean "no restriction". The filter is applied on the SERVER
/// side of a pull, not on the device, because it is also the access-control
/// boundary: a device subscribed to one partition must not receive another's
/// ops at all, rather than receive and discard them.
pub const Filter = struct {
    /// The scope to match. Empty is the whole realm.
    partition: []const u8 = "",
    /// Match every scope BENEATH `partition` as well as `partition` itself.
    ///
    /// This is what makes one subscription cover many rooms: a phone with a
    /// project open pulls `acme.clinic-ui` deep and receives every room in it,
    /// including rooms created after it subscribed. Without it a device has to
    /// hold a list of rooms and keep that list in step with the server, and
    /// every gap in the list is a change it silently never receives.
    deep: bool = false,
    collection: []const u8 = "",
    /// Exclude ops the asking device itself wrote — it already has them, and
    /// echoing them back doubles every sync's traffic.
    exclude_device: ?ids.DeviceId = null,

    pub fn matches(self: Filter, o: Op) bool {
        if (self.deep) {
            if (!scope_mod.covers(self.partition, o.partition)) return false;
        } else if (self.partition.len != 0 and !std.mem.eql(u8, self.partition, o.partition)) {
            return false;
        }
        if (self.collection.len != 0 and !std.mem.eql(u8, self.collection, o.collection)) return false;
        if (self.exclude_device) |d| if (d.eql(o.device)) return false;
        return true;
    }
};

fn chainOf(previous: u64, payload: []const u8) u64 {
    return std.hash.Wyhash.hash(previous, payload);
}

// ───────────────────────────── tests ─────────────────────────────

const testing = std.testing;

/// A scratch directory under the system temp dir, removed on deinit.
const TempDir = struct {
    io: Io,
    path: []const u8,
    allocator: std.mem.Allocator,

    fn create(allocator: std.mem.Allocator, io: Io, tag: []const u8) !TempDir {
        var seed: [8]u8 = undefined;
        io.random(&seed);
        const path = try std.fmt.allocPrint(allocator, "/tmp/hkm-sync-test-{s}-{x}", .{
            tag, std.mem.readInt(u64, &seed, .little),
        });
        try Dir.cwd().createDirPath(io, path);
        return .{ .io = io, .path = path, .allocator = allocator };
    }

    fn join(self: TempDir, name: []const u8) ![]const u8 {
        return std.fs.path.join(self.allocator, &.{ self.path, name });
    }

    fn deinit(self: *TempDir) void {
        var d = Dir.cwd().openDir(self.io, self.path, .{ .iterate = true }) catch {
            self.allocator.free(self.path);
            return;
        };
        var it = d.iterate();
        while (it.next(self.io) catch null) |e| {
            d.deleteFile(self.io, e.name) catch {};
        }
        d.close(self.io);
        Dir.cwd().deleteDir(self.io, self.path) catch {};
        self.allocator.free(self.path);
    }
};

fn testOp(device: u64, dev_seq: u64, wall: u64, path: []const u8, v: i64) Op {
    return .{
        .device = .{ .raw = device },
        .dev_seq = dev_seq,
        .hlc = .{ .wall = wall, .counter = 0 },
        .kind = .set,
        .collection = "c",
        .doc = "d",
        .path = path,
        .value = .{ .int = v },
    };
}

test "a log survives close and reopen" {
    const a = testing.allocator;
    var threaded: Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = try TempDir.create(a, io, "reopen");
    defer tmp.deinit();
    const path = try tmp.join("oplog.hkml");
    defer a.free(path);

    {
        var log = try Log.open(a, io, path, .{});
        defer log.close();
        for (1..6) |i| {
            const r = try log.append(testOp(1, i, 1000 + i, "f", @intCast(i)));
            try testing.expect(r.appended);
            try testing.expectEqual(i, r.seq);
        }
        try testing.expectEqual(@as(usize, 5), log.count());
    }

    var log = try Log.open(a, io, path, .{});
    defer log.close();
    try testing.expectEqual(@as(usize, 5), log.count());
    try testing.expectEqual(@as(u64, 5), log.lastSeq());
    try testing.expectEqual(@as(u64, 0), log.recovery.dropped_bytes);
    try testing.expect(log.verify().ok);
    // Sequence numbers continue where they left off, so a cursor held by a
    // device across a server restart still means what it meant.
    const r = try log.append(testOp(1, 99, 2000, "f", 9));
    try testing.expectEqual(@as(u64, 6), r.seq);
}

test "re-appending the same op id is a no-op, not a duplicate" {
    const a = testing.allocator;
    var threaded: Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = try TempDir.create(a, io, "dedupe");
    defer tmp.deinit();
    const path = try tmp.join("oplog.hkml");
    defer a.free(path);

    var log = try Log.open(a, io, path, .{ .sync = .never });
    defer log.close();

    const first = try log.append(testOp(7, 1, 1000, "f", 1));
    // The device never heard the acknowledgement and sent it again — twice.
    const again = try log.append(testOp(7, 1, 1000, "f", 1));
    const third = try log.append(testOp(7, 1, 9999, "f", 42));

    try testing.expect(first.appended);
    try testing.expect(!again.appended);
    try testing.expect(!third.appended);
    try testing.expectEqual(first.seq, again.seq);
    try testing.expectEqual(@as(usize, 1), log.count());
    try testing.expect(log.has(.{ .raw = 7 }, 1));
    try testing.expect(!log.has(.{ .raw = 7 }, 2));
}

test "a torn tail is dropped and the rest of the log is kept" {
    const a = testing.allocator;
    var threaded: Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = try TempDir.create(a, io, "torn");
    defer tmp.deinit();
    const path = try tmp.join("oplog.hkml");
    defer a.free(path);

    {
        var log = try Log.open(a, io, path, .{ .sync = .never });
        defer log.close();
        for (1..4) |i| _ = try log.append(testOp(1, i, 1000 + i, "f", @intCast(i)));
    }

    // Simulate the power going out mid-append: a header and part of a payload.
    {
        const f = try Dir.cwd().createFile(io, path, .{ .read = true, .truncate = false });
        defer f.close(io);
        const end = try f.length(io);
        var junk: [20]u8 = @splat(0xAB);
        std.mem.writeInt(u32, junk[0..4], 4096, .little); // a length that cannot be there
        try f.writePositionalAll(io, &junk, end);
    }

    // Read-only first: the diagnostic sees the damage and names it a torn
    // tail rather than corruption, and does not repair it.
    {
        var ro = try Log.open(a, io, path, .{ .read_only = true });
        defer ro.close();
        const v = ro.verify();
        try testing.expect(v.ok);
        try testing.expectEqual(@as(u64, 20), v.torn_tail_bytes);
        try testing.expectEqual(@as(usize, 3), v.records);
    }

    var log = try Log.open(a, io, path, .{ .sync = .never });
    defer log.close();
    try testing.expectEqual(@as(usize, 3), log.count());
    try testing.expectEqual(@as(u64, 20), log.recovery.dropped_bytes);
    // Opened for writing, the tail is gone and the log verifies clean.
    const after = log.verify();
    try testing.expect(after.ok);
    try testing.expectEqual(@as(u64, 0), after.torn_tail_bytes);
    // The repair reached the disk: reopening finds nothing left to drop.
    var again = try Log.open(a, io, path, .{ .sync = .never });
    defer again.close();
    try testing.expectEqual(@as(u64, 0), again.recovery.dropped_bytes);
}

test "rewriting a record in place is detected" {
    const a = testing.allocator;
    var threaded: Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = try TempDir.create(a, io, "tamper");
    defer tmp.deinit();
    const path = try tmp.join("oplog.hkml");
    defer a.free(path);

    var offsets: [3]u64 = undefined;
    {
        var log = try Log.open(a, io, path, .{ .sync = .never });
        defer log.close();
        for (1..4) |i| _ = try log.append(testOp(1, i, 1000 + i, "f", @intCast(i)));
        for (log.entries.items, 0..) |e, i| offsets[i] = e.offset;
    }

    // Flip a byte INSIDE the second record's payload, then fix its CRC — the
    // tamper a mutable database file would simply accept.
    {
        const f = try Dir.cwd().createFile(io, path, .{ .read = true, .truncate = false });
        defer f.close(io);
        const size: usize = @intCast(try f.length(io));
        const buf = try a.alloc(u8, size);
        defer a.free(buf);
        _ = try f.readPositionalAll(io, buf, 0);

        const rec_at: usize = @intCast(offsets[1]);
        const len = std.mem.readInt(u32, buf[rec_at - record_header_len ..][0..4], .little);
        const payload = buf[rec_at..][0..len];
        payload[payload.len - 1] ^= 0xFF;
        std.mem.writeInt(u32, buf[rec_at - record_header_len + 4 ..][0..4], std.hash.Crc32.hash(payload), .little);
        try f.writePositionalAll(io, buf, 0);
    }

    // Read-only, so the diagnostic does not repair what it was asked to report.
    var log = try Log.open(a, io, path, .{ .read_only = true });
    defer log.close();
    const v = log.verify();
    try testing.expect(!v.ok);
    try testing.expectEqualStrings("chain mismatch — a record was inserted, removed or rewritten", v.reason);
    try testing.expectEqual(@as(?u64, 2), v.failed_at_seq);
    // A tampered record is not served: open stopped at it.
    try testing.expectEqual(@as(usize, 1), log.count());
}

test "an encrypted log round-trips, and the file holds no cleartext" {
    const a = testing.allocator;
    var threaded: Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = try TempDir.create(a, io, "sealed");
    defer tmp.deinit();
    const path = try tmp.join("oplog.hkml");
    defer a.free(path);

    const key = vault.generate(io);
    const secret: vault.Secret = .{ .key = key };

    {
        var log = try Log.open(a, io, path, .{ .sync = .never, .secret = secret });
        defer log.close();
        try testing.expect(log.encrypted());
        var o = testOp(1, 1, 1000, "temperature", 39);
        o.collection = "observations";
        o.doc = "ward-4-bed-2";
        _ = try log.append(o);
        _ = try log.append(testOp(1, 2, 1001, "temperature", 41));
        try testing.expectEqual(@as(usize, 2), log.count());
        // The image is the SHORTER of the two: the file carries a 64-byte
        // header and 44 bytes of framing per record.
        try testing.expect(log.diskBytes() > log.sizeBytes());
        try testing.expectEqual(
            log.sizeBytes() + (sealed_header_len - file_header_len) + 2 * sealed_record_overhead,
            log.diskBytes(),
        );
    }

    // What is actually on the disk: no collection name, no document id, no
    // path, and the magic says which format it is.
    {
        const raw = try Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20));
        defer a.free(raw);
        try testing.expectEqualStrings(sealed_magic, raw[0..8]);
        try testing.expect(std.mem.indexOf(u8, raw, "observations") == null);
        try testing.expect(std.mem.indexOf(u8, raw, "ward-4-bed-2") == null);
        try testing.expect(std.mem.indexOf(u8, raw, "temperature") == null);
    }

    // Reopened with the key, every op is there and says what it said.
    {
        var log = try Log.open(a, io, path, .{ .sync = .never, .secret = secret });
        defer log.close();
        try testing.expectEqual(@as(usize, 2), log.count());
        const first = try log.opAt(log.entries.items[0]);
        try testing.expectEqualStrings("observations", first.collection);
        try testing.expectEqualStrings("ward-4-bed-2", first.doc);
        try testing.expectEqual(@as(i64, 39), first.value.int);
        try testing.expect(log.verify().ok);
        try testing.expectEqual(@as(usize, 2), log.verify().records);
    }
}

test "an encrypted log refuses the wrong key, and a missing one" {
    const a = testing.allocator;
    var threaded: Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = try TempDir.create(a, io, "wrongkey");
    defer tmp.deinit();
    const path = try tmp.join("oplog.hkml");
    defer a.free(path);

    const key = vault.generate(io);
    {
        var log = try Log.open(a, io, path, .{ .sync = .never, .secret = .{ .key = key } });
        defer log.close();
        _ = try log.append(testOp(1, 1, 1000, "f", 1));
    }

    // A wrong key is named as such, from the header's check value, before any
    // record is touched — not reported as a corrupt log.
    try testing.expectError(error.WrongKey, Log.open(a, io, path, .{
        .sync = .never,
        .secret = .{ .key = vault.generate(io) },
    }));
    // No key at all: the file is not opened as though it were cleartext.
    try testing.expectError(error.KeyRequired, Log.open(a, io, path, .{ .sync = .never }));
}

test "a cleartext log refuses a key rather than silently staying cleartext" {
    const a = testing.allocator;
    var threaded: Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = try TempDir.create(a, io, "notenc");
    defer tmp.deinit();
    const path = try tmp.join("oplog.hkml");
    defer a.free(path);

    {
        var log = try Log.open(a, io, path, .{ .sync = .never });
        defer log.close();
        _ = try log.append(testOp(1, 1, 1000, "f", 1));
        try testing.expect(!log.encrypted());
        // Cleartext: the image IS the file.
        try testing.expectEqual(@as(u64, log.sizeBytes()), log.diskBytes());
    }

    // THE IMPORTANT DIRECTION. A caller that passes a key believes its writes
    // are encrypted. Appending cleartext to a cleartext log and saying nothing
    // would make that belief false and leave no trace that it ever was.
    try testing.expectError(error.NotEncrypted, Log.open(a, io, path, .{
        .sync = .never,
        .secret = .{ .key = vault.generate(io) },
    }));
}

test "editing an encrypted record is detected, and does not pass as a crash" {
    const a = testing.allocator;
    var threaded: Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = try TempDir.create(a, io, "sealtamper");
    defer tmp.deinit();
    const path = try tmp.join("oplog.hkml");
    defer a.free(path);

    const key = vault.generate(io);
    const secret: vault.Secret = .{ .key = key };
    {
        var log = try Log.open(a, io, path, .{ .sync = .never, .secret = secret });
        defer log.close();
        for (1..4) |i| _ = try log.append(testOp(1, i, 1000 + i, "f", @intCast(i)));
    }

    // Flip one byte in the SECOND record's ciphertext. There is no CRC to
    // recompute and no chain to fix up: both are inside the sealed bytes.
    const second_at = sealed_header_len;
    {
        const f = try Dir.cwd().createFile(io, path, .{ .read = true, .truncate = false });
        defer f.close(io);
        const first_len = blk: {
            var lp: [4]u8 = undefined;
            _ = try f.readPositionalAll(io, &lp, second_at);
            break :blk std.mem.readInt(u32, &lp, .little);
        };
        const target = second_at + sealed_len_prefix + first_len + sealed_len_prefix + vault.nonce_len;
        var b: [1]u8 = undefined;
        _ = try f.readPositionalAll(io, &b, target);
        b[0] ^= 0x40;
        try f.writePositionalAll(io, &b, target);
    }

    // Read-only, so the diagnostic does not destroy its own evidence.
    {
        var ro = try Log.open(a, io, path, .{ .read_only = true, .secret = secret });
        defer ro.close();
        const v = ro.verify();
        try testing.expect(!v.ok);
        try testing.expectEqualStrings(
            "a record failed its authentication tag — the file was edited",
            v.reason,
        );
        // The good prefix is served and the damage is located, in DISK bytes,
        // which is what `verify --repair` truncates to.
        try testing.expectEqual(@as(usize, 1), ro.count());
        try testing.expectEqual(@as(?u64, null), v.failed_at_seq);
        try testing.expect(ro.recovery.corrupt_at_offset != null);
        try testing.expect(ro.recovery.corrupt_tail_bytes > 0);
    }

    // Opening for APPEND refuses. The only repair is truncation, and
    // truncating intact history is never a side effect here either.
    try testing.expectError(error.LogCorrupt, Log.open(a, io, path, .{
        .sync = .never,
        .secret = secret,
    }));
}

test "an encrypted log drops a torn tail and keeps going" {
    const a = testing.allocator;
    var threaded: Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = try TempDir.create(a, io, "sealtorn");
    defer tmp.deinit();
    const path = try tmp.join("oplog.hkml");
    defer a.free(path);

    const secret: vault.Secret = .{ .key = vault.generate(io) };
    {
        var log = try Log.open(a, io, path, .{ .sync = .never, .secret = secret });
        defer log.close();
        for (1..4) |i| _ = try log.append(testOp(1, i, 1000 + i, "f", @intCast(i)));
    }

    // The power goes out part way through sealing a record: a length prefix
    // claiming more bytes than arrived.
    {
        const f = try Dir.cwd().createFile(io, path, .{ .read = true, .truncate = false });
        defer f.close(io);
        const end = try f.length(io);
        var junk: [32]u8 = @splat(0xCD);
        std.mem.writeInt(u32, junk[0..4], 9999, .little);
        try f.writePositionalAll(io, &junk, end);
    }

    {
        var ro = try Log.open(a, io, path, .{ .read_only = true, .secret = secret });
        defer ro.close();
        const v = ro.verify();
        // A torn tail is NOT corruption: every complete record before it
        // authenticated, and the partial one was never an op.
        try testing.expect(v.ok);
        try testing.expectEqual(@as(u64, 32), v.torn_tail_bytes);
        try testing.expectEqual(@as(usize, 3), v.records);
    }

    var log = try Log.open(a, io, path, .{ .sync = .never, .secret = secret });
    defer log.close();
    try testing.expectEqual(@as(usize, 3), log.count());
    try testing.expectEqual(@as(u64, 32), log.recovery.dropped_bytes);
    // Trimmed on disk as well as in memory, so the next append does not write
    // after a hole — and the next open finds nothing left to drop.
    try testing.expectEqual(@as(u64, 0), log.unrepaired_tail_bytes);
    try testing.expect(log.verify().ok);
    try testing.expectEqual(@as(u64, 0), log.verify().torn_tail_bytes);
    // And it is still appendable afterwards.
    _ = try log.append(testOp(1, 9, 2000, "f", 9));
    try testing.expectEqual(@as(usize, 4), log.count());
}

test "a passphrase opens its own log and nothing else" {
    const a = testing.allocator;
    var threaded: Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = try TempDir.create(a, io, "sealphrase");
    defer tmp.deinit();
    const path = try tmp.join("oplog.hkml");
    defer a.free(path);

    {
        var log = try Log.open(a, io, path, .{
            .sync = .never,
            .secret = .{ .passphrase = "a long and unguessable thing" },
        });
        defer log.close();
        _ = try log.append(testOp(1, 1, 1000, "f", 7));
        // The salt and the cost are recorded in the file, not assumed, so the
        // defaults can be raised later without orphaning this log.
        try testing.expectEqual(vault.Kdf.argon2id, log.kdf);
    }

    {
        var log = try Log.open(a, io, path, .{
            .sync = .never,
            .secret = .{ .passphrase = "a long and unguessable thing" },
        });
        defer log.close();
        try testing.expectEqual(@as(usize, 1), log.count());
        try testing.expectEqual(@as(i64, 7), (try log.opAt(log.entries.items[0])).value.int);
    }

    try testing.expectError(error.WrongKey, Log.open(a, io, path, .{
        .sync = .never,
        .secret = .{ .passphrase = "a long and unguessable thinh" },
    }));
}

test "the ceiling counts the bytes the FILE will hold" {
    const a = testing.allocator;
    var threaded: Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = try TempDir.create(a, io, "sealfull");
    defer tmp.deinit();
    const path = try tmp.join("oplog.hkml");
    defer a.free(path);

    const secret: vault.Secret = .{ .key = vault.generate(io) };

    // Measure one record both ways: what it costs the image, and what it
    // costs the file.
    var image_cost: usize = 0;
    var file_after_one: u64 = 0;
    {
        var probe = try Log.open(a, io, path, .{ .sync = .never, .secret = secret });
        defer probe.close();
        _ = try probe.append(testOp(1, 1, 1000, "f", 1));
        image_cost = probe.sizeBytes() - file_header_len;
        file_after_one = probe.diskBytes();
    }
    try Dir.cwd().deleteFile(io, path);

    // A ceiling with room for a second record's CLEARTEXT and most of its
    // sealing, but not all of it. A ceiling that counted the image would let
    // this append through and leave a file larger than its own limit — which
    // the next open refuses with `LogTooLarge`, turning an accepted write into
    // a realm that will not reopen.
    const ceiling = file_after_one + image_cost + (sealed_record_overhead - 4);
    var log = try Log.open(a, io, path, .{
        .sync = .never,
        .secret = secret,
        .max_bytes = @intCast(ceiling),
    });
    _ = try log.append(testOp(1, 1, 1000, "f", 1));
    try testing.expectError(error.LogFull, log.append(testOp(1, 2, 1001, "f", 2)));
    const refused_at = log.diskBytes();
    log.close();

    // The invariant the ceiling exists to protect: whatever was accepted can
    // be read back under the same ceiling.
    try testing.expect(refused_at <= ceiling);
    var again = try Log.open(a, io, path, .{
        .sync = .never,
        .secret = secret,
        .max_bytes = @intCast(ceiling),
    });
    defer again.close();
    try testing.expectEqual(@as(usize, 1), again.count());
}

test "inspect reads the header without opening the log" {
    const a = testing.allocator;
    var threaded: Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = try TempDir.create(a, io, "inspect");
    defer tmp.deinit();
    const clear_path = try tmp.join("clear.hkml");
    defer a.free(clear_path);
    const sealed_path = try tmp.join("sealed.hkml");
    defer a.free(sealed_path);

    {
        var log = try Log.open(a, io, clear_path, .{ .sync = .never });
        defer log.close();
        _ = try log.append(testOp(1, 1, 1000, "f", 1));
    }
    const key = vault.generate(io);
    {
        var log = try Log.open(a, io, sealed_path, .{ .sync = .never, .secret = .{ .key = key } });
        defer log.close();
        _ = try log.append(testOp(1, 1, 1000, "f", 1));
    }

    const clear = try inspect(io, clear_path);
    try testing.expect(!clear.encrypted);
    // A cleartext log opens with no key, and not with one.
    try testing.expect(!clear.opensWith(a, io, .{ .key = key }));

    const sealed = try inspect(io, sealed_path);
    try testing.expect(sealed.encrypted);
    try testing.expectEqual(vault.Cipher.xchacha20_poly1305, sealed.cipher);
    try testing.expectEqual(vault.Kdf.raw, sealed.kdf);
    try testing.expect(sealed.size > 0);
    // The question `key show` asks, answered without reading a record — and
    // answerable even when the answer is "your key is wrong", which an open
    // cannot do without failing.
    try testing.expect(sealed.opensWith(a, io, .{ .key = key }));
    try testing.expect(!sealed.opensWith(a, io, .{ .key = vault.generate(io) }));
    try testing.expect(!sealed.opensWith(a, io, .none));

    try testing.expectError(error.FileNotFound, inspect(io, "/tmp/hkm-no-such-oplog-at-all"));
}

test "collectSince honours the cursor, the limit and the filter" {
    const a = testing.allocator;
    var threaded: Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = try TempDir.create(a, io, "collect");
    defer tmp.deinit();
    const path = try tmp.join("oplog.hkml");
    defer a.free(path);

    var log = try Log.open(a, io, path, .{ .sync = .never });
    defer log.close();

    for (1..6) |i| {
        var o = testOp(1, i, 1000 + i, "f", @intCast(i));
        o.partition = if (i % 2 == 0) "even" else "odd";
        _ = try log.append(o);
    }
    var other = testOp(2, 1, 2000, "f", 0);
    other.partition = "odd";
    _ = try log.append(other);

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();

    const all = try log.collectSince(ar, 0, 100, .{});
    try testing.expectEqual(@as(usize, 6), all.len);

    const after_two = try log.collectSince(ar, 2, 100, .{});
    try testing.expectEqual(@as(usize, 4), after_two.len);
    try testing.expectEqual(@as(u64, 3), after_two[0].seq);

    const capped = try log.collectSince(ar, 0, 2, .{});
    try testing.expectEqual(@as(usize, 2), capped.len);

    const odd = try log.collectSince(ar, 0, 100, .{ .partition = "odd" });
    try testing.expectEqual(@as(usize, 4), odd.len);

    // A device does not need its own ops back.
    const not_mine = try log.collectSince(ar, 0, 100, .{ .exclude_device = .{ .raw = 1 } });
    try testing.expectEqual(@as(usize, 1), not_mine.len);
    try testing.expectEqual(@as(u64, 2), not_mine[0].device.raw);
}

test "append refuses an invalid op before it reaches the disk" {
    const a = testing.allocator;
    var threaded: Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = try TempDir.create(a, io, "invalid");
    defer tmp.deinit();
    const path = try tmp.join("oplog.hkml");
    defer a.free(path);

    var log = try Log.open(a, io, path, .{ .sync = .never });
    defer log.close();

    var bad = testOp(1, 1, 1000, "f", 1);
    bad.collection = "has space";
    try testing.expectError(error.InvalidNameChar, log.append(bad));
    try testing.expectEqual(@as(usize, 0), log.count());
    try testing.expectEqual(@as(usize, file_header_len), log.sizeBytes());
}

test "opening a file that is not an oplog fails loudly" {
    const a = testing.allocator;
    var threaded: Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = try TempDir.create(a, io, "notalog");
    defer tmp.deinit();
    const path = try tmp.join("random.bin");
    defer a.free(path);

    try Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "this is not an oplog at all, really" });
    try testing.expectError(error.NotAnOplog, Log.open(a, io, path, .{}));
}

test "a batch append fsyncs once and still dedupes" {
    const a = testing.allocator;
    var threaded: Io.Threaded = .init(a, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var tmp = try TempDir.create(a, io, "batch");
    defer tmp.deinit();
    const path = try tmp.join("oplog.hkml");
    defer a.free(path);

    var log = try Log.open(a, io, path, .{});
    defer log.close();

    var ops: [4]Op = undefined;
    for (0..4) |i| ops[i] = testOp(5, i + 1, 1000 + i, "f", @intCast(i));
    var seqs: [4]u64 = undefined;
    const first = try log.appendBatch(&ops, &seqs);
    try testing.expectEqual(@as(usize, 4), first.appended);
    try testing.expectEqual(@as(u64, 1), seqs[0]);

    const repeat = try log.appendBatch(&ops, null);
    try testing.expectEqual(@as(usize, 0), repeat.appended);
    try testing.expectEqual(@as(usize, 4), repeat.duplicates);
    try testing.expectEqual(@as(usize, 4), log.count());
    // The durability setting is restored after the batch, not left at .never.
    try testing.expectEqual(SyncMode.always, log.options.sync);
}
