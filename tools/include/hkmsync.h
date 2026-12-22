/*
 * hkmsync.h — the C ABI for the hkmsync device-synchronisation engine.
 *
 * Written by hand and compiled by a C compiler (C99) and a C++ compiler. It
 * is the contract the Kotlin, C#, Swift and Node bindings compile against,
 * so it is deliberately plain: no Zig types, no slices, no error unions, no
 * macros that hide a call. Each function below is implemented in
 * src/sync/capi.zig, and a test there fails if a name or a status code here
 * does not match the implementation.
 *
 * ── 1. MEMORY: WHO FREES WHAT ─────────────────────────────────────────────
 *
 * Anything the library returns to you is allocated BY THE LIBRARY and must be
 * released with hkmsync_free(). Never with your own free().
 *
 * Why this is not a style preference: the library is a shared object that a
 * host process loads. It may be linked against a different C runtime, or a
 * different allocator, than the host (a JVM, the .NET runtime, a Swift app
 * with its own allocator, a Node addon). Freeing a pointer with an allocator
 * that did not produce it corrupts the heap, and the crash appears later, in
 * unrelated code. hkmsync_free() is the only function that is guaranteed to
 * use the allocator that produced the memory.
 *
 * The returned pointers that must be freed are:
 *     char *  from hkmsync_doc_get()    (*json_out)
 *     char *  from hkmsync_log_page()   (*ndjson_out)
 *     char *  from hkmsync_sync_once()  (report->push_error, report->pull_error)
 *
 * You own every such pointer from the moment the call returns it, until you
 * pass it to hkmsync_free() exactly once. hkmsync_free(NULL) does nothing.
 * Freeing a pointer the library did not return, or freeing one twice, is
 * undefined.
 *
 * NOT freed by you: the string from hkmsync_last_error(). It is owned by the
 * library and lives until the next hkmsync call on the same thread. Copy it
 * if you need it longer.
 *
 * The caller's own buffers (the 17-byte device-id buffer, the structs you pass
 * in and the out-parameters) are yours. The library writes into them and never
 * keeps a pointer to them after the call returns.
 *
 * ── 2. STRINGS: ptr + length, NOT NUL-TERMINATED ──────────────────────────
 *
 * Every string you pass IN is a (pointer, length) pair. It need not end in a
 * NUL byte, and it may contain any bytes, including NUL. The engine stores
 * arbitrary bytes. A NUL-terminated API would stop at the first zero byte and
 * silently store a prefix while reporting success — the worst kind of data
 * loss, because nothing fails. So the length is authoritative.
 *
 * A NULL pointer is accepted only together with a length of 0, meaning "empty".
 * A NULL pointer with a nonzero length is refused as HKMSYNC_ERR_INVALID_ARGUMENT.
 *
 * Strings the library returns to you are NUL-terminated for convenience, but
 * the length you are given EXCLUDES that terminator. Use the length.
 *
 * ── 3. ERRORS ────────────────────────────────────────────────────────────
 *
 * Every fallible function returns an int. 0 (HKMSYNC_OK) means success. A
 * negative HKMSYNC_ERR_* value names the failure; each one is distinct, so
 * you can act on it:
 *
 *     HKMSYNC_ERR_REALM_BUSY    another writer holds the directory. Retry
 *                               later, or open read-only.
 *     HKMSYNC_ERR_LOG_FULL      the oplog hit its ceiling (512 MiB by default).
 *                               The write was NOT stored.
 *     HKMSYNC_ERR_WRONG_KEY     the key or passphrase does not match.
 *     HKMSYNC_ERR_TAMPERED      an encrypted record failed authentication.
 *     HKMSYNC_ERR_CORRUPT       a checksum or hash-chain check failed.
 *
 * After a failing call, hkmsync_last_error() returns a sentence for the code,
 * the Zig error name in brackets (quote it in bug reports), and any extra
 * detail (a peer's refusal, a TLS reason). It is per thread. A successful call
 * on the same thread clears it.
 *
 * ── 4. THREAD SAFETY ─────────────────────────────────────────────────────
 *
 * A hkmsync_realm handle is NOT safe for concurrent use. Do not call two
 * functions on one handle at the same time, from two threads. Even a read
 * updates the handle's internal index. If you share a handle across threads,
 * you must serialise every call on it yourself (a mutex is enough). The simpler
 * rule is one handle per thread.
 *
 * Two WRITABLE handles on one directory are impossible. Opening a realm for
 * writing takes an exclusive advisory lock on <dir>/lock, and a second writable
 * open of the same directory — from this process or another — fails with
 * HKMSYNC_ERR_REALM_BUSY. Close the first one, or open the second read-only.
 *
 * A READ-ONLY handle takes no lock. It may coexist with a writer on the same
 * directory. But it is a SNAPSHOT: the log is read into memory when it opens,
 * so it does not see writes made afterwards. Close and reopen to see them.
 *
 * Handles on different directories share no state and may be used from
 * different threads at the same time.
 *
 * Nothing in the library is global and mutable, so there is no library-wide
 * initialisation. Just call the functions.
 *
 * ── 5. VALUES ────────────────────────────────────────────────────────────
 *
 * A written value is ONE JSON value: "Ada" (a string), 42, 3.5, true, null,
 * or an object or array. Unquoted text such as Ada is refused with
 * HKMSYNC_ERR_INVALID_VALUE. It is not silently stored as a string.
 *
 * ── 6. HOW TO USE IT (the call sequence) ─────────────────────────────────
 *
 *     hkmsync_open_options opts;  memset(&opts, 0, sizeof opts);
 *     hkmsync_realm *r = NULL;
 *     int rc = hkmsync_realm_create(dir, dir_len, name, name_len, &opts, &r);
 *     if (rc != HKMSYNC_OK) { fprintf(stderr, "%s\n", hkmsync_last_error()); }
 *     ...
 *     hkmsync_doc_ref ref = { NULL, 0, "patients", 8, "p-001", 5 };
 *     uint64_t seq;
 *     rc = hkmsync_set(r, &ref, "name", 4, "\"Ada\"", 5, &seq);
 *     ...
 *     hkmsync_realm_close(r);
 *
 * ── 7. PLATFORM NOTE ─────────────────────────────────────────────────────
 *
 * The advisory lock is flock(2) semantics on macOS and Linux. On a filesystem
 * without advisory locks, the open succeeds without the lock, and the
 * protection described in section 4 does not hold there. The engine does not
 * detect this for you.
 */

