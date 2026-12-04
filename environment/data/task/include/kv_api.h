/*
 * kv_api.h -- public contract for the transactional key-value store.
 *
 * This header is immutable. Implement it under /app/src/; do not edit it.
 *
 * Conventions
 *   - Functions return KV_OK (0) on success, a negative kv_status_t on failure,
 *     or KV_DONE (+1) where documented.
 *   - Keys and values are binary-safe byte strings with explicit lengths.
 *   - Memory returned by the library is released with kv_free().
 */
#ifndef KV_API_H
#define KV_API_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* ------------------------------------------------------------------ */
/* Limits                                                              */
/* ------------------------------------------------------------------ */

#define KV_MAX_KEY_LEN   1024u   /* keys are 1..KV_MAX_KEY_LEN bytes      */
#define KV_MAX_VALUE_LEN 65536u  /* values are 0..KV_MAX_VALUE_LEN bytes  */

/* ------------------------------------------------------------------ */
/* Status codes                                                        */
/* ------------------------------------------------------------------ */

typedef enum kv_status {
    KV_DONE         =  1,  /* iterator exhausted (kv_iter_next only)      */
    KV_OK           =  0,
    KV_ERR_INVALID  = -1,  /* bad argument, bad length, NULL handle,
                              operation on a finished transaction/handle  */
    KV_ERR_NOT_FOUND= -2,  /* key not visible to this transaction         */
    KV_ERR_CONFLICT = -3,  /* serialization failure; see kv_commit        */
    KV_ERR_IO       = -4,  /* the VFS reported a failure                  */
    KV_ERR_CORRUPT  = -5,  /* checksum/format failure in committed data   */
    KV_ERR_NOMEM    = -6,  /* allocation failed                           */
    KV_ERR_READONLY = -7   /* write attempted on a read-only transaction  */
} kv_status_t;

/* Static, never-NULL description of a status code. */
const char *kv_strerror(int status);

/* ------------------------------------------------------------------ */
/* [PLACEHOLDER-VFS-BEGIN]                                             */
/*                                                                     */
/* TEMPORARY. Replace this whole block with the real dop_vfs_t from    */
/* environment/grader_kit/dop_fault_vfs.h once available, and rename   */
/* kv_vfs_t uses below accordingly.                                    */
/*                                                                     */
/* Contract the engine may rely on (and must tolerate the violations   */
/* of, since the verifier injects faults):                             */
/*   - A pwrite may tear: after power loss, any 512-byte aligned       */
/*     sector of an unsynced write may hold old or new contents.       */
/*   - Only data written before a successful fsync() is durable.       */
/*     Unsynced writes may be lost or reordered relative to each other.*/
/*   - Stored bytes may be silently corrupted (bit-rot).               */
/* All methods return 0 on success, nonzero on failure.                */
/* ------------------------------------------------------------------ */

typedef struct kv_vfs kv_vfs_t;

struct kv_vfs {
    void *ctx;
    int (*open)(void *ctx, const char *path, int create, void **file);
    int (*close)(void *ctx, void *file);
    int (*pread)(void *ctx, void *file, void *buf, size_t len,
                 uint64_t off, size_t *nread);
    int (*pwrite)(void *ctx, void *file, const void *buf, size_t len,
                  uint64_t off);
    int (*fsync)(void *ctx, void *file);
    int (*truncate)(void *ctx, void *file, uint64_t len);
    int (*file_size)(void *ctx, void *file, uint64_t *size);
    int (*unlink)(void *ctx, const char *path);
};

/* [PLACEHOLDER-VFS-END] */

/* ------------------------------------------------------------------ */
/* Handles and options                                                 */
/* ------------------------------------------------------------------ */

typedef struct kv_db  kv_db_t;   /* thread-safe; shared by all threads  */
typedef struct kv_txn kv_txn_t;  /* one thread at a time                */
typedef struct kv_iter kv_iter_t;/* belongs to its transaction          */

typedef struct kv_options {
    /*
     * Memory budget in bytes for everything the engine keeps resident to
     * serve data (caches, indexes, buffers). Resident memory must not grow
     * with the size of the dataset; it may exceed this figure only by a
     * fixed overhead that does not depend on dataset size, and by the
     * working set of live transactions and iterators.
     */
    size_t cache_bytes;

    /*
     * true : a successful kv_commit() means the transaction is durable.
     * false: a successful kv_commit() means the transaction is atomic and
     *        visible to later transactions, but may be lost on crash.
     */
    bool sync_on_commit;

    /* Create the database if it does not exist. */
    bool create_if_missing;

    /* All file I/O goes through this table. NULL selects the default
     * POSIX implementation shipped in the starter. */
    const kv_vfs_t *vfs;
} kv_options_t;

/* Fills *opts with defaults: cache_bytes = 8 MiB, sync_on_commit = true,
 * create_if_missing = true, vfs = NULL. */
void kv_options_default(kv_options_t *opts);

/* ------------------------------------------------------------------ */
/* Database lifecycle                                                  */
/* ------------------------------------------------------------------ */

