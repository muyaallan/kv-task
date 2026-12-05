#!/bin/bash
set -euo pipefail
cat > /app/src/kv.c <<'KV_REF_EOF'
/*
 * kv.c -- reference implementation of kv_api.h.
 *
 * Design:
 *   - One append-only file "<path>.kvlog" of 4 KiB checksummed pages. Page 0 is a header.
 *     A commit appends its new B+tree pages (copy-on-write) followed by one META page
 *     {seq, root, first_pg, sync_seq}. Pages are never overwritten, so any page is
 *     either intact (CRC + page-number check) or detectably damaged.
 *   - Recovery scans pages in order and accepts commit N only if its META is valid, the
 *     seq chain is unbroken and every page of the commit checks out. The first invalid
 *     commit ends the log. If a later valid META has sync_seq >= that commit's seq, the
 *     damaged commit had been made durable (fsync) before it: the damage is corruption
 *     (KV_ERR_CORRUPT). Otherwise it is an unsynced/torn tail and is discarded.
 *   - Memory is bounded: a page cache of cache_bytes/4096 pages, streaming iterators, and
 *     a capped history of recent write sets used for serializable (backward) validation.
 *   - Snapshots are free: a transaction pins the root and seq it started at.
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
/* ---- stage 1: POSIX VFS + checksummed page file + bounded cache ---- */
#define PG_SIZE    4096u
#define PG_HDR     16u            /* crc32 | type u8 | pad[3] | pgno u64 */
#define PG_PAYLOAD (PG_SIZE - PG_HDR)

static uint32_t crc_tab[256];
static pthread_once_t crc_once = PTHREAD_ONCE_INIT;
static void crc_init(void)
{
    for (uint32_t i = 0; i < 256; i++) {
        uint32_t c = i;
        for (int k = 0; k < 8; k++) c = (c & 1) ? 0xEDB88320u ^ (c >> 1) : c >> 1;
        crc_tab[i] = c;
    }
}
static uint32_t crc32_upd(uint32_t crc, const void *p, size_t n)
{
    const uint8_t *b = p;
    pthread_once(&crc_once, crc_init);
    crc = ~crc;
    while (n--) crc = crc_tab[(crc ^ *b++) & 0xff] ^ (crc >> 8);
    return ~crc;
}
static void put32(uint8_t *p, uint32_t v) { p[0]=(uint8_t)v; p[1]=(uint8_t)(v>>8); p[2]=(uint8_t)(v>>16); p[3]=(uint8_t)(v>>24); }
static void put64(uint8_t *p, uint64_t v) { put32(p,(uint32_t)v); put32(p+4,(uint32_t)(v>>32)); }
static uint32_t get32(const uint8_t *p) { return (uint32_t)p[0]|((uint32_t)p[1]<<8)|((uint32_t)p[2]<<16)|((uint32_t)p[3]<<24); }
static uint64_t get64(const uint8_t *p) { return (uint64_t)get32(p)|((uint64_t)get32(p+4)<<32); }

/* ---- default POSIX VFS (EINTR-safe, full-length read/write loops) ---- */
typedef struct { int fd; } pfile_t;
static int px_open(void *ctx, const char *path, int create, void **file)
{
    (void)ctx;
    int fd;
    do fd = open(path, O_RDWR | (create ? O_CREAT : 0), 0644); while (fd < 0 && errno == EINTR);
    if (fd < 0) return 1;
    pfile_t *f = malloc(sizeof *f);
    if (!f) { close(fd); return 1; }
    f->fd = fd; *file = f; return 0;
}
static int px_close(void *ctx, void *file)
{
    (void)ctx; pfile_t *f = file; int r = close(f->fd); free(f); return r ? 1 : 0;
}
static int px_pread(void *ctx, void *file, void *buf, size_t len, uint64_t off, size_t *nread)
{
    (void)ctx; pfile_t *f = file; size_t got = 0;
    while (got < len) {
        ssize_t r = pread(f->fd, (uint8_t *)buf + got, len - got, (off_t)(off + got));
        if (r < 0) { if (errno == EINTR) continue; return 1; }
        if (r == 0) break;
        got += (size_t)r;
    }
    *nread = got; return 0;
}
static int px_pwrite(void *ctx, void *file, const void *buf, size_t len, uint64_t off)
{
    (void)ctx; pfile_t *f = file; size_t put = 0;
    while (put < len) {
        ssize_t r = pwrite(f->fd, (const uint8_t *)buf + put, len - put, (off_t)(off + put));
        if (r < 0) { if (errno == EINTR) continue; return 1; }
        put += (size_t)r;
    }
    return 0;
}
static int px_fsync(void *ctx, void *file)
{
    (void)ctx; pfile_t *f = file; int r;
    do r = fsync(f->fd); while (r < 0 && errno == EINTR);
    return r ? 1 : 0;
}
static int px_truncate(void *ctx, void *file, uint64_t len)
{
    (void)ctx; pfile_t *f = file; int r;
    do r = ftruncate(f->fd, (off_t)len); while (r < 0 && errno == EINTR);
    return r ? 1 : 0;
}
static int px_file_size(void *ctx, void *file, uint64_t *size)
{
    (void)ctx; pfile_t *f = file; struct stat st;
    if (fstat(f->fd, &st)) return 1;
    *size = (uint64_t)st.st_size; return 0;
}
static int px_unlink(void *ctx, const char *path) { (void)ctx; return unlink(path) ? 1 : 0; }
static const kv_vfs_t posix_vfs = { NULL, px_open, px_close, px_pread, px_pwrite,
                                    px_fsync, px_truncate, px_file_size, px_unlink };

/* ---- pager ---- */
typedef struct pg {
    uint64_t no;
    struct pg *hnext, *lprev, *lnext, *dnext;
    int pins;
    bool dirty;
    uint8_t d[PG_SIZE];
} pg_t;
#define PG_TYPE(p)    ((p)->d[4])
#define PG_DATA(p)    ((p)->d + PG_HDR)

typedef struct {
    const kv_vfs_t *vfs; void *file;
    uint64_t npages;              /* page numbers handed out so far */
    size_t cap, count;            /* cache capacity / resident pages */
    pg_t **hash; size_t nhash;    /* nhash is a power of two */
    pg_t *mru, *lru;
    pg_t *dhead, *dtail;          /* dirty pages in allocation (= pgno) order */
} pager_t;

static size_t pg_hash(const pager_t *p, uint64_t no) { return (size_t)((no * 0x9E3779B97F4A7C15ull) >> 20) & (p->nhash - 1); }
static void lru_unlink(pager_t *p, pg_t *g)
{
    if (g->lprev) g->lprev->lnext = g->lnext; else p->mru = g->lnext;
    if (g->lnext) g->lnext->lprev = g->lprev; else p->lru = g->lprev;
    g->lprev = g->lnext = NULL;
}
static void lru_push(pager_t *p, pg_t *g)
{
    g->lprev = NULL; g->lnext = p->mru;
    if (p->mru) p->mru->lprev = g; else p->lru = g;
    p->mru = g;
}
static void hash_remove(pager_t *p, pg_t *g)
{
    pg_t **pp = &p->hash[pg_hash(p, g->no)];
    while (*pp != g) pp = &(*pp)->hnext;
    *pp = g->hnext;
}
static bool evict_one(pager_t *p)
{
    for (pg_t *g = p->lru; g; g = g->lprev) {
        if (g->pins == 0 && !g->dirty) {
            lru_unlink(p, g); hash_remove(p, g); free(g); p->count--;
            return true;
        }
    }
    return false;
}
static void make_room(pager_t *p) { while (p->count >= p->cap && evict_one(p)) {} }
static void insert(pager_t *p, pg_t *g)
{
    size_t h = pg_hash(p, g->no);
    g->hnext = p->hash[h]; p->hash[h] = g;
    lru_push(p, g); p->count++;
}