#ifndef HKMSYNC_H
#define HKMSYNC_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* ── ABI version ─────────────────────────────────────────────────────────── */

/* Bumped when a signature or a struct layout changes. Check it at startup
 * before trusting the struct sizes you compiled against. */
#define HKMSYNC_ABI_VERSION (1)

/* ── status codes ────────────────────────────────────────────────────────── */

#define HKMSYNC_OK (0)

/* An argument is NULL where it must not be, a length is out of range, a flag
 * is unknown, or both a key and a passphrase were given. */
#define HKMSYNC_ERR_INVALID_ARGUMENT (-1)
#define HKMSYNC_ERR_OUT_OF_MEMORY (-2)
/* A filesystem or operating-system error. The message names the Zig error. */
#define HKMSYNC_ERR_IO (-3)
/* No realm.json at that directory. */
#define HKMSYNC_ERR_NOT_A_REALM (-4)
/* hkmsync_realm_create over an existing realm. Nothing was overwritten. */
#define HKMSYNC_ERR_REALM_EXISTS (-5)
/* Another writer holds the realm's advisory lock. */
#define HKMSYNC_ERR_REALM_BUSY (-6)
/* The oplog reached its ceiling during a write. The write was NOT stored. */
#define HKMSYNC_ERR_LOG_FULL (-7)
/* The oplog on disk is larger than max_log_bytes, so it cannot be opened.
 * Raise the ceiling. */
