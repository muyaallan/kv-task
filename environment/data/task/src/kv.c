/*
 * kv.c -- STARTER implementation of kv_api.h.
 *
 * Design (deliberately simple; see "Known gaps" at the bottom):
 *   - One append-only log file "<path>.kvlog". Each commit is one record:
 *       [u32 len][u32 crc32(len || payload)][payload]
 *       payload = u64 seq, u32 nops, nops * (u8 type, u32 klen, u32 vlen, key, val)
 *     A record is atomic because it is a single checksummed unit. Recovery
 *     replays records in order and stops at the first one that is short,
 *     fails its checksum, is malformed, or breaks the seq chain.
 *   - In memory: sorted array of entries, each with a list of versions
 *     (MVCC). A transaction reads at snapshot seq = last committed seq.
 *   - Serializability: optimistic backward validation at commit. A read-write
 *     transaction conflicts if any key it point-read, or any key inside a range
 *     it scanned, has a version newer than its snapshot (this also catches
 *     phantoms and negative lookups, because deleted/new keys keep entries).
 *     Read-only transactions read a fixed snapshot and never conflict.
 *   - Thread safety: one coarse mutex around every access to shared state.
 */
#define _POSIX_C_SOURCE 200809L
#include "kv_api.h"

#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#define LOG_MAGIC   "KVLOG001"
#define HDR_SIZE    16u
#define REC_HDR     8u
#define MAX_REC     (1u << 30)

/* ------------------------------------------------------------------ */
/* Small utilities                                                     */
/* ------------------------------------------------------------------ */

static uint32_t crc_tab[256];
static pthread_once_t crc_once = PTHREAD_ONCE_INIT;

static void crc_init(void)
{
    for (uint32_t i = 0; i < 256; i++) {
        uint32_t c = i;
        for (int k = 0; k < 8; k++)
            c = (c & 1) ? 0xEDB88320u ^ (c >> 1) : c >> 1;
        crc_tab[i] = c;
    }
}

static uint32_t crc32_upd(uint32_t crc, const void *p, size_t n)
{
    const uint8_t *b = p;
    pthread_once(&crc_once, crc_init);
    crc = ~crc;
    while (n--)
        crc = crc_tab[(crc ^ *b++) & 0xff] ^ (crc >> 8);
    return ~crc;
}

static void put32(uint8_t *p, uint32_t v)
{
    p[0] = (uint8_t)v; p[1] = (uint8_t)(v >> 8);
    p[2] = (uint8_t)(v >> 16); p[3] = (uint8_t)(v >> 24);
}
static void put64(uint8_t *p, uint64_t v)
{
    put32(p, (uint32_t)v); put32(p + 4, (uint32_t)(v >> 32));
}
static uint32_t get32(const uint8_t *p)
{
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) |
           ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}
static uint64_t get64(const uint8_t *p)
{
    return (uint64_t)get32(p) | ((uint64_t)get32(p + 4) << 32);
}

static int keycmp(const uint8_t *a, size_t al, const uint8_t *b, size_t bl)
{
    size_t m = al < bl ? al : bl;
    int c = m ? memcmp(a, b, m) : 0;
    if (c) return c;
    return al < bl ? -1 : (al > bl ? 1 : 0);
}

static uint8_t *dup_bytes(const uint8_t *p, size_t n)
{
    uint8_t *q = malloc(n ? n : 1);
    if (q && n) memcpy(q, p, n);
    return q;
}

const char *kv_strerror(int status)
{
    switch (status) {
    case KV_DONE:          return "done";
    case KV_OK:            return "ok";
    case KV_ERR_INVALID:   return "invalid argument or handle";
    case KV_ERR_NOT_FOUND: return "key not found";
    case KV_ERR_CONFLICT:  return "serialization conflict";
    case KV_ERR_IO:        return "I/O error";
    case KV_ERR_CORRUPT:   return "corrupt data";
    case KV_ERR_NOMEM:     return "out of memory";
    case KV_ERR_READONLY:  return "read-only transaction";
    default:               return "unknown status";
    }
}

void kv_free(void *p) { free(p); }

void kv_options_default(kv_options_t *o)
{
    if (!o) return;
    o->cache_bytes = 8u << 20;
    o->sync_on_commit = true;
    o->create_if_missing = true;
    o->vfs = NULL;
}