static int pager_init(pager_t *p, const kv_vfs_t *vfs, void *file, size_t cache_bytes, uint64_t file_bytes)
{
    memset(p, 0, sizeof *p);
    p->vfs = vfs; p->file = file;
    p->cap = cache_bytes / PG_SIZE; if (p->cap < 16) p->cap = 16;
    p->nhash = 64; while (p->nhash < p->cap * 2) p->nhash <<= 1;
    p->hash = calloc(p->nhash, sizeof *p->hash);
    if (!p->hash) return KV_ERR_NOMEM;
    p->npages = file_bytes / PG_SIZE;
    return KV_OK;
}
static void pager_destroy(pager_t *p)
{
    pg_t *g = p->mru;
    while (g) { pg_t *n = g->lnext; free(g); g = n; }
    free(p->hash);
    memset(p, 0, sizeof *p);
}

/* Pin a page for reading. KV_ERR_CORRUPT on checksum / identity mismatch. */
static int pager_get(pager_t *p, uint64_t no, pg_t **out)
{
    for (pg_t *g = p->hash[pg_hash(p, no)]; g; g = g->hnext)
        if (g->no == no) { lru_unlink(p, g); lru_push(p, g); g->pins++; *out = g; return KV_OK; }
    if (no >= p->npages) return KV_ERR_INVALID;
    make_room(p);
    pg_t *g = malloc(sizeof *g);
    if (!g) return KV_ERR_NOMEM;
    size_t got;
    if (p->vfs->pread(p->vfs->ctx, p->file, g->d, PG_SIZE, no * PG_SIZE, &got)) { free(g); return KV_ERR_IO; }
    if (got != PG_SIZE || get64(g->d + 8) != no ||
        get32(g->d) != crc32_upd(0, g->d + 4, PG_SIZE - 4)) { free(g); return KV_ERR_CORRUPT; }
    g->no = no; g->pins = 1; g->dirty = false; g->dnext = NULL;
    insert(p, g);
    *out = g; return KV_OK;
}

/* Allocate a fresh zeroed page at the end of the file; stays resident until flushed. */
static int pager_alloc(pager_t *p, uint8_t type, pg_t **out)
{
    make_room(p);
    pg_t *g = calloc(1, sizeof *g);
    if (!g) return KV_ERR_NOMEM;
    g->no = p->npages++; g->pins = 1; g->dirty = true;
    g->d[4] = type;
    insert(p, g);
    if (p->dtail) p->dtail->dnext = g; else p->dhead = g;
    p->dtail = g;
    *out = g; return KV_OK;
}
static void pager_unpin(pager_t *p, pg_t *g) { (void)p; g->pins--; }

/* Seal and write all dirty pages (batched into contiguous runs). Does not fsync. */
#define RUN_PAGES 32u
static int pager_flush(pager_t *p)
{
    if (!p->dhead) return KV_OK;
    uint8_t *buf = malloc((size_t)RUN_PAGES * PG_SIZE);
    if (!buf) return KV_ERR_NOMEM;
    int rc = KV_OK;
    pg_t *g = p->dhead;
    while (g && rc == KV_OK) {
        uint64_t first = g->no; unsigned n = 0;
        pg_t *run_end = g;
        while (g && n < RUN_PAGES && g->no == first + n) {
            put64(g->d + 8, g->no);
            put32(g->d, crc32_upd(0, g->d + 4, PG_SIZE - 4));
            memcpy(buf + (size_t)n * PG_SIZE, g->d, PG_SIZE);
            run_end = g; n++; g = g->dnext;
        }
        (void)run_end;
        if (p->vfs->pwrite(p->vfs->ctx, p->file, buf, (size_t)n * PG_SIZE, first * PG_SIZE)) rc = KV_ERR_IO;
    }
    free(buf);
    if (rc) return rc;
    for (g = p->dhead; g;) { pg_t *n = g->dnext; g->dirty = false; g->dnext = NULL; g = n; }
    p->dhead = p->dtail = NULL;
    while (p->count > p->cap && evict_one(p)) {}   /* trim back to budget once pages are clean */
    return KV_OK;
}

/* Drop every dirty page and return the allocator to `base` (all pages must be unpinned). */
static void pager_rollback(pager_t *p, uint64_t base)
{
    for (pg_t *g = p->dhead; g;) {
        pg_t *n = g->dnext;
        lru_unlink(p, g); hash_remove(p, g); free(g); p->count--;
        g = n;
    }
    p->dhead = p->dtail = NULL;
    p->npages = base;
}

/* Drop every cached page numbered >= base (dirty or clean, all unpinned) and move the allocator back. */
__attribute__((unused)) static void pager_truncate_to(pager_t *p, uint64_t base)
{
    for (pg_t *g = p->mru; g;) {
        pg_t *n = g->lnext;
        if (g->no >= base) { lru_unlink(p, g); hash_remove(p, g); free(g); p->count--; }
        g = n;
    }
    p->dhead = p->dtail = NULL;
    p->npages = base;
}/* ---- stage 2: copy-on-write B+tree over the pager ----
 * Page 0 is reserved (file header); root pgno 0 means "empty tree".
 * Leaf/internal payload: [u16 n][u16 slot[n]][cells...].
 *   leaf cell: u16 klen | u32 vlen | u8 kind | key | (kind0: value bytes | kind1: u64 overflow head)
 *   int  cell: u16 klen | key | u64 child     (child i covers [key_i, key_i+1); i=0 is catch-all low)
 * Overflow page payload: u64 next | data.  Pages are never modified after flush. */
#ifndef KV_MAX_KEY_LEN
#define KV_MAX_KEY_LEN   1024u
#define KV_MAX_VALUE_LEN 65536u
#endif
#define T_LEAF 1
#define T_INT  2
#define T_OVF  3
#define INLINE_MAX 512u
#define OVF_DATA   (PG_PAYLOAD - 8u)
#define BT_MAXDEPTH 24

static void put16(uint8_t *p, unsigned v) { p[0] = (uint8_t)v; p[1] = (uint8_t)(v >> 8); }
static unsigned get16(const uint8_t *p) { return (unsigned)p[0] | ((unsigned)p[1] << 8); }

static int keycmp(const uint8_t *a, size_t al, const uint8_t *b, size_t bl)
{
    size_t m = al < bl ? al : bl;
    int c = m ? memcmp(a, b, m) : 0;
    if (c) return c;
    return al < bl ? -1 : (al > bl ? 1 : 0);
}

/* A pointer inside a checksummed page that is out of range means corruption. */
static int get_page(pager_t *p, uint64_t no, pg_t **g)
{
    if (no == 0) return KV_ERR_CORRUPT;
    int rc = pager_get(p, no, g);
    return rc == KV_ERR_INVALID ? KV_ERR_CORRUPT : rc;
}

typedef struct { const uint8_t *key; uint32_t klen; const uint8_t *val; uint32_t vlen; uint64_t ovf; } lent_t;
typedef struct { const uint8_t *key; uint32_t klen; uint64_t pg; } ient_t;
typedef struct { const uint8_t *key; size_t klen; const uint8_t *val; size_t vlen; bool del; } bop_t;