/*
 * Open (and recover) the database stored under `path`. `path` names the
 * database; the implementation chooses the file layout under it, using only
 * the VFS for I/O. opts == NULL means defaults.
 *
 * Recovery rules:
 *   - Work that was never durably committed, including a torn or invalid
 *     tail left by a crash, is discarded silently. It is not an error.
 *   - Every transaction whose commit was durable (see sync_on_commit,
 *     kv_checkpoint, kv_close) must be fully present, and no transaction
 *     may be partially present.
 *   - After a crash with sync_on_commit == false, the recovered state must
 *     equal the state after some prefix of the commit order.
 *   - Corruption detected in data that was durably committed is reported as
 *     KV_ERR_CORRUPT from kv_open or from the read that touches it. The
 *     engine must never return wrong data as if it were valid.
 *
 * On failure *out is set to NULL.
 */
int kv_open(const char *path, const kv_options_t *opts, kv_db_t **out);

/*
 * Make every transaction committed before this call durable, regardless of
 * sync_on_commit. Safe to call concurrently with other operations.
 */
int kv_checkpoint(kv_db_t *db);

/*
 * Flush, make everything committed durable, release all resources and free
 * the handle. All transactions and iterators must already be finished;
 * otherwise KV_ERR_INVALID is returned and the handle stays open.
 * After success the handle must not be used again.
 */
int kv_close(kv_db_t *db);

/* ------------------------------------------------------------------ */
/* Transactions (serializable isolation)                               */
/* ------------------------------------------------------------------ */

#define KV_TXN_READ_WRITE 0u
#define KV_TXN_READ_ONLY  1u

/*
 * Begin a transaction that reads from a consistent snapshot of committed
 * data and sees its own writes. Committed transactions must behave as if
 * they had executed one at a time in some serial order (no write skew, no
 * read-only anomalies, no phantoms in ranges or negative lookups).
 */
int kv_begin(kv_db_t *db, unsigned flags, kv_txn_t **out);

/*
 * Read a key. On KV_OK, *val points to a buffer of *vlen bytes owned by the
 * caller and released with kv_free(). For an empty value *val may be NULL.
 * Returns KV_ERR_NOT_FOUND if the key is not visible (never written, or
 * deleted as of this transaction's view).
 */
int kv_get(kv_txn_t *txn, const uint8_t *key, size_t klen,
           uint8_t **val, size_t *vlen);

/* Insert or overwrite. KV_ERR_READONLY on a read-only transaction. */
int kv_put(kv_txn_t *txn, const uint8_t *key, size_t klen,
           const uint8_t *val, size_t vlen);

/* Remove a key. KV_ERR_NOT_FOUND if the key is not visible (nothing
 * is written). KV_ERR_READONLY on a read-only transaction. */
int kv_delete(kv_txn_t *txn, const uint8_t *key, size_t klen);

/*
 * Commit and finish the transaction. The handle is consumed on every
 * return value, success or failure; do not use or abort it afterwards.
 *
 * KV_ERR_CONFLICT means the transaction could not be serialized with
 * concurrent ones. Nothing it wrote is visible, and the caller may retry
 * with a new transaction. Conflicts are reported only by kv_commit and may
 * be reported for read-only transactions too. Transactions that touch
 * disjoint keys and ranges must not conflict with each other.
 */
int kv_commit(kv_txn_t *txn);

/* Discard all writes and finish the transaction. Always consumes txn. */
int kv_abort(kv_txn_t *txn);

/* ------------------------------------------------------------------ */
/* Range scan                                                          */
/* ------------------------------------------------------------------ */

/*
 * Open an iterator over keys k with start <= k < end in ascending
 * lexicographic byte order (unsigned bytes; a shorter key that is a prefix
 * of a longer one sorts first). start == NULL means from the first key;
 * end == NULL means through the last key. The iterator reflects the
 * transaction's snapshot plus its own writes, and the scanned range counts
 * as read by the transaction for isolation purposes.
 */
int kv_iter_open(kv_txn_t *txn,
                 const uint8_t *start, size_t slen,
                 const uint8_t *end,   size_t elen,
                 kv_iter_t **out);

/*
 * Advance. KV_OK: the out-parameters key, klen, val and vlen describe the
 * next entry; both pointers stay valid only until the next kv_iter_next or
 * kv_iter_close on this iterator and must not be freed. KV_DONE: no more
 * entries.
 */
int kv_iter_next(kv_iter_t *it,
                 const uint8_t **key, size_t *klen,
                 const uint8_t **val, size_t *vlen);

/* Release the iterator. Must be called before the owning transaction is
 * committed or aborted. */
void kv_iter_close(kv_iter_t *it);

/* ------------------------------------------------------------------ */
/* Memory                                                              */
/* ------------------------------------------------------------------ */

/* Release a value returned by kv_get. kv_free(NULL) is a no-op. */
void kv_free(void *p);

/* ------------------------------------------------------------------ */
/* Threading                                                           */
/* ------------------------------------------------------------------ */
/*
 * A kv_db_t may be used from any number of threads at once. A kv_txn_t and
 * its iterators are used by one thread at a time. Different transactions
 * may run in parallel on different threads.
 */

#ifdef __cplusplus
}
#endif

#endif /* KV_API_H */