/* ------------------------------------------------------------------ */
/* Default POSIX VFS                                                   */
/* ------------------------------------------------------------------ */

typedef struct { int fd; } pfile_t;

static int px_open(void *ctx, const char *path, int create, void **file)
{
    (void)ctx;
    int fd = open(path, O_RDWR | (create ? O_CREAT : 0), 0644);
    if (fd < 0) return 1;
    pfile_t *f = malloc(sizeof *f);
    if (!f) { close(fd); return 1; }
    f->fd = fd;
    *file = f;
    return 0;
}
static int px_close(void *ctx, void *file)
{
    (void)ctx;
    pfile_t *f = file;
    int r = close(f->fd);
    free(f);
    return r ? 1 : 0;
}
static int px_pread(void *ctx, void *file, void *buf, size_t len,
                    uint64_t off, size_t *nread)
{
    (void)ctx;
    int fd = ((pfile_t *)file)->fd;
    size_t got = 0;
    while (got < len) {
        ssize_t r = pread(fd, (char *)buf + got, len - got, (off_t)(off + got));
        if (r < 0) { if (errno == EINTR) continue; return 1; }
        if (r == 0) break;
        got += (size_t)r;
    }
    *nread = got;
    return 0;
}
static int px_pwrite(void *ctx, void *file, const void *buf, size_t len,
                     uint64_t off)
{
    (void)ctx;
    int fd = ((pfile_t *)file)->fd;
    size_t done = 0;
    while (done < len) {
        ssize_t r = pwrite(fd, (const char *)buf + done, len - done,
                           (off_t)(off + done));
        if (r < 0) { if (errno == EINTR) continue; return 1; }
        done += (size_t)r;
    }
    return 0;
}
static int px_fsync(void *ctx, void *file)
{
    (void)ctx;
    return fsync(((pfile_t *)file)->fd) ? 1 : 0;
}
static int px_truncate(void *ctx, void *file, uint64_t len)
{
    (void)ctx;
    return ftruncate(((pfile_t *)file)->fd, (off_t)len) ? 1 : 0;
}
static int px_file_size(void *ctx, void *file, uint64_t *size)
{
    (void)ctx;
    struct stat st;
    if (fstat(((pfile_t *)file)->fd, &st)) return 1;
    *size = (uint64_t)st.st_size;
    return 0;
}
static int px_unlink(void *ctx, const char *path)
{
    (void)ctx;
    return unlink(path) ? 1 : 0;
}

static const kv_vfs_t posix_vfs = {
    NULL, px_open, px_close, px_pread, px_pwrite,
    px_fsync, px_truncate, px_file_size, px_unlink
};

/* ------------------------------------------------------------------ */
/* Core structures                                                     */
/* ------------------------------------------------------------------ */

typedef struct { uint64_t seq; uint8_t *val; size_t vlen; bool tomb; } ver_t;
typedef struct { uint8_t *key; size_t klen; ver_t *v; size_t nv, cv; } ent_t;

struct kv_db {
    kv_options_t o;
    const kv_vfs_t *vfs;
    void *file;
    char *logpath;
    pthread_mutex_t mu;
    ent_t *e;
    size_t n, cap;
    uint64_t seq;       /* last committed sequence number */
    uint64_t end;       /* append offset in the log       */
    int nlive;          /* live transactions + iterators  */
    bool broken;        /* log state unknown: refuse commits */
};

typedef struct {
    uint8_t *key; size_t klen;
    uint8_t *val; size_t vlen;
    bool del;
} wop_t;

typedef struct { uint8_t *key; size_t klen; } rpt_t;
typedef struct { uint8_t *s, *e; size_t sl, el; } rng_t; /* NULL s/e = open */

struct kv_txn {
    kv_db_t *db;
    unsigned flags;
    uint64_t snap;
    wop_t *w;   size_t nw, cw;     /* sorted by key */
    rpt_t *rp;  size_t nrp, crp;
    rng_t *rr;  size_t nrr, crr;
};

typedef struct { uint8_t *k; size_t kl; uint8_t *v; size_t vl; } item_t;

struct kv_iter {
    kv_db_t *db;
    item_t *items; size_t n, cap, pos;
};

/* ---- db entry table ------------------------------------------------ */