static int leaf_cell(const uint8_t *d, unsigned n, unsigned i, lent_t *e)
{
    unsigned off = get16(d + 2 + 2 * i);
    if (off < 2 + 2 * n || off + 7 > PG_PAYLOAD) return KV_ERR_CORRUPT;
    const uint8_t *c = d + off;
    e->klen = get16(c); e->vlen = get32(c + 2);
    unsigned kind = c[6];
    if (kind > 1 || e->klen < 1 || e->klen > KV_MAX_KEY_LEN || e->vlen > KV_MAX_VALUE_LEN) return KV_ERR_CORRUPT;
    size_t need = 7 + (size_t)e->klen + (kind ? 8 : e->vlen);
    if (need > PG_PAYLOAD - off) return KV_ERR_CORRUPT;
    e->key = c + 7;
    if (kind) { e->ovf = get64(c + 7 + e->klen); e->val = NULL; if (!e->ovf || e->vlen <= INLINE_MAX) return KV_ERR_CORRUPT; }
    else      { e->ovf = 0; e->val = c + 7 + e->klen; if (e->vlen > INLINE_MAX) return KV_ERR_CORRUPT; }
    return KV_OK;
}
static int int_cell(const uint8_t *d, unsigned n, unsigned i, ient_t *e)
{
    unsigned off = get16(d + 2 + 2 * i);
    if (off < 2 + 2 * n || off + 2 > PG_PAYLOAD) return KV_ERR_CORRUPT;
    e->klen = get16(d + off);
    if (e->klen < 1 || e->klen > KV_MAX_KEY_LEN || (size_t)off + 2 + e->klen + 8 > PG_PAYLOAD) return KV_ERR_CORRUPT;
    e->key = d + off + 2;
    e->pg = get64(d + off + 2 + e->klen);
    return e->pg ? KV_OK : KV_ERR_CORRUPT;
}

/* ---- per-operation arena ---- */
typedef struct ablk { struct ablk *next; size_t used, cap; uint8_t d[]; } ablk;
typedef struct { ablk *head; } arena_t;
static void *ar_alloc(arena_t *a, size_t n)
{
    n = (n + 15) & ~(size_t)15;
    if (!a->head || a->head->cap - a->head->used < n) {
        size_t cap = n > 65536 ? n : 65536;
        ablk *b = malloc(sizeof *b + cap);
        if (!b) return NULL;
        b->next = a->head; b->used = 0; b->cap = cap; a->head = b;
    }
    void *p = a->head->d + a->head->used; a->head->used += n; return p;
}
static void ar_free(arena_t *a) { while (a->head) { ablk *n = a->head->next; free(a->head); a->head = n; } }

typedef struct { pager_t *p; arena_t ar; } btx_t;
typedef struct { ient_t *a; size_t n, cap; } ivec;

static const uint8_t *ar_dup(btx_t *x, const uint8_t *k, size_t n)
{
    uint8_t *q = ar_alloc(&x->ar, n ? n : 1);
    if (q && n) memcpy(q, k, n);
    return q;
}
static int iv_push(btx_t *x, ivec *v, const uint8_t *key, uint32_t kl, uint64_t pg)
{
    if (v->n == v->cap) {
        size_t nc = v->cap ? v->cap * 2 : 16;
        ient_t *na = ar_alloc(&x->ar, nc * sizeof *na);
        if (!na) return KV_ERR_NOMEM;
        if (v->n) memcpy(na, v->a, v->n * sizeof *na);
        v->a = na; v->cap = nc;
    }
    v->a[v->n++] = (ient_t){ key, kl, pg };
    return KV_OK;
}

/* ---- writing ---- */
static int write_ovf(btx_t *x, const uint8_t *v, size_t vl, uint64_t *head)
{
    size_t npg = (vl + OVF_DATA - 1) / OVF_DATA;
    for (size_t i = 0; i < npg; i++) {
        pg_t *g; int rc = pager_alloc(x->p, T_OVF, &g);
        if (rc) return rc;
        if (i == 0) *head = g->no;
        size_t c = vl - i * OVF_DATA; if (c > OVF_DATA) c = OVF_DATA;
        put64(PG_DATA(g), i + 1 < npg ? g->no + 1 : 0);   /* allocations are consecutive */
        memcpy(PG_DATA(g) + 8, v + i * OVF_DATA, c);
        pager_unpin(x->p, g);
    }
    return KV_OK;
}
static size_t lent_size(const lent_t *e) { return 2 + 7 + (size_t)e->klen + (e->ovf ? 8 : e->vlen); }
static size_t ient_size(const ient_t *e) { return 2 + 2 + (size_t)e->klen + 8; }

static int emit_leaf(btx_t *x, const lent_t *e, size_t n, uint64_t *pgno)
{
    pg_t *g; int rc = pager_alloc(x->p, T_LEAF, &g);
    if (rc) return rc;
    uint8_t *d = PG_DATA(g);
    put16(d, (unsigned)n);
    size_t off = 2 + 2 * n;
    for (size_t i = 0; i < n; i++) {
        put16(d + 2 + 2 * i, (unsigned)off);
        uint8_t *c = d + off;
        put16(c, e[i].klen); put32(c + 2, e[i].vlen); c[6] = e[i].ovf ? 1 : 0;
        memcpy(c + 7, e[i].key, e[i].klen);
        if (e[i].ovf) put64(c + 7 + e[i].klen, e[i].ovf);
        else if (e[i].vlen) memcpy(c + 7 + e[i].klen, e[i].val, e[i].vlen);
        off += lent_size(&e[i]) - 2;
    }
    *pgno = g->no;
    pager_unpin(x->p, g);
    return KV_OK;
}
static int emit_int(btx_t *x, const ient_t *e, size_t n, uint64_t *pgno)
{
    pg_t *g; int rc = pager_alloc(x->p, T_INT, &g);
    if (rc) return rc;
    uint8_t *d = PG_DATA(g);
    put16(d, (unsigned)n);
    size_t off = 2 + 2 * n;
    for (size_t i = 0; i < n; i++) {
        put16(d + 2 + 2 * i, (unsigned)off);
        uint8_t *c = d + off;
        put16(c, e[i].klen); memcpy(c + 2, e[i].key, e[i].klen); put64(c + 2 + e[i].klen, e[i].pg);
        off += ient_size(&e[i]) - 2;
    }
    *pgno = g->no;
    pager_unpin(x->p, g);
    return KV_OK;
}
static int pack_leaves(btx_t *x, const lent_t *e, size_t n, ivec *out)
{
    size_t i = 0;
    while (i < n) {
        size_t j = i, used = 2;
        while (j < n && used + lent_size(&e[j]) <= PG_PAYLOAD) used += lent_size(&e[j++]);
        uint64_t pgno; int rc = emit_leaf(x, e + i, j - i, &pgno);
        if (rc) return rc;
        const uint8_t *k = ar_dup(x, e[i].key, e[i].klen);
        if (!k) return KV_ERR_NOMEM;
        if ((rc = iv_push(x, out, k, e[i].klen, pgno))) return rc;
        i = j;
    }
    return KV_OK;
}
static int pack_internal(btx_t *x, const ivec *in, ivec *out)
{
    size_t i = 0;
    while (i < in->n) {
        size_t j = i, used = 2;
        while (j < in->n && used + ient_size(&in->a[j]) <= PG_PAYLOAD) used += ient_size(&in->a[j++]);
        uint64_t pgno; int rc = emit_int(x, in->a + i, j - i, &pgno);
        if (rc) return rc;
        const uint8_t *k = ar_dup(x, in->a[i].key, in->a[i].klen);
        if (!k) return KV_ERR_NOMEM;
        if ((rc = iv_push(x, out, k, in->a[i].klen, pgno))) return rc;
        i = j;
    }
    return KV_OK;
}