#define HKMSYNC_ERR_LOG_TOO_LARGE (-8)
/* The realm is encrypted and no key or passphrase was given. */
#define HKMSYNC_ERR_KEY_REQUIRED (-9)
/* The key or passphrase does not match this realm. */
#define HKMSYNC_ERR_WRONG_KEY (-10)
/* A key or passphrase was given for a realm that is not encrypted. */
#define HKMSYNC_ERR_NOT_ENCRYPTED (-11)
/* Deriving a key from the passphrase failed. */
#define HKMSYNC_ERR_KEY_DERIVATION (-12)
/* A complete record failed verification: a checksum, the hash chain, or (for an
 * encrypted realm) an authentication tag. The oplog is damaged, or it was
 * edited. A WRITABLE open reports this for all three. A read-only handle that
 * runs hkmsync_verify names an encrypted tag failure TAMPERED instead. Cleartext
 * realms never report TAMPERED: their chain is not cryptographic, so it cannot
 * prove a deliberate edit. */
#define HKMSYNC_ERR_CORRUPT (-13)
/* An encrypted record failed its authentication tag, reported by
 * hkmsync_verify on a read-only handle. The oplog was edited. */
#define HKMSYNC_ERR_TAMPERED (-14)
/* A write was attempted on a handle opened read-only, or sync was asked of
 * one. */
#define HKMSYNC_ERR_READ_ONLY (-15)
/* The realm's files are in a format this build cannot read. */
#define HKMSYNC_ERR_BAD_FORMAT (-16)
/* A partition, collection, document or path breaks the name grammar. */
#define HKMSYNC_ERR_INVALID_NAME (-17)
/* The operation is not valid for its kind: an empty path where one is
 * required, a non-numeric inc, or a value on a tombstone. */
#define HKMSYNC_ERR_INVALID_OP (-18)
/* The value is not valid JSON. It was not stored. */
#define HKMSYNC_ERR_INVALID_VALUE (-19)
/* A clock reading is outside the allowed drift or counter range. */
#define HKMSYNC_ERR_CLOCK (-20)
/* The realm already has the maximum number of registered devices. */
#define HKMSYNC_ERR_TOO_MANY_DEVICES (-21)
/* Refused before connecting: a token would cross a non-loopback network in
 * cleartext. Use https:// or wss://, or set allow_cleartext_token. */
#define HKMSYNC_ERR_INSECURE_TRANSPORT (-22)
/* The endpoint could not be reached (resolution, refusal, timeout). */
#define HKMSYNC_ERR_NETWORK (-23)
/* The TLS handshake or session failed. The detail names the cause. */
#define HKMSYNC_ERR_TLS (-24)
/* The peer closed the connection mid-exchange. */
#define HKMSYNC_ERR_CONNECTION_CLOSED (-25)
/* The peer sent something this version does not understand. */
#define HKMSYNC_ERR_PROTOCOL (-26)
/* The peer refused the handshake, usually a wrong or missing token. The
 * peer's own message is in hkmsync_last_error(). */
#define HKMSYNC_ERR_PEER_REFUSED (-27)
/* The peer serves a different realm. Nothing was merged. */
#define HKMSYNC_ERR_REALM_MISMATCH (-28)
/* An engine invariant failed. This is a bug; report the message. */
#define HKMSYNC_ERR_INTERNAL (-99)

/* ── constants ───────────────────────────────────────────────────────────── */

/* hkmsync_open_options.flags */
#define HKMSYNC_OPEN_READ_ONLY (1)

/* hkmsync_sync_options.tls_verify */
#define HKMSYNC_TLS_VERIFY_SYSTEM (0)      /* the system trust store, and the hostname */
#define HKMSYNC_TLS_VERIFY_SELF_SIGNED (1) /* accept a self-signed certificate; authenticates nothing alone */
#define HKMSYNC_TLS_VERIFY_INSECURE (2)    /* accept anything; for throwaway test certificates only */

/* ── opaque handle ───────────────────────────────────────────────────────── */

/* One open realm. Created by hkmsync_realm_create or hkmsync_realm_open, and
 * released by hkmsync_realm_close. The fields are not visible to C. */
typedef struct hkmsync_realm hkmsync_realm;

/* ── structs ─────────────────────────────────────────────────────────────── */

/* A document's address. The three strings are (pointer, length) pairs; see
 * section 2. partition may be empty, meaning the realm's default partition.
 * collection and doc must be non-empty. */