static size_t db_lb(const kv_db_t *db, const uint8_t *k, size_t kl, bool *found)
{
    size_t lo = 0, hi = db->n;
    while (lo < hi) {
        size_t mid = lo + (hi - lo) / 2;
        if (keycmp(db->e[mid].key, db->e[mid].klen, k, kl) < 0) lo = mid + 1;
        else hi = mid;
    }
    *found = lo < db->n && keycmp(db->e[lo].key, db->e[lo].klen, k, kl) == 0;
    return lo;
}

static const ver_t *ent_visible(const ent_t *e, uint64_t snap)
{
    for (size_t i = e->nv; i-- > 0;)
        if (e->v[i].seq <= snap) return &e->v[i];
    return NULL;
}

static int db_apply(kv_db_t *db, uint64_t seq, const uint8_t *k, size_t kl,
                    const uint8_t *v, size_t vl, bool tomb)
{
    bool f;
    size_t i = db_lb(db, k, kl, &f);
    if (!f) {
        if (db->n == db->cap) {
            size_t nc = db->cap ? db->cap * 2 : 64;
            ent_t *ne = realloc(db->e, nc * sizeof *ne);
            if (!ne) return KV_ERR_NOMEM;
            db->e = ne; db->cap = nc;
        }
        uint8_t *kc = dup_bytes(k, kl);
        if (!kc) return KV_ERR_NOMEM;
        memmove(&db->e[i + 1], &db->e[i], (db->n - i) * sizeof(ent_t));
        db->e[i] = (ent_t){ kc, kl, NULL, 0, 0 };
        db->n++;
    }
    ent_t *e = &db->e[i];
    if (e->nv == e->cv) {
        size_t nc = e->cv ? e->cv * 2 : 2;
        ver_t *nv = realloc(e->v, nc * sizeof *nv);
        if (!nv) return KV_ERR_NOMEM;
        e->v = nv; e->cv = nc;
    }
    uint8_t *vc = NULL;
    if (!tomb && vl) {
        vc = dup_bytes(v, vl);
        if (!vc) return KV_ERR_NOMEM;
    }
    e->v[e->nv++] = (ver_t){ seq, vc, tomb ? 0 : vl, tomb };
    return KV_OK;
}

/* ---- log records ---------------------------------------------------- */

/* Returns 0 ok, 1 malformed (treat as end of valid log), <0 hard error. */
static int rec_apply(kv_db_t *db, const uint8_t *p, size_t n)
{
    if (n < 12) return 1;
    uint64_t seq = get64(p);
    if (seq != db->seq + 1) return 1;
    uint32_t nops = get32(p + 8);
    size_t pos = 12;
    for (uint32_t k = 0; k < nops; k++) {
        if (n - pos < 9) return 1;
        uint8_t type = p[pos];
        uint32_t kl = get32(p + pos + 1), vl = get32(p + pos + 5);
        pos += 9;
        if (type > 1 || kl < 1 || kl > KV_MAX_KEY_LEN || vl > KV_MAX_VALUE_LEN ||
            (type == 1 && vl != 0))
            return 1;
        if (n - pos < (uint64_t)kl + vl) return 1;
        pos += (size_t)kl + vl;
    }
    if (pos != n) return 1;

    pos = 12;
    for (uint32_t k = 0; k < nops; k++) {
        uint8_t type = p[pos];
        uint32_t kl = get32(p + pos + 1), vl = get32(p + pos + 5);
        pos += 9;
        int rc = db_apply(db, seq, p + pos, kl, p + pos + kl, vl, type == 1);
        if (rc) return rc;
        pos += (size_t)kl + vl;
    }
    db->seq = seq;
    return 0;
}

static int write_header(kv_db_t *db)
{
    uint8_t h[HDR_SIZE];
    memcpy(h, LOG_MAGIC, 8);
    put32(h + 8, 1);
    put32(h + 12, crc32_upd(0, h, 12));
    if (db->vfs->truncate(db->vfs->ctx, db->file, 0)) return KV_ERR_IO;
    if (db->vfs->pwrite(db->vfs->ctx, db->file, h, HDR_SIZE, 0)) return KV_ERR_IO;
    if (db->vfs->fsync(db->vfs->ctx, db->file)) return KV_ERR_IO;
    db->end = HDR_SIZE;
    return KV_OK;
}