/* Merge sorted existing entries with sorted ops; emit the resulting leaves. */
static int leaf_merge_emit(btx_t *x, const lent_t *ex, size_t n, const bop_t *ops, size_t m, ivec *out)
{
    lent_t *r = ar_alloc(&x->ar, (n + m + 1) * sizeof *r);
    if (!r) return KV_ERR_NOMEM;
    size_t rn = 0, i = 0, j = 0;
    while (i < n || j < m) {
        int c = i >= n ? 1 : (j >= m ? -1 : keycmp(ex[i].key, ex[i].klen, ops[j].key, ops[j].klen));
        if (c < 0) { r[rn++] = ex[i++]; continue; }
        if (c == 0) i++;
        const bop_t *o = &ops[j++];
        if (o->del) continue;
        lent_t e = { o->key, (uint32_t)o->klen, o->val, (uint32_t)o->vlen, 0 };
        if (o->vlen > INLINE_MAX) {
            int rc = write_ovf(x, o->val, o->vlen, &e.ovf);
            if (rc) return rc;
            e.val = NULL;
        }
        r[rn++] = e;
    }
    return pack_leaves(x, r, rn, out);
}

static int apply_node(btx_t *x, uint64_t pgno, const bop_t *ops, size_t m, ivec *out, int depth)
{
    if (depth > BT_MAXDEPTH) return KV_ERR_CORRUPT;
    pg_t *g; int rc = get_page(x->p, pgno, &g);
    if (rc) return rc;
    const uint8_t *d = PG_DATA(g);
    unsigned n = get16(d);
    unsigned type = PG_TYPE(g);
    if ((type != T_LEAF && type != T_INT) || 2 + 2 * (size_t)n > PG_PAYLOAD || (type == T_INT && n == 0)) {
        pager_unpin(x->p, g); return KV_ERR_CORRUPT;
    }
    if (type == T_LEAF) {
        lent_t *ex = ar_alloc(&x->ar, (n + 1) * sizeof *ex);
        if (!ex) rc = KV_ERR_NOMEM;
        for (unsigned i = 0; !rc && i < n; i++) rc = leaf_cell(d, n, i, &ex[i]);
        if (!rc) rc = leaf_merge_emit(x, ex, n, ops, m, out);
        pager_unpin(x->p, g);
        return rc;
    }
    ient_t *ch = ar_alloc(&x->ar, n * sizeof *ch);
    if (!ch) rc = KV_ERR_NOMEM;
    for (unsigned i = 0; !rc && i < n; i++) rc = int_cell(d, n, i, &ch[i]);
    ivec nc = { 0 };
    size_t a = 0;
    for (unsigned j = 0; !rc && j < n; j++) {
        size_t b = a;
        if (j + 1 < n) while (b < m && keycmp(ops[b].key, ops[b].klen, ch[j + 1].key, ch[j + 1].klen) < 0) b++;
        else b = m;
        if (b > a) {
            size_t pos = nc.n;
            rc = apply_node(x, ch[j].pg, ops + a, b - a, &nc, depth + 1);
            if (!rc && nc.n > pos) { nc.a[pos].key = ch[j].key; nc.a[pos].klen = ch[j].klen; }
            a = b;
        } else rc = iv_push(x, &nc, ch[j].key, ch[j].klen, ch[j].pg);
    }
    if (!rc && nc.n) rc = pack_internal(x, &nc, out);
    pager_unpin(x->p, g);
    return rc;
}

/* Apply a batch of ops (sorted by key, unique keys) to `root`; new pages are dirty in the pager.
 * On error the caller rolls the pager back. Deleting an absent key is a no-op. */
static int bt_apply(btx_t *x, uint64_t root, const bop_t *ops, size_t m, uint64_t *newroot)
{
    if (m == 0) { *newroot = root; return KV_OK; }
    ivec lst = { 0 };
    int rc = root == 0 ? leaf_merge_emit(x, NULL, 0, ops, m, &lst) : apply_node(x, root, ops, m, &lst, 0);
    while (!rc && lst.n > 1) { ivec up = { 0 }; rc = pack_internal(x, &lst, &up); lst = up; }
    if (rc) return rc;
    if (lst.n == 0) { *newroot = 0; return KV_OK; }
    uint64_t r = lst.a[0].pg;
    for (int depth = 0; ; depth++) {            /* collapse single-child roots */
        if (depth > BT_MAXDEPTH) return KV_ERR_CORRUPT;
        pg_t *g; rc = get_page(x->p, r, &g);
        if (rc) return rc;
        const uint8_t *d = PG_DATA(g);
        if (PG_TYPE(g) == T_INT && get16(d) == 1) {
            ient_t e; rc = int_cell(d, 1, 0, &e);
            pager_unpin(x->p, g);
            if (rc) return rc;
            r = e.pg;
        } else { pager_unpin(x->p, g); break; }
    }
    *newroot = r;
    return KV_OK;
}

/* ---- reading ---- */
static int read_ovf(pager_t *p, uint64_t head, size_t vlen, uint8_t *buf)
{
    uint64_t no = head; size_t got = 0;
    while (got < vlen) {
        pg_t *g; int rc = get_page(p, no, &g);
        if (rc) return rc;
        if (PG_TYPE(g) != T_OVF) { pager_unpin(p, g); return KV_ERR_CORRUPT; }
        size_t c = vlen - got; if (c > OVF_DATA) c = OVF_DATA;
        memcpy(buf + got, PG_DATA(g) + 8, c);
        got += c; no = get64(PG_DATA(g));
        pager_unpin(p, g);
    }
    return KV_OK;
}
static int load_value(pager_t *p, const lent_t *e, uint8_t **val, size_t *vl)
{
    *vl = e->vlen;
    if (e->vlen == 0) { *val = NULL; return KV_OK; }
    uint8_t *b = malloc(e->vlen);
    if (!b) return KV_ERR_NOMEM;
    int rc = e->ovf ? read_ovf(p, e->ovf, e->vlen, b) : (memcpy(b, e->val, e->vlen), KV_OK);
    if (rc) { free(b); return rc; }
    *val = b; return KV_OK;
}

/* Returns KV_OK (malloc'd value in *val), KV_ERR_NOT_FOUND, or an error.
 * val == NULL asks only whether the key exists (no value is read). */