typedef struct hkmsync_doc_ref {
    const char *partition;
    size_t partition_len;
    const char *collection;
    size_t collection_len;
    const char *doc;
    size_t doc_len;
} hkmsync_doc_ref;

/* Options for create and open. Zero the whole struct, then set what you need.
 * Passing NULL instead of a pointer to this struct means all defaults. */
typedef struct hkmsync_open_options {
    /* HKMSYNC_OPEN_READ_ONLY, or 0. Any other bit is refused, because a caller
     * that asks for a behaviour this build lacks must learn so, not get the
     * default silently. Read-only is refused by hkmsync_realm_create. */
    uint32_t flags;
    /* Exactly 32 raw key bytes, or NULL. Mutually exclusive with passphrase. */
    const uint8_t *key;
    /* UTF-8 passphrase bytes, or NULL. The library copies them, so you may free
     * the buffer as soon as the call returns. Must not be empty. */
    const char *passphrase;
    size_t passphrase_len;
    /* Ceiling on the oplog file, in bytes. ZERO MEANS THE DEFAULT, 512 MiB.
     * It does not mean zero bytes. */
    uint64_t max_log_bytes;
} hkmsync_open_options;

/* Which ops to return from hkmsync_log_page. */
typedef struct hkmsync_filter {
    const char *partition;
    size_t partition_len;
    const char *collection;
    size_t collection_len;
    /* Nonzero: match every scope beneath partition, not only partition itself. */
    int deep;
    /* Nonzero: drop ops written by exclude_device. */
    int has_exclude_device;
    uint64_t exclude_device;
} hkmsync_filter;

/* Options for hkmsync_sync_once. Zero the struct, then set what you need. */
typedef struct hkmsync_sync_options {
    /* host:port, host (default port 9777), unix:/path, /path, https://host,
     * wss://host, http://host, ws://host. https:// and wss:// mean TLS on
     * port 443 unless a port is given. Give the same text every time: it keys
     * the saved per-peer cursor. */
    const char *endpoint;
    size_t endpoint_len;
    /* The realm token. Empty means no token. */
    const char *token;
    size_t token_len;
    /* Shown in the peer's device list. Empty sends the device id. */
    const char *device_name;
    size_t device_name_len;
    /* PEM file of authorities that REPLACES the system store. Empty means the
     * system store. Ignored unless tls_verify is HKMSYNC_TLS_VERIFY_SYSTEM. */
    const char *ca_file;
    size_t ca_file_len;
    /* HKMSYNC_TLS_VERIFY_*. Affects only TLS endpoints. */
    int tls_verify;
    /* Nonzero permits sending a token over a non-loopback cleartext endpoint.
     * Off by default. A token on the wire gives whoever sees it the realm. */
    int allow_cleartext_token;
} hkmsync_sync_options;

/* What a sync did. Counts are per call. */
typedef struct hkmsync_sync_report {
    uint64_t pushed;          /* ops the peer accepted from us */
    uint64_t push_duplicates; /* ops the peer already had */
    uint64_t push_rejected;   /* ops the peer refused */
    uint64_t pulled;          /* ops we accepted from the peer */
    uint64_t pull_rejected;   /* ops we refused from the peer */
    uint64_t our_cursor;      /* our log position after the sync */
    uint64_t their_cursor;    /* the peer's position we have reached */
    /* The peer's first per-op complaint, NUL-terminated, or NULL. Library-owned.
     * Free with hkmsync_free. These are not a failed call: the call returned OK. */
    char *push_error;
    /* Our first per-op refusal of a peer op, NUL-terminated, or NULL. Library-
     * owned. Free with hkmsync_free. */
    char *pull_error;
} hkmsync_sync_report;

/* A snapshot of a realm. */
typedef struct hkmsync_stats {
    uint64_t ops;
    uint64_t bytes;
    uint64_t last_seq;
    uint64_t devices;
    uint64_t horizon;             /* the lowest sequence every device has acknowledged */
    uint64_t dropped_bytes;       /* an incomplete tail the last open discarded */
    int has_corrupt;              /* nonzero: a complete record failed verification */
    uint64_t corrupt_at_offset;   /* valid only when has_corrupt is nonzero */
    uint64_t corrupt_tail_bytes;
    int locked;                   /* nonzero: this handle holds the writer lock */
    uint64_t consumer_groups;
    uint64_t worst_consumer_lag;
    uint64_t scopes;
    uint32_t log_pressure_pct;    /* the oplog as a percentage of its ceiling, 0-100 */
} hkmsync_stats;