static int recover(kv_db_t *db, uint64_t size)
{
    const kv_vfs_t *v = db->vfs;
    uint8_t h[HDR_SIZE];

    if (size < HDR_SIZE) return write_header(db);

    size_t got;
    if (v->pread(v->ctx, db->file, h, HDR_SIZE, 0, &got) || got != HDR_SIZE)
        return KV_ERR_IO;
    bool ok = memcmp(h, LOG_MAGIC, 8) == 0 &&
              get32(h + 12) == crc32_upd(0, h, 12);
    if (!ok) {
        /* A bad header with nothing after it is an interrupted create: no
         * commit can have been acknowledged yet. Anything more is corruption. */
        if (size == HDR_SIZE) return write_header(db);
        return KV_ERR_CORRUPT;
    }

    uint8_t *buf = NULL;
    size_t bcap = 0;
    uint64_t off = HDR_SIZE;
    int rc = KV_OK;

    while (off + REC_HDR <= size) {
        uint8_t rh[REC_HDR];
        if (v->pread(v->ctx, db->file, rh, REC_HDR, off, &got)) { rc = KV_ERR_IO; break; }
        if (got != REC_HDR) break;
        uint32_t len = get32(rh), crc = get32(rh + 4);
        if (len < 12 || len > MAX_REC || len > size - off - REC_HDR) break;
        if (len > bcap) {
            uint8_t *nb = realloc(buf, len);
            if (!nb) { rc = KV_ERR_NOMEM; break; }
            buf = nb; bcap = len;
        }
        if (v->pread(v->ctx, db->file, buf, len, off + REC_HDR, &got)) { rc = KV_ERR_IO; break; }
        if (got != len) break;
        uint32_t c = crc32_upd(0, rh, 4);
        c = crc32_upd(c, buf, len);
        if (c != crc) break;
        int r = rec_apply(db, buf, len);
        if (r == 1) break;
        if (r < 0) { rc = r; break; }
        off += REC_HDR + len;
    }
    free(buf);
    if (rc) return rc;

    db->end = off;
    if (off < size) {
        /* Torn / invalid tail: discard it. */
        if (v->truncate(v->ctx, db->file, off) || v->fsync(v->ctx, db->file))
            return KV_ERR_IO;
    }
    return KV_OK;
}

/* ------------------------------------------------------------------ */
/* Database lifecycle                                                  */
/* ------------------------------------------------------------------ */

static void db_free_mem(kv_db_t *db)
{
    for (size_t i = 0; i < db->n; i++) {
        for (size_t j = 0; j < db->e[i].nv; j++) free(db->e[i].v[j].val);
        free(db->e[i].v);
        free(db->e[i].key);
    }
    free(db->e);
    free(db->logpath);
}

int kv_open(const char *path, const kv_options_t *opts, kv_db_t **out)
{
    if (!out) return KV_ERR_INVALID;
    *out = NULL;
    if (!path || !*path) return KV_ERR_INVALID;

    kv_db_t *db = calloc(1, sizeof *db);
    if (!db) return KV_ERR_NOMEM;
    if (opts) db->o = *opts; else kv_options_default(&db->o);
    db->vfs = db->o.vfs ? db->o.vfs : &posix_vfs;

    size_t pl = strlen(path);
    db->logpath = malloc(pl + 8);
    if (!db->logpath) { free(db); return KV_ERR_NOMEM; }
    memcpy(db->logpath, path, pl);
    memcpy(db->logpath + pl, ".kvlog", 7);
    pthread_mutex_init(&db->mu, NULL);

    int rc;
    uint64_t size = 0;
    if (db->vfs->open(db->vfs->ctx, db->logpath, db->o.create_if_missing, &db->file)) {
        rc = KV_ERR_IO;
        goto fail_nofile;
    }
    if (db->vfs->file_size(db->vfs->ctx, db->file, &size)) { rc = KV_ERR_IO; goto fail; }
    rc = recover(db, size);
    if (rc) goto fail;

    *out = db;
    return KV_OK;

fail:
    db->vfs->close(db->vfs->ctx, db->file);
fail_nofile:
    pthread_mutex_destroy(&db->mu);
    db_free_mem(db);
    free(db);
    return rc;
}