static int bt_get(pager_t *p, uint64_t root, const uint8_t *k, size_t kl, uint8_t **val, size_t *vl)
{
    if (val) { *val = NULL; *vl = 0; }
    uint64_t cur = root;
    for (int depth = 0; cur; depth++) {
        if (depth > BT_MAXDEPTH) return KV_ERR_CORRUPT;
        pg_t *g; int rc = get_page(p, cur, &g);
        if (rc) return rc;
        const uint8_t *d = PG_DATA(g);
        unsigned n = get16(d);
        if (2 + 2 * (size_t)n > PG_PAYLOAD) { pager_unpin(p, g); return KV_ERR_CORRUPT; }
        if (PG_TYPE(g) == T_INT) {
            if (n == 0) { pager_unpin(p, g); return KV_ERR_CORRUPT; }
            unsigned lo = 1, hi = n; ient_t e;
            while (lo < hi) {
                unsigned mid = lo + (hi - lo) / 2;
                if ((rc = int_cell(d, n, mid, &e))) { pager_unpin(p, g); return rc; }
                if (keycmp(e.key, e.klen, k, kl) > 0) hi = mid; else lo = mid + 1;
            }
            rc = int_cell(d, n, lo - 1, &e);
            pager_unpin(p, g);
            if (rc) return rc;
            cur = e.pg;
            continue;
        }
        if (PG_TYPE(g) != T_LEAF) { pager_unpin(p, g); return KV_ERR_CORRUPT; }
        unsigned lo = 0, hi = n; lent_t e;
        while (lo < hi) {
            unsigned mid = lo + (hi - lo) / 2;
            if ((rc = leaf_cell(d, n, mid, &e))) { pager_unpin(p, g); return rc; }
            if (keycmp(e.key, e.klen, k, kl) < 0) lo = mid + 1; else hi = mid;
        }
        rc = KV_ERR_NOT_FOUND;
        if (lo < n) {
            if ((rc = leaf_cell(d, n, lo, &e))) { pager_unpin(p, g); return rc; }
            rc = keycmp(e.key, e.klen, k, kl) == 0 ? (val ? load_value(p, &e, val, vl) : KV_OK) : KV_ERR_NOT_FOUND;
        }
        pager_unpin(p, g);
        return rc;
    }
    return KV_ERR_NOT_FOUND;
}

/* ---- cursor: stack of pinned pages from root to leaf ---- */
typedef struct {
    pager_t *p;
    pg_t *pg[BT_MAXDEPTH]; unsigned idx[BT_MAXDEPTH]; int depth;   /* top is a leaf when depth > 0 */
    uint8_t *vbuf; size_t vcap;
} bt_cur_t;

static void cur_pop(bt_cur_t *c) { pager_unpin(c->p, c->pg[--c->depth]); }
static void bt_cur_close(bt_cur_t *c)
{
    while (c->depth > 0) cur_pop(c);
    free(c->vbuf); c->vbuf = NULL; c->vcap = 0;
}
static int cur_push(bt_cur_t *c, uint64_t no, pg_t **g)
{
    if (c->depth >= BT_MAXDEPTH) return KV_ERR_CORRUPT;
    int rc = get_page(c->p, no, g);
    if (rc) return rc;
    unsigned n = get16(PG_DATA(*g)), t = PG_TYPE(*g);
    if ((t != T_LEAF && t != T_INT) || 2 + 2 * (size_t)n > PG_PAYLOAD || (t == T_INT && n == 0)) {
        pager_unpin(c->p, *g); return KV_ERR_CORRUPT;
    }
    c->pg[c->depth] = *g; c->idx[c->depth] = 0; c->depth++;
    return KV_OK;
}
static int cur_descend_left(bt_cur_t *c, uint64_t no)
{
    for (;;) {
        pg_t *g; int rc = cur_push(c, no, &g);
        if (rc) return rc;
        if (PG_TYPE(g) == T_LEAF) return KV_OK;
        ient_t e; rc = int_cell(PG_DATA(g), get16(PG_DATA(g)), 0, &e);
        if (rc) return rc;
        no = e.pg;
    }
}
static int cur_norm(bt_cur_t *c)
{
    while (c->depth > 0 && c->idx[c->depth - 1] >= get16(PG_DATA(c->pg[c->depth - 1]))) {
        cur_pop(c);                               /* leaf exhausted */
        for (;;) {
            if (c->depth == 0) return KV_OK;
            pg_t *g = c->pg[c->depth - 1]; unsigned n = get16(PG_DATA(g));
            if (c->idx[c->depth - 1] + 1 < n) {
                unsigned i = ++c->idx[c->depth - 1];
                ient_t e; int rc = int_cell(PG_DATA(g), n, i, &e);
                if (rc) return rc;
                if ((rc = cur_descend_left(c, e.pg))) return rc;
                break;
            }
            cur_pop(c);
        }
    }
    return KV_OK;
}
/* Position at the first key >= k (k == NULL: first key). */
static int bt_seek(bt_cur_t *c, pager_t *p, uint64_t root, const uint8_t *k, size_t kl)
{
    memset(c, 0, sizeof *c); c->p = p;
    if (!root) return KV_OK;
    uint64_t no = root; int rc;
    for (;;) {
        pg_t *g; if ((rc = cur_push(c, no, &g))) goto fail;
        const uint8_t *d = PG_DATA(g); unsigned n = get16(d), top = (unsigned)c->depth - 1;
        if (PG_TYPE(g) == T_INT) {
            unsigned lo = 1, hi = n; ient_t e;
            while (k && lo < hi) {
                unsigned mid = lo + (hi - lo) / 2;
                if ((rc = int_cell(d, n, mid, &e))) goto fail;
                if (keycmp(e.key, e.klen, k, kl) > 0) hi = mid; else lo = mid + 1;
            }
            unsigned i = k ? lo - 1 : 0;
            c->idx[top] = i;
            if ((rc = int_cell(d, n, i, &e))) goto fail;
            no = e.pg;
            continue;
        }
        unsigned lo = 0, hi = n; lent_t e;
        while (k && lo < hi) {
            unsigned mid = lo + (hi - lo) / 2;
            if ((rc = leaf_cell(d, n, mid, &e))) goto fail;
            if (keycmp(e.key, e.klen, k, kl) < 0) lo = mid + 1; else hi = mid;
        }
        c->idx[top] = lo;
        break;
    }
    if ((rc = cur_norm(c))) goto fail;
    return KV_OK;
fail:
    bt_cur_close(c);
    return rc;
}
static bool bt_cur_valid(const bt_cur_t *c) { return c->depth > 0; }
static int bt_cur_entry(const bt_cur_t *c, lent_t *e)
{
    const uint8_t *d = PG_DATA(c->pg[c->depth - 1]);
    return leaf_cell(d, get16(d), c->idx[c->depth - 1], e);
}
/* Value pointer valid until the next call on this cursor. */
static int bt_cur_value(bt_cur_t *c, const lent_t *e, const uint8_t **v)
{
    if (!e->ovf) { *v = e->val; return KV_OK; }
    if (c->vcap < e->vlen) {
        uint8_t *nb = realloc(c->vbuf, e->vlen);
        if (!nb) return KV_ERR_NOMEM;
        c->vbuf = nb; c->vcap = e->vlen;
    }
    *v = c->vbuf;
    return read_ovf(c->p, e->ovf, e->vlen, c->vbuf);
}
static int bt_cur_next(bt_cur_t *c)
{
    c->idx[c->depth - 1]++;
    int rc = cur_norm(c);
    if (rc) bt_cur_close(c);
    return rc;
}/* ---- stage 3: database, transactions, recovery ---- */
#define T_META 4
#define T_SYNC 5
#define T_HDR  9
#define SYNC_MAGIC 0x53594e43u
#define HDR_MAGIC  "KVLOG002"
#define META_MAGIC 0x4d455441u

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
static uint8_t *dup_bytes(const uint8_t *p, size_t n)
{
    uint8_t *q = malloc(n ? n : 1);
    if (q && n) memcpy(q, p, n);
    return q;
}

typedef struct hent { struct hent *next; uint64_t seq; size_t n, bytes; uint8_t *blob; } hent_t;
typedef struct { uint8_t *key; size_t klen; uint8_t *val; size_t vlen; bool del; } wop_t;
typedef struct { uint8_t *key; size_t klen; } rpt_t;
typedef struct { uint8_t *s, *e; size_t sl, el; } rng_t;       /* NULL s/e = open */