/* The result of hkmsync_verify. Filled whether or not verification passed. */
typedef struct hkmsync_verify_report {
    uint64_t records;          /* complete records that verified */
    uint64_t torn_tail_bytes;  /* an incomplete last record: a crash during an append. Not corruption. */
    uint64_t failed_at_seq;    /* the first bad record, valid only when has_failed_seq is nonzero */
    int has_failed_seq;
} hkmsync_verify_report;

/* ── library ─────────────────────────────────────────────────────────────── */

/* The ABI version this library implements. */
uint32_t hkmsync_abi_version(void);

/* The failure text for the last call that failed on THIS thread, or an empty
 * string if the last call on this thread succeeded. Library-owned: do NOT free
 * it, and copy it if you need it past the next hkmsync call on this thread. */
const char *hkmsync_last_error(void);

/* Release a pointer the library returned. NULL is a no-op. Never pass a pointer
 * the library did not return, and never free one twice. */
void hkmsync_free(void *p);

/* ── realm lifecycle ─────────────────────────────────────────────────────── */

/* Create a realm in dir, which is created if needed, with the given name. Fails
 * with HKMSYNC_ERR_REALM_EXISTS if a realm is already there; an existing realm
 * is never overwritten. opts may be NULL. On success, *out is set; on failure
 * it is left NULL. */
int hkmsync_realm_create(
    const char *dir, size_t dir_len,
    const char *name, size_t name_len,
    const hkmsync_open_options *opts,
    hkmsync_realm **out);

/* Open an existing realm. A writable open takes the realm's lock, and a second
 * writable open of the same directory fails with HKMSYNC_ERR_REALM_BUSY. opts
 * may be NULL. On success, *out is set; on failure it is left NULL. */
int hkmsync_realm_open(
    const char *dir, size_t dir_len,
    const hkmsync_open_options *opts,
    hkmsync_realm **out);

/* Create a local replica of the realm a server serves, for a new device. This
 * is the step that makes sync possible at all: the server's realm id is adopted,
 * and a replica with a different id is refused by every later sync.
 *
 * sync names the server (endpoint, token, TLS choice, cleartext rule), exactly
 * as for hkmsync_sync_once. open carries the encryption key or passphrase for
 * the LOCAL copy, and may be NULL. The server is asked who it is BEFORE anything
 * is written, so a bad endpoint or a refused token leaves no directory behind.
 * The local realm takes the server's name. An existing realm is never
 * overwritten: the call fails with HKMSYNC_ERR_REALM_EXISTS. */
int hkmsync_realm_clone(
    const char *dir, size_t dir_len,
    const hkmsync_sync_options *sync,
    const hkmsync_open_options *open,
    hkmsync_realm **out);

/* Close the realm, release its lock, and free everything it holds. The pointer
 * is invalid afterwards. NULL is a no-op. */
void hkmsync_realm_close(hkmsync_realm *r);

/* The realm's shared id, the same on every replica of it. */
int hkmsync_realm_id(hkmsync_realm *r, uint64_t *out);

/* This replica's device id as 16 lowercase hex digits and a NUL. The caller
 * supplies out, which must have room for 17 bytes. Nothing is allocated. */
int hkmsync_device_id(hkmsync_realm *r, char *out);

/* ── writes ──────────────────────────────────────────────────────────────── */

/* Last-write-wins register at path. json is one JSON value. seq_out may be
 * NULL; if given, it receives the oplog sequence the write was stored at. */
int hkmsync_set(
    hkmsync_realm *r, const hkmsync_doc_ref *ref,
    const char *path, size_t path_len,
    const char *json, size_t json_len,
    uint64_t *seq_out);

/* Add a JSON number to the counter at path. Commutative: two devices that each
 * add 1 produce 2. json must be a number. */