int kv_checkpoint(kv_db_t *db)
{
    if (!db) return KV_ERR_INVALID;
    pthread_mutex_lock(&db->mu);
    int rc = KV_OK;
    if (db->broken || db->vfs->fsync(db->vfs->ctx, db->file)) rc = KV_ERR_IO;
    pthread_mutex_unlock(&db->mu);
    return rc;
}

int kv_close(kv_db_t *db)
{
    if (!db) return KV_ERR_INVALID;
    pthread_mutex_lock(&db->mu);
    if (db->nlive > 0) {
        pthread_mutex_unlock(&db->mu);
        return KV_ERR_INVALID;
    }
    int rc = KV_OK;
    if (!db->broken && db->vfs->fsync(db->vfs->ctx, db->file)) rc = KV_ERR_IO;
    if (db->broken) rc = KV_ERR_IO;
    if (db->vfs->close(db->vfs->ctx, db->file) && rc == KV_OK) rc = KV_ERR_IO;
    pthread_mutex_unlock(&db->mu);
    pthread_mutex_destroy(&db->mu);
    db_free_mem(db);
    free(db);
    return rc;
}

/* ------------------------------------------------------------------ */
/* Transactions                                                        */
/* ------------------------------------------------------------------ */

static void txn_free(kv_txn_t *t)
{
    kv_db_t *db = t->db;
    for (size_t i = 0; i < t->nw; i++) { free(t->w[i].key); free(t->w[i].val); }
    for (size_t i = 0; i < t->nrp; i++) free(t->rp[i].key);
    for (size_t i = 0; i < t->nrr; i++) { free(t->rr[i].s); free(t->rr[i].e); }
    free(t->w); free(t->rp); free(t->rr);
    free(t);
    pthread_mutex_lock(&db->mu);
    db->nlive--;
    pthread_mutex_unlock(&db->mu);
}

int kv_begin(kv_db_t *db, unsigned flags, kv_txn_t **out)
{
    if (!out) return KV_ERR_INVALID;
    *out = NULL;
    if (!db || (flags != KV_TXN_READ_WRITE && flags != KV_TXN_READ_ONLY))
        return KV_ERR_INVALID;
    kv_txn_t *t = calloc(1, sizeof *t);
    if (!t) return KV_ERR_NOMEM;
    t->db = db;
    t->flags = flags;
    pthread_mutex_lock(&db->mu);
    t->snap = db->seq;
    db->nlive++;
    pthread_mutex_unlock(&db->mu);
    *out = t;
    return KV_OK;
}

static size_t w_lb(const kv_txn_t *t, const uint8_t *k, size_t kl, bool *found)
{
    size_t lo = 0, hi = t->nw;
    while (lo < hi) {
        size_t mid = lo + (hi - lo) / 2;
        if (keycmp(t->w[mid].key, t->w[mid].klen, k, kl) < 0) lo = mid + 1;
        else hi = mid;
    }
    *found = lo < t->nw && keycmp(t->w[lo].key, t->w[lo].klen, k, kl) == 0;
    return lo;
}

static int check_key(const uint8_t *key, size_t klen)
{
    return (!key || klen < 1 || klen > KV_MAX_KEY_LEN) ? KV_ERR_INVALID : KV_OK;
}

static int record_point(kv_txn_t *t, const uint8_t *k, size_t kl)
{
    if (t->nrp == t->crp) {
        size_t nc = t->crp ? t->crp * 2 : 8;
        rpt_t *n = realloc(t->rp, nc * sizeof *n);
        if (!n) return KV_ERR_NOMEM;
        t->rp = n; t->crp = nc;
    }
    uint8_t *c = dup_bytes(k, kl);
    if (!c) return KV_ERR_NOMEM;
    t->rp[t->nrp++] = (rpt_t){ c, kl };
    return KV_OK;
}

static int copy_out(const uint8_t *v, size_t vl, uint8_t **val, size_t *vlen)
{
    *vlen = vl;
    if (vl == 0) { *val = NULL; return KV_OK; }
    uint8_t *c = dup_bytes(v, vl);
    if (!c) return KV_ERR_NOMEM;
    *val = c;
    return KV_OK;
}