struct kv_txn {
    kv_db_t *db;
    unsigned flags;
    uint64_t snap, root;
    wop_t *w;  size_t nw, cw;      /* sorted by key */
    rpt_t *rp; size_t nrp, crp;
    rng_t *rr; size_t nrr, crr;
    struct kv_txn *prev, *next;    /* live read-write list, guarded by db->mu */
    bool linked;
};

struct kv_db {
    kv_options_t o;
    const kv_vfs_t *vfs;
    void *file;
    char *logpath;
    pthread_mutex_t mu;            /* guards everything below and every pager access */
    pager_t pgr;
    uint64_t seq, root, synced_seq;
    int nlive;                     /* live transactions + iterators */
    bool broken;                   /* log state unknown: refuse commits */
    hent_t *hhead, *htail;         /* recent write sets, ascending seq */
    size_t hbytes, hcap;
    uint64_t hdrop;                /* highest seq dropped from the history */
    struct kv_txn *txns;           /* live read-write transactions */
};

/* ---- recovery ---- */
static bool meta_parse(const pg_t *g, uint64_t *seq, uint64_t *root, uint64_t *first, uint64_t *sync)
{
    const uint8_t *d = PG_DATA(g);
    if (PG_TYPE(g) != T_META || get32(d) != META_MAGIC) return false;
    *seq = get64(d + 4); *root = get64(d + 12); *first = get64(d + 20); *sync = get64(d + 28);
    return true;
}

static int init_file(kv_db_t *db)
{
    const kv_vfs_t *v = db->vfs; pager_t *p = &db->pgr;
    pager_truncate_to(p, 0);
    if (v->truncate(v->ctx, db->file, 0)) return KV_ERR_IO;
    pg_t *g; int rc = pager_alloc(p, T_HDR, &g);
    if (rc) return rc;
    memcpy(PG_DATA(g), HDR_MAGIC, 8); put32(PG_DATA(g) + 8, 1);
    pager_unpin(p, g);
    if ((rc = pager_flush(p))) return rc;
    if (v->fsync(v->ctx, db->file)) return KV_ERR_IO;
    db->seq = 0; db->root = 0; db->synced_seq = 0;
    return KV_OK;
}

static int recover(kv_db_t *db, uint64_t size)
{
    const kv_vfs_t *v = db->vfs; pager_t *p = &db->pgr;
    if (size < PG_SIZE) return init_file(db);

    pg_t *g; int rc = pager_get(p, 0, &g);
    if (rc == KV_OK) {
        bool ok = PG_TYPE(g) == T_HDR && !memcmp(PG_DATA(g), HDR_MAGIC, 8);
        pager_unpin(p, g);
        if (!ok) rc = KV_ERR_CORRUPT;
    }
    if (rc == KV_ERR_CORRUPT) {
        /* A bad header with nothing after it is an interrupted create: nothing was ever acknowledged. */
        if (size < 2 * PG_SIZE) return init_file(db);
        return KV_ERR_CORRUPT;
    }
    if (rc) return rc;

    uint64_t nfile = size / PG_SIZE, good_end = 1, bad = 0;
    bool has_bad = false;
    db->seq = 0; db->root = 0;
    for (uint64_t pg = 1; pg < nfile; pg++) {
        rc = pager_get(p, pg, &g);
        if (rc == KV_ERR_CORRUPT) { bad = pg; has_bad = true; break; }
        if (rc) return rc;
        unsigned t = PG_TYPE(g);
        if (t == T_META) {
            uint64_t seq, root, first, sync;
            bool ok = meta_parse(g, &seq, &root, &first, &sync) && seq == db->seq + 1 &&
                      first == good_end && first <= pg && sync < seq && root < pg;
            pager_unpin(p, g);
            if (!ok) { bad = pg; has_bad = true; break; }
            db->seq = seq; db->root = root; good_end = pg + 1;
        } else if (t == T_SYNC) {
            /* Marker: "every commit up to seq was fsynced". Only valid directly after a commit. */
            bool ok = get32(PG_DATA(g)) == SYNC_MAGIC && pg == good_end && get64(PG_DATA(g) + 4) == db->seq;
            pager_unpin(p, g);
            if (!ok) { bad = pg; has_bad = true; break; }
            good_end = pg + 1;
        } else if (t == T_LEAF || t == T_INT || t == T_OVF) {
            pager_unpin(p, g);
        } else { pager_unpin(p, g); bad = pg; has_bad = true; break; }
    }
    if (has_bad) {
        /* Damage inside the log. If a later commit vouches that this one was fsynced, it is corruption. */
        uint64_t s = db->seq + 1;
        for (uint64_t pg = bad; pg < nfile; pg++) {
            rc = pager_get(p, pg, &g);
            if (rc == KV_ERR_CORRUPT) continue;
            if (rc) return rc;
            uint64_t seq, root, first, sync;
            bool vouch = (meta_parse(g, &seq, &root, &first, &sync) && sync < seq && sync >= s) ||
                         (PG_TYPE(g) == T_SYNC && get32(PG_DATA(g)) == SYNC_MAGIC && get64(PG_DATA(g) + 4) >= s);
            pager_unpin(p, g);
            if (vouch) return KV_ERR_CORRUPT;
        }
    }
    /* Everything past good_end (incomplete commit, torn page, garbage) is discarded. */
    pager_truncate_to(p, good_end);
    if (size != good_end * PG_SIZE && v->truncate(v->ctx, db->file, good_end * PG_SIZE)) return KV_ERR_IO;
    if (v->fsync(v->ctx, db->file)) return KV_ERR_IO;
    db->synced_seq = db->seq;
    return KV_OK;
}

/* ---- history of recent write sets (serializable validation) ---- */
static void hist_trim(kv_db_t *db)     /* caller holds mu */
{
    uint64_t minsnap = db->seq;
    for (const kv_txn_t *t = db->txns; t; t = t->next) if (t->snap < minsnap) minsnap = t->snap;
    while (db->hhead && (db->hhead->seq <= minsnap || db->hbytes > db->hcap)) {
        hent_t *h = db->hhead;
        db->hhead = h->next; if (!db->hhead) db->htail = NULL;
        if (h->seq > db->hdrop) db->hdrop = h->seq;
        db->hbytes -= h->bytes;
        free(h);
    }
}
static void hist_push(kv_db_t *db, const kv_txn_t *t, uint64_t seq)
{
    size_t bytes = 0;
    for (size_t i = 0; i < t->nw; i++) bytes += 4 + t->w[i].klen;
    hent_t *h = malloc(sizeof *h + bytes);
    if (!h) { if (seq > db->hdrop) db->hdrop = seq; return; }   /* conservative: older txns will conflict */
    h->next = NULL; h->seq = seq; h->n = t->nw; h->bytes = bytes + sizeof *h; h->blob = (uint8_t *)(h + 1);
    uint8_t *q = h->blob;
    for (size_t i = 0; i < t->nw; i++) { put32(q, (uint32_t)t->w[i].klen); memcpy(q + 4, t->w[i].key, t->w[i].klen); q += 4 + t->w[i].klen; }
    if (db->htail) db->htail->next = h; else db->hhead = h;
    db->htail = h;
    db->hbytes += h->bytes;
}
static int rpt_cmp(const void *a, const void *b)
{
    const rpt_t *x = a, *y = b;
    return keycmp(x->key, x->klen, y->key, y->klen);
}
/* Caller holds mu. True if a commit after t->snap wrote something t read. */
static bool has_conflict(kv_db_t *db, kv_txn_t *t)
{
    if (t->snap == db->seq) return false;
    if (t->snap < db->hdrop) return true;
    if (!t->nrp && !t->nrr) return false;
    if (t->nrp > 1) qsort(t->rp, t->nrp, sizeof *t->rp, rpt_cmp);
    for (const hent_t *h = db->hhead; h; h = h->next) {
        if (h->seq <= t->snap) continue;
        const uint8_t *q = h->blob;
        for (size_t i = 0; i < h->n; i++) {
            size_t kl = get32(q); const uint8_t *k = q + 4; q += 4 + kl;
            size_t lo = 0, hi = t->nrp;
            while (lo < hi) {
                size_t mid = lo + (hi - lo) / 2;
                int c = keycmp(t->rp[mid].key, t->rp[mid].klen, k, kl);
                if (c == 0) return true;
                if (c < 0) lo = mid + 1; else hi = mid;
            }
            for (size_t r = 0; r < t->nrr; r++) {
                const rng_t *g = &t->rr[r];
                if ((!g->s || keycmp(k, kl, g->s, g->sl) >= 0) && (!g->e || keycmp(k, kl, g->e, g->el) < 0)) return true;
            }
        }
    }
    return false;
}