int hkmsync_inc(
    hkmsync_realm *r, const hkmsync_doc_ref *ref,
    const char *path, size_t path_len,
    const char *json, size_t json_len,
    uint64_t *seq_out);

/* Add a member, given as one JSON value, to the set at path. */
int hkmsync_sadd(
    hkmsync_realm *r, const hkmsync_doc_ref *ref,
    const char *path, size_t path_len,
    const char *json, size_t json_len,
    uint64_t *seq_out);

/* Remove a member, given as one JSON value, from the set at path. */
int hkmsync_srem(
    hkmsync_realm *r, const hkmsync_doc_ref *ref,
    const char *path, size_t path_len,
    const char *json, size_t json_len,
    uint64_t *seq_out);

/* Remove ONE FIELD at path. The path is required, and an empty path is refused
 * with HKMSYNC_ERR_INVALID_OP. To delete the whole document, call hkmsync_docdel. */
int hkmsync_del(
    hkmsync_realm *r, const hkmsync_doc_ref *ref,
    const char *path, size_t path_len,
    uint64_t *seq_out);

/* Delete the WHOLE document. There is no path parameter, on purpose: a field
 * deletion that reached this function by mistake would otherwise remove the
 * entire document. */
int hkmsync_docdel(
    hkmsync_realm *r, const hkmsync_doc_ref *ref,
    uint64_t *seq_out);

/* ── reads ───────────────────────────────────────────────────────────────── */

/* Materialise one document as JSON. On success, *json_out points to a
 * NUL-terminated JSON object (free it with hkmsync_free) and *len_out is its
 * length excluding the NUL. A document that does not exist is NOT an error:
 * the call returns HKMSYNC_OK with *json_out NULL and *len_out 0. */
int hkmsync_doc_get(
    hkmsync_realm *r, const hkmsync_doc_ref *ref,
    char **json_out, size_t *len_out);

/* One page of the log, as newline-delimited JSON: one op per line, each line
 * terminated by \n. Ops are those with a sequence greater than since, that
 * match filter (NULL matches everything). Free *ndjson_out with hkmsync_free.
 *
 * Pass 0 as since to start at the beginning. Then pass *next_cursor as since for
 * the next page, and repeat while *more is nonzero. The cursor is the highest
 * sequence the page SCANNED, not the highest it returned, so a filter that
 * skips most ops still moves forward. limit is capped at 1000, and zero is
 * refused. */
int hkmsync_log_page(
    hkmsync_realm *r,
    uint64_t since,
    size_t limit,
    const hkmsync_filter *filter,
    char **ndjson_out, size_t *len_out,
    uint64_t *next_cursor,
    int *more);

/* ── inspection ──────────────────────────────────────────────────────────── */

/* A snapshot of the realm's counts and state. */
int hkmsync_stat(hkmsync_realm *r, hkmsync_stats *out);

/* Check every checksum and the whole hash chain. A torn tail is reported in
 * torn_tail_bytes and still returns OK: it is a crash during an append, and it
 * costs the incomplete record and nothing else. A failure returns
 * HKMSYNC_ERR_CORRUPT, or HKMSYNC_ERR_TAMPERED for an encrypted realm, with the
 * reason in hkmsync_last_error(). The report is filled in both cases. */
int hkmsync_verify(hkmsync_realm *r, hkmsync_verify_report *out);

/* ── sync ────────────────────────────────────────────────────────────────── */

/* Two-way sync with one peer: push our ops, then pull theirs. This is the same
 * engine call the hkm CLI makes, behind the same handshake and realm-id check.
 *
 * A read-only handle is refused with HKMSYNC_ERR_READ_ONLY. Pulled ops would be
 * refused by the log, and the call would report success.
 *
 * On failure the realm may be partly synced, because each page is applied and
 * its cursor saved before the next is requested. Call again to resume.
 *
 * report may not be NULL. Its two string fields are NULL when absent. */
int hkmsync_sync_once(
    hkmsync_realm *r,
    const hkmsync_sync_options *opts,
    hkmsync_sync_report *report);

#ifdef __cplusplus
}
#endif

#endif /* HKMSYNC_H */