int kv_get(kv_txn_t *t, const uint8_t *key, size_t klen, uint8_t **val, size_t *vlen)
{
    if (!t || !val || !vlen) return KV_ERR_INVALID;
    *val = NULL; *vlen = 0;
    if (check_key(key, klen)) return KV_ERR_INVALID;

    bool f;
    size_t i = w_lb(t, key, klen, &f);
    if (f) {
        if (t->w[i].del) return KV_ERR_NOT_FOUND;
        return copy_out(t->w[i].val, t->w[i].vlen, val, vlen);
    }

    int rc = record_point(t, key, klen);
    if (rc) return rc;

    kv_db_t *db = t->db;
    pthread_mutex_lock(&db->mu);
    size_t j = db_lb(db, key, klen, &f);
    const ver_t *v = f ? ent_visible(&db->e[j], t->snap) : NULL;
    if (!v || v->tomb) rc = KV_ERR_NOT_FOUND;
    else rc = copy_out(v->val, v->vlen, val, vlen);
    pthread_mutex_unlock(&db->mu);
    return rc;
}

static int w_set(kv_txn_t *t, const uint8_t *k, size_t kl,
                 const uint8_t *v, size_t vl, bool del)
{
    bool f;
    size_t i = w_lb(t, k, kl, &f);
    uint8_t *vc = NULL;
    if (!del && vl) {
        vc = dup_bytes(v, vl);
        if (!vc) return KV_ERR_NOMEM;
    }
    if (f) {
        free(t->w[i].val);
        t->w[i].val = vc; t->w[i].vlen = del ? 0 : vl; t->w[i].del = del;
        return KV_OK;
    }
    if (t->nw == t->cw) {
        size_t nc = t->cw ? t->cw * 2 : 8;
        wop_t *n = realloc(t->w, nc * sizeof *n);
        if (!n) { free(vc); return KV_ERR_NOMEM; }
        t->w = n; t->cw = nc;
    }
    uint8_t *kc = dup_bytes(k, kl);
    if (!kc) { free(vc); return KV_ERR_NOMEM; }
    memmove(&t->w[i + 1], &t->w[i], (t->nw - i) * sizeof(wop_t));
    t->w[i] = (wop_t){ kc, kl, vc, del ? 0 : vl, del };
    t->nw++;
    return KV_OK;
}

int kv_put(kv_txn_t *t, const uint8_t *key, size_t klen,
           const uint8_t *val, size_t vlen)
{
    if (!t || check_key(key, klen) || vlen > KV_MAX_VALUE_LEN || (vlen && !val))
        return KV_ERR_INVALID;
    if (t->flags & KV_TXN_READ_ONLY) return KV_ERR_READONLY;
    return w_set(t, key, klen, val, vlen, false);
}

int kv_delete(kv_txn_t *t, const uint8_t *key, size_t klen)
{
    if (!t || check_key(key, klen)) return KV_ERR_INVALID;
    if (t->flags & KV_TXN_READ_ONLY) return KV_ERR_READONLY;

    bool f;
    size_t i = w_lb(t, key, klen, &f);
    if (f) {
        if (t->w[i].del) return KV_ERR_NOT_FOUND;
        return w_set(t, key, klen, NULL, 0, true);
    }
    int rc = record_point(t, key, klen);
    if (rc) return rc;

    kv_db_t *db = t->db;
    pthread_mutex_lock(&db->mu);
    size_t j = db_lb(db, key, klen, &f);
    const ver_t *v = f ? ent_visible(&db->e[j], t->snap) : NULL;
    bool visible = v && !v->tomb;
    pthread_mutex_unlock(&db->mu);
    if (!visible) return KV_ERR_NOT_FOUND;
    return w_set(t, key, klen, NULL, 0, true);
}

/* Caller holds db->mu. */
static bool has_conflict(kv_db_t *db, const kv_txn_t *t)
{
    for (size_t i = 0; i < t->nrp; i++) {
        bool f;
        size_t j = db_lb(db, t->rp[i].key, t->rp[i].klen, &f);
        if (f && db->e[j].v[db->e[j].nv - 1].seq > t->snap) return true;
    }
    for (size_t i = 0; i < t->nrr; i++) {
        const rng_t *r = &t->rr[i];
        bool f;
        size_t j = r->s ? db_lb(db, r->s, r->sl, &f) : 0;
        for (; j < db->n; j++) {
            const ent_t *e = &db->e[j];
            if (r->e && keycmp(e->key, e->klen, r->e, r->el) >= 0) break;
            if (e->v[e->nv - 1].seq > t->snap) return true;
        }
    }
    return false;
}