/* ---- lifecycle ---- */
static void db_destroy(kv_db_t *db)
{
    while (db->hhead) { hent_t *n = db->hhead->next; free(db->hhead); db->hhead = n; }
    pager_destroy(&db->pgr);
    pthread_mutex_destroy(&db->mu);
    free(db->logpath);
    free(db);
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
    memcpy(db->logpath, path, pl); memcpy(db->logpath + pl, ".kvlog", 7);
    pthread_mutex_init(&db->mu, NULL);
    db->hcap = db->o.cache_bytes / 2 < 262144 ? 262144 : db->o.cache_bytes / 2;

    void *file = NULL; uint64_t size = 0;
    if (db->vfs->open(db->vfs->ctx, db->logpath, db->o.create_if_missing, &file)) {
        pthread_mutex_destroy(&db->mu); free(db->logpath); free(db);
        return KV_ERR_IO;
    }
    db->file = file;
    int rc = KV_OK;
    if (db->vfs->file_size(db->vfs->ctx, file, &size)) rc = KV_ERR_IO;
    if (!rc) rc = pager_init(&db->pgr, db->vfs, file, db->o.cache_bytes, size);
    else memset(&db->pgr, 0, sizeof db->pgr);
    if (!rc) rc = recover(db, size);
    if (rc) {
        db->vfs->close(db->vfs->ctx, file);
        db_destroy(db);
        return rc;
    }
    *out = db;
    return KV_OK;
}

/* Caller holds mu. fsync everything; if unsynced commits were pending, also record durably that they
 * are synced, so later damage to them is reported as corruption rather than mistaken for a torn tail. */
static int sync_barrier(kv_db_t *db)
{
    const kv_vfs_t *v = db->vfs;
    if (db->broken) return KV_ERR_IO;
    if (v->fsync(v->ctx, db->file)) return KV_ERR_IO;
    if (db->synced_seq == db->seq) return KV_OK;
    db->synced_seq = db->seq;
    pager_t *p = &db->pgr; uint64_t base = p->npages; pg_t *g;
    if (pager_alloc(p, T_SYNC, &g)) return KV_OK;       /* the data is durable; the marker is an aid */
    put32(PG_DATA(g), SYNC_MAGIC); put64(PG_DATA(g) + 4, db->seq);
    pager_unpin(p, g);
    int rc = pager_flush(p);
    if (!rc && v->fsync(v->ctx, db->file)) rc = KV_ERR_IO;
    if (rc) {
        pager_truncate_to(p, base);
        if (v->truncate(v->ctx, db->file, base * PG_SIZE)) db->broken = true;
    }
    return KV_OK;
}

int kv_checkpoint(kv_db_t *db)
{
    if (!db) return KV_ERR_INVALID;
    pthread_mutex_lock(&db->mu);
    int rc = sync_barrier(db);
    pthread_mutex_unlock(&db->mu);
    return rc;
}

int kv_close(kv_db_t *db)
{
    if (!db) return KV_ERR_INVALID;
    pthread_mutex_lock(&db->mu);
    if (db->nlive > 0) { pthread_mutex_unlock(&db->mu); return KV_ERR_INVALID; }
    int rc = sync_barrier(db);
    if (db->vfs->close(db->vfs->ctx, db->file) && rc == KV_OK) rc = KV_ERR_IO;
    pthread_mutex_unlock(&db->mu);
    db_destroy(db);
    return rc;
}

/* ---- transactions ---- */
static void txn_free(kv_txn_t *t)
{
    kv_db_t *db = t->db;
    for (size_t i = 0; i < t->nw; i++) { free(t->w[i].key); free(t->w[i].val); }
    for (size_t i = 0; i < t->nrp; i++) free(t->rp[i].key);
    for (size_t i = 0; i < t->nrr; i++) { free(t->rr[i].s); free(t->rr[i].e); }
    free(t->w); free(t->rp); free(t->rr);
    pthread_mutex_lock(&db->mu);
    if (t->linked) {
        if (t->prev) t->prev->next = t->next; else db->txns = t->next;
        if (t->next) t->next->prev = t->prev;
    }
    db->nlive--;
    hist_trim(db);
    pthread_mutex_unlock(&db->mu);
    free(t);
}

int kv_begin(kv_db_t *db, unsigned flags, kv_txn_t **out)
{
    if (!out) return KV_ERR_INVALID;
    *out = NULL;
    if (!db || (flags != KV_TXN_READ_WRITE && flags != KV_TXN_READ_ONLY)) return KV_ERR_INVALID;
    kv_txn_t *t = calloc(1, sizeof *t);
    if (!t) return KV_ERR_NOMEM;
    t->db = db; t->flags = flags;
    pthread_mutex_lock(&db->mu);
    t->snap = db->seq; t->root = db->root;
    db->nlive++;
    if (flags == KV_TXN_READ_WRITE) {
        t->next = db->txns; if (db->txns) db->txns->prev = t;
        db->txns = t; t->linked = true;
    }
    pthread_mutex_unlock(&db->mu);
    *out = t;
    return KV_OK;
}