static uint8_t *encode_record(const kv_txn_t *t, uint64_t seq, size_t *outlen)
{
    size_t plen = 12;
    for (size_t i = 0; i < t->nw; i++) plen += 9 + t->w[i].klen + t->w[i].vlen;
    if (plen > MAX_REC) return NULL;
    uint8_t *b = malloc(REC_HDR + plen);
    if (!b) return NULL;
    uint8_t *p = b + REC_HDR;
    put64(p, seq);
    put32(p + 8, (uint32_t)t->nw);
    size_t pos = 12;
    for (size_t i = 0; i < t->nw; i++) {
        const wop_t *w = &t->w[i];
        p[pos] = w->del ? 1 : 0;
        put32(p + pos + 1, (uint32_t)w->klen);
        put32(p + pos + 5, (uint32_t)w->vlen);
        pos += 9;
        memcpy(p + pos, w->key, w->klen); pos += w->klen;
        if (w->vlen) memcpy(p + pos, w->val, w->vlen);
        pos += w->vlen;
    }
    put32(b, (uint32_t)plen);
    uint32_t c = crc32_upd(0, b, 4);
    c = crc32_upd(c, p, plen);
    put32(b + 4, c);
    *outlen = REC_HDR + plen;
    return b;
}

int kv_commit(kv_txn_t *t)
{
    if (!t) return KV_ERR_INVALID;
    kv_db_t *db = t->db;
    int rc = KV_OK;

    if (t->nw > 0) {
        pthread_mutex_lock(&db->mu);
        if (db->broken) {
            rc = KV_ERR_IO;
        } else if (has_conflict(db, t)) {
            rc = KV_ERR_CONFLICT;
        } else {
            uint64_t seq = db->seq + 1;
            size_t n = 0;
            uint8_t *rec = encode_record(t, seq, &n);
            if (!rec) {
                rc = KV_ERR_NOMEM;
            } else {
                const kv_vfs_t *v = db->vfs;
                if (v->pwrite(v->ctx, db->file, rec, n, db->end) ||
                    (db->o.sync_on_commit && v->fsync(v->ctx, db->file))) {
                    /* Best effort: remove the possibly half-written record. */
                    if (v->truncate(v->ctx, db->file, db->end)) db->broken = true;
                    rc = KV_ERR_IO;
                } else {
                    db->end += n;
                    for (size_t i = 0; i < t->nw && rc == KV_OK; i++) {
                        const wop_t *w = &t->w[i];
                        rc = db_apply(db, seq, w->key, w->klen, w->val, w->vlen, w->del);
                    }
                    if (rc) db->broken = true;   /* memory and log now disagree */
                    else db->seq = seq;
                }
                free(rec);
            }
        }
        pthread_mutex_unlock(&db->mu);
    }
    txn_free(t);
    return rc;
}

int kv_abort(kv_txn_t *t)
{
    if (!t) return KV_ERR_INVALID;
    txn_free(t);
    return KV_OK;
}

/* ------------------------------------------------------------------ */
/* Range scan                                                          */
/* ------------------------------------------------------------------ */

static int iter_emit(kv_iter_t *it, const uint8_t *k, size_t kl,
                     const uint8_t *v, size_t vl)
{
    if (it->n == it->cap) {
        size_t nc = it->cap ? it->cap * 2 : 16;
        item_t *n = realloc(it->items, nc * sizeof *n);
        if (!n) return KV_ERR_NOMEM;
        it->items = n; it->cap = nc;
    }
    item_t *x = &it->items[it->n];
    x->k = dup_bytes(k, kl);
    x->v = vl ? dup_bytes(v, vl) : NULL;
    if (!x->k || (vl && !x->v)) { free(x->k); free(x->v); return KV_ERR_NOMEM; }
    x->kl = kl; x->vl = vl;
    it->n++;
    return KV_OK;
}

static void iter_free(kv_iter_t *it)
{
    for (size_t i = 0; i < it->n; i++) { free(it->items[i].k); free(it->items[i].v); }
    free(it->items);
    free(it);
}