static size_t w_lb(const kv_txn_t *t, const uint8_t *k, size_t kl, bool *found)
{
    size_t lo = 0, hi = t->nw;
    while (lo < hi) {
        size_t mid = lo + (hi - lo) / 2;
        if (keycmp(t->w[mid].key, t->w[mid].klen, k, kl) < 0) lo = mid + 1; else hi = mid;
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
    if (t->flags & KV_TXN_READ_ONLY) return KV_OK;        /* read-only transactions never validate */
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
    rc = bt_get(&db->pgr, t->root, key, klen, val, vlen);
    pthread_mutex_unlock(&db->mu);
    return rc;
}

static int w_set(kv_txn_t *t, const uint8_t *k, size_t kl, const uint8_t *v, size_t vl, bool del)
{
    bool f;
    size_t i = w_lb(t, k, kl, &f);
    uint8_t *vc = NULL;
    if (!del && vl) { vc = dup_bytes(v, vl); if (!vc) return KV_ERR_NOMEM; }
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

int kv_put(kv_txn_t *t, const uint8_t *key, size_t klen, const uint8_t *val, size_t vlen)
{
    if (!t || check_key(key, klen) || vlen > KV_MAX_VALUE_LEN || (vlen && !val)) return KV_ERR_INVALID;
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
    rc = bt_get(&db->pgr, t->root, key, klen, NULL, NULL);
    pthread_mutex_unlock(&db->mu);
    if (rc) return rc;                                   /* NOT_FOUND or an I/O / corruption error */
    return w_set(t, key, klen, NULL, 0, true);
}

static int do_commit(kv_db_t *db, kv_txn_t *t)
{
    int rc = KV_OK;
    pthread_mutex_lock(&db->mu);
    if (db->broken) { rc = KV_ERR_IO; goto out; }
    if (has_conflict(db, t)) { rc = KV_ERR_CONFLICT; goto out; }

    bop_t *ops = malloc(t->nw * sizeof *ops);
    if (!ops) { rc = KV_ERR_NOMEM; goto out; }
    for (size_t i = 0; i < t->nw; i++)
        ops[i] = (bop_t){ t->w[i].key, t->w[i].klen, t->w[i].val, t->w[i].vlen, t->w[i].del };

    pager_t *p = &db->pgr;
    uint64_t base = p->npages, newroot = 0, seq = db->seq + 1;
    btx_t x = { p, { NULL } };
    rc = bt_apply(&x, db->root, ops, t->nw, &newroot);
    ar_free(&x.ar); free(ops);
    if (rc) { pager_rollback(p, base); goto out; }

    pg_t *g;
    if ((rc = pager_alloc(p, T_META, &g))) { pager_rollback(p, base); goto out; }
    uint8_t *d = PG_DATA(g);
    put32(d, META_MAGIC); put64(d + 4, seq); put64(d + 12, newroot);
    put64(d + 20, base); put64(d + 28, db->synced_seq);
    pager_unpin(p, g);

    bool synced = false;
    rc = pager_flush(p);
    if (!rc && db->o.sync_on_commit) { if (db->vfs->fsync(db->vfs->ctx, db->file)) rc = KV_ERR_IO; else synced = true; }
    if (rc) {
        /* Remove the possibly half-written commit; if that fails the log state is unknown. */
        pager_truncate_to(p, base);
        if (db->vfs->truncate(db->vfs->ctx, db->file, base * PG_SIZE)) db->broken = true;
        goto out;
    }
    db->root = newroot; db->seq = seq;
    if (synced) db->synced_seq = seq;
    hist_push(db, t, seq);
    hist_trim(db);
out:
    pthread_mutex_unlock(&db->mu);
    return rc;
}

int kv_commit(kv_txn_t *t)
{
    if (!t) return KV_ERR_INVALID;
    int rc = KV_OK;
    if (t->nw > 0) rc = do_commit(t->db, t);
    txn_free(t);
    return rc;
}
int kv_abort(kv_txn_t *t)
{
    if (!t) return KV_ERR_INVALID;
    txn_free(t);
    return KV_OK;
}

/* ---- range scan: streams the snapshot via a cursor, merged with a copy of the txn's own writes ---- */
struct kv_iter {
    kv_db_t *db;
    bt_cur_t cur;
    bool adv;                       /* cursor entry was consumed; step it on the next call */
    uint8_t *e; size_t el;          /* exclusive end bound copy, or NULL */
    wop_t *ow; size_t now, pos;     /* own writes inside the range, copied at open */
};

static void iter_release(kv_iter_t *it)
{
    for (size_t i = 0; i < it->now; i++) { free(it->ow[i].key); free(it->ow[i].val); }
    free(it->ow); free(it->e); free(it);
}

int kv_iter_open(kv_txn_t *t, const uint8_t *start, size_t slen, const uint8_t *end, size_t elen, kv_iter_t **out)
{
    if (!out) return KV_ERR_INVALID;
    *out = NULL;
    if (!t) return KV_ERR_INVALID;

    if (!(t->flags & KV_TXN_READ_ONLY)) {                /* record the whole range as read */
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
    }

    kv_iter_t *it = calloc(1, sizeof *it);
    if (!it) return KV_ERR_NOMEM;
    it->db = t->db;
    if (end) { it->e = dup_bytes(end, elen); it->el = elen; if (!it->e) { free(it); return KV_ERR_NOMEM; } }

    bool f;
    size_t i = start ? w_lb(t, start, slen, &f) : 0, j = i;
    while (j < t->nw && !(end && keycmp(t->w[j].key, t->w[j].klen, end, elen) >= 0)) j++;
    if (j > i) {
        it->ow = calloc(j - i, sizeof *it->ow);
        if (!it->ow) { iter_release(it); return KV_ERR_NOMEM; }
        for (size_t x = i; x < j; x++) {
            wop_t *o = &it->ow[it->now];
            o->key = dup_bytes(t->w[x].key, t->w[x].klen); o->klen = t->w[x].klen;
            o->val = t->w[x].vlen ? dup_bytes(t->w[x].val, t->w[x].vlen) : NULL; o->vlen = t->w[x].vlen;
            o->del = t->w[x].del;
            it->now++;
            if (!o->key || (t->w[x].vlen && !o->val)) { iter_release(it); return KV_ERR_NOMEM; }
        }
    }

    kv_db_t *db = t->db;
    pthread_mutex_lock(&db->mu);
    int rc = bt_seek(&it->cur, &db->pgr, t->root, start, slen);
    if (!rc) db->nlive++;
    pthread_mutex_unlock(&db->mu);
    if (rc) { iter_release(it); return rc; }
    *out = it;
    return KV_OK;
}

int kv_iter_next(kv_iter_t *it, const uint8_t **key, size_t *klen, const uint8_t **val, size_t *vlen)
{
    if (!it || !key || !klen || !val || !vlen) return KV_ERR_INVALID;
    kv_db_t *db = it->db;
    int rc = KV_OK;
    pthread_mutex_lock(&db->mu);
    for (;;) {
        if (it->adv) {
            it->adv = false;
            if (bt_cur_valid(&it->cur) && (rc = bt_cur_next(&it->cur))) break;
        }
        lent_t ce = { 0 }; bool cvalid = bt_cur_valid(&it->cur);
        if (cvalid) {
            if ((rc = bt_cur_entry(&it->cur, &ce))) break;
            if (it->e && keycmp(ce.key, ce.klen, it->e, it->el) >= 0) { bt_cur_close(&it->cur); cvalid = false; }
        }
        bool wvalid = it->pos < it->now;
        if (!cvalid && !wvalid) { rc = KV_DONE; break; }
        const wop_t *w = wvalid ? &it->ow[it->pos] : NULL;
        int c = !cvalid ? 1 : (!wvalid ? -1 : keycmp(ce.key, ce.klen, w->key, w->klen));
        if (c < 0) {
            if ((rc = bt_cur_value(&it->cur, &ce, val))) break;
            *key = ce.key; *klen = ce.klen; *vlen = ce.vlen;
            it->adv = true;
            break;
        }
        it->pos++;
        if (c == 0) it->adv = true;                      /* own write shadows the snapshot entry */
        if (w->del) continue;
        *key = w->key; *klen = w->klen; *val = w->val; *vlen = w->vlen;
        break;
    }
    pthread_mutex_unlock(&db->mu);
    return rc;
}

void kv_iter_close(kv_iter_t *it)
{
    if (!it) return;
    kv_db_t *db = it->db;
    pthread_mutex_lock(&db->mu);
    bt_cur_close(&it->cur);
    db->nlive--;
    pthread_mutex_unlock(&db->mu);
    iter_release(it);
}
KV_REF_EOF