int kv_iter_open(kv_txn_t *t, const uint8_t *start, size_t slen,
                 const uint8_t *end, size_t elen, kv_iter_t **out)
{
    if (!out) return KV_ERR_INVALID;
    *out = NULL;
    if (!t) return KV_ERR_INVALID;

    /* Record the whole range as read (conservative). */
    if (t->nrr == t->crr) {
        size_t nc = t->crr ? t->crr * 2 : 4;
        rng_t *n = realloc(t->rr, nc * sizeof *n);
        if (!n) return KV_ERR_NOMEM;
        t->rr = n; t->crr = nc;
    }
    rng_t r = { NULL, NULL, 0, 0 };
    if (start) { r.s = dup_bytes(start, slen); r.sl = slen; if (!r.s) return KV_ERR_NOMEM; }
    if (end)   { r.e = dup_bytes(end, elen);   r.el = elen;   if (!r.e) { free(r.s); return KV_ERR_NOMEM; } }
    t->rr[t->nrr++] = r;

    kv_db_t *db = t->db;
    kv_iter_t *it = calloc(1, sizeof *it);
    if (!it) return KV_ERR_NOMEM;
    it->db = db;

    int rc = KV_OK;
    pthread_mutex_lock(&db->mu);
    bool f;
    size_t i = start ? db_lb(db, start, slen, &f) : 0;
    size_t j = start ? w_lb(t, start, slen, &f) : 0;
    for (;;) {
        const ent_t *e = NULL;
        const ver_t *vv = NULL;
        while (i < db->n) {
            const ent_t *c = &db->e[i];
            if (end && keycmp(c->key, c->klen, end, elen) >= 0) { i = db->n; break; }
            vv = ent_visible(c, t->snap);
            if (vv && !vv->tomb) { e = c; break; }
            i++;
        }
        const wop_t *w = NULL;
        if (j < t->nw) {
            w = &t->w[j];
            if (end && keycmp(w->key, w->klen, end, elen) >= 0) { j = t->nw; w = NULL; }
        }
        if (!e && !w) break;
        int c = !e ? 1 : (!w ? -1 : keycmp(e->key, e->klen, w->key, w->klen));
        if (c < 0) {
            rc = iter_emit(it, e->key, e->klen, vv->val, vv->vlen);
            i++;
        } else {
            if (c == 0) i++;
            if (!w->del) rc = iter_emit(it, w->key, w->klen, w->val, w->vlen);
            j++;
        }
        if (rc) break;
    }
    if (!rc) db->nlive++;
    pthread_mutex_unlock(&db->mu);

    if (rc) { iter_free(it); return rc; }
    *out = it;
    return KV_OK;
}

int kv_iter_next(kv_iter_t *it, const uint8_t **key, size_t *klen,
                 const uint8_t **val, size_t *vlen)
{
    if (!it || !key || !klen || !val || !vlen) return KV_ERR_INVALID;
    if (it->pos >= it->n) return KV_DONE;
    const item_t *x = &it->items[it->pos++];
    *key = x->k; *klen = x->kl;
    *val = x->v; *vlen = x->vl;
    return KV_OK;
}

void kv_iter_close(kv_iter_t *it)
{
    if (!it) return;
    kv_db_t *db = it->db;
    iter_free(it);
    pthread_mutex_lock(&db->mu);
    db->nlive--;
    pthread_mutex_unlock(&db->mu);
}

/*
 * Known gaps (intentional for a starter):
 *   1. Memory: the whole dataset and every version live in RAM, and old
 *      versions are never garbage-collected. cache_bytes is ignored. A real
 *      engine needs an on-disk index (B-tree/LSM) plus a bounded cache.
 *   2. Corruption vs torn tail: recovery stops at the first bad record, so
 *      bit-rot in the middle of the durable log silently drops everything
 *      after it instead of returning KV_ERR_CORRUPT. Fix: after a bad
 *      record, scan ahead for a later valid record (seq > expected); if one
 *      exists the damage is mid-log, not a torn tail.
 *   3. Log never compacts; kv_checkpoint only fsyncs.
 *   4. A VFS fault during commit after partial write is handled by
 *      truncating back; if truncate also fails the db refuses commits.
 *   5. Iterators materialise their whole range (copy) at open time.
 */