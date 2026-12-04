#define _POSIX_C_SOURCE 200809L
#include "kv_api.h"

#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static int failures;
#define CHECK(x) do { if (!(x)) { \
    fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #x); failures++; } } while (0)

static char dir[64];
static char path[128];
static char logp[160];

static void fresh(const char *name)
{
    snprintf(path, sizeof path, "%s/%s", dir, name);
    snprintf(logp, sizeof logp, "%s.kvlog", path);
    unlink(logp);
}

#define S(s) ((const uint8_t *)(s)), strlen(s)

static kv_db_t *open_db(bool sync)
{
    kv_options_t o;
    kv_options_default(&o);
    o.sync_on_commit = sync;
    kv_db_t *db = NULL;
    int rc = kv_open(path, &o, &db);
    CHECK(rc == KV_OK && db);
    return db;
}

static int put1(kv_db_t *db, const char *k, const char *v)
{
    kv_txn_t *t;
    if (kv_begin(db, KV_TXN_READ_WRITE, &t)) return -99;
    int rc = kv_put(t, S(k), S(v));
    if (rc) { kv_abort(t); return rc; }
    return kv_commit(t);
}

/* returns 0 and fills buf (NUL-terminated) or the negative status */
static int get1(kv_txn_t *t, const char *k, char *buf, size_t cap)
{
    uint8_t *v; size_t n;
    int rc = kv_get(t, S(k), &v, &n);
    if (rc) return rc;
    CHECK(n < cap);
    memcpy(buf, v, n); buf[n] = 0;
    kv_free(v);
    return 0;
}

static int has(kv_db_t *db, const char *k, const char *expect)
{
    kv_txn_t *t; char b[256];
    kv_begin(db, KV_TXN_READ_ONLY, &t);
    int rc = get1(t, k, b, sizeof b);
    kv_commit(t);
    if (expect == NULL) return rc == KV_ERR_NOT_FOUND;
    return rc == 0 && strcmp(b, expect) == 0;
}

static void test_basic(void)
{
    fresh("basic");
    kv_db_t *db = open_db(true);
    CHECK(put1(db, "a", "1") == 0);
    CHECK(put1(db, "b", "2") == 0);
    CHECK(has(db, "a", "1") && has(db, "b", "2") && has(db, "c", NULL));

    kv_txn_t *t; kv_begin(db, KV_TXN_READ_WRITE, &t);
    CHECK(kv_delete(t, S("a")) == 0);
    CHECK(kv_delete(t, S("a")) == KV_ERR_NOT_FOUND);
    CHECK(kv_delete(t, S("zzz")) == KV_ERR_NOT_FOUND);
    char b[16];
    CHECK(get1(t, "a", b, sizeof b) == KV_ERR_NOT_FOUND);       /* sees own delete */
    CHECK(kv_put(t, S("a"), S("again")) == 0);
    CHECK(get1(t, "a", b, sizeof b) == 0 && !strcmp(b, "again"));/* sees own put */
    CHECK(kv_commit(t) == 0);
    CHECK(has(db, "a", "again"));

    /* empty value */
    kv_begin(db, KV_TXN_READ_WRITE, &t);
    CHECK(kv_put(t, S("e"), NULL, 0) == 0);
    CHECK(kv_commit(t) == 0);
    kv_begin(db, KV_TXN_READ_ONLY, &t);
    uint8_t *v = (uint8_t *)1; size_t n = 99;
    CHECK(kv_get(t, S("e"), &v, &n) == 0 && n == 0);
    kv_free(v);
    CHECK(kv_put(t, S("x"), S("y")) == KV_ERR_READONLY);
    CHECK(kv_delete(t, S("a")) == KV_ERR_READONLY);
    kv_commit(t);

    /* limits and bad args */
    kv_begin(db, KV_TXN_READ_WRITE, &t);
    static uint8_t big[KV_MAX_VALUE_LEN + 1];
    static uint8_t bigk[KV_MAX_KEY_LEN + 1];
    memset(big, 7, sizeof big); memset(bigk, 'k', sizeof bigk);
    CHECK(kv_put(t, (const uint8_t *)"", 0, S("v")) == KV_ERR_INVALID);
    CHECK(kv_put(t, bigk, KV_MAX_KEY_LEN + 1, S("v")) == KV_ERR_INVALID);
    CHECK(kv_put(t, bigk, KV_MAX_KEY_LEN, S("v")) == 0);
    CHECK(kv_put(t, S("big"), big, KV_MAX_VALUE_LEN + 1) == KV_ERR_INVALID);
    CHECK(kv_put(t, S("big"), big, KV_MAX_VALUE_LEN) == 0);
    CHECK(kv_commit(t) == 0);

    /* close refuses with live txn */
    kv_begin(db, KV_TXN_READ_ONLY, &t);
    CHECK(kv_close(db) == KV_ERR_INVALID);
    kv_abort(t);
    CHECK(kv_close(db) == 0);

    /* persistence */
    db = open_db(true);
    CHECK(has(db, "a", "again") && has(db, "b", "2"));
    kv_begin(db, KV_TXN_READ_ONLY, &t);
    v = NULL; n = 0;
    CHECK(kv_get(t, S("big"), &v, &n) == 0 && n == KV_MAX_VALUE_LEN && v[100] == 7);
    kv_free(v);
    kv_commit(t);
    CHECK(kv_close(db) == 0);

    /* create_if_missing = false */
    fresh("missing");
    kv_options_t o; kv_options_default(&o); o.create_if_missing = false;
    kv_db_t *d2 = (kv_db_t *)1;
    CHECK(kv_open(path, &o, &d2) != 0 && d2 == NULL);
}

static void test_snapshot(void)
{
    fresh("snap");
    kv_db_t *db = open_db(true);
    put1(db, "k", "old");
    kv_txn_t *t1; char b[16];
    kv_begin(db, KV_TXN_READ_ONLY, &t1);
    CHECK(put1(db, "k", "new") == 0);
    CHECK(put1(db, "n", "1") == 0);
    CHECK(get1(t1, "k", b, sizeof b) == 0 && !strcmp(b, "old"));
    CHECK(get1(t1, "n", b, sizeof b) == KV_ERR_NOT_FOUND);
    CHECK(kv_commit(t1) == 0);                 /* read-only never conflicts */
    CHECK(kv_close(db) == 0);
}

static void test_isolation(void)
{
    fresh("iso");
    kv_db_t *db = open_db(true);
    put1(db, "x", "1"); put1(db, "y", "1");
    char b[16];

    /* write skew */
    kv_txn_t *t1, *t2;
    kv_begin(db, KV_TXN_READ_WRITE, &t1);
    kv_begin(db, KV_TXN_READ_WRITE, &t2);
    get1(t1, "x", b, sizeof b); get1(t1, "y", b, sizeof b);
    get1(t2, "x", b, sizeof b); get1(t2, "y", b, sizeof b);
    kv_put(t1, S("x"), S("0"));
    kv_put(t2, S("y"), S("0"));
    CHECK(kv_commit(t1) == 0);
    CHECK(kv_commit(t2) == KV_ERR_CONFLICT);
    CHECK(has(db, "y", "1"));                  /* loser left nothing behind */

    /* negative-lookup phantom */
    kv_begin(db, KV_TXN_READ_WRITE, &t1);
    CHECK(get1(t1, "ghost", b, sizeof b) == KV_ERR_NOT_FOUND);
    kv_put(t1, S("other"), S("1"));
    CHECK(put1(db, "ghost", "boo") == 0);
    CHECK(kv_commit(t1) == KV_ERR_CONFLICT);

    /* range phantom */
    kv_begin(db, KV_TXN_READ_WRITE, &t1);
    kv_iter_t *it;
    CHECK(kv_iter_open(t1, S("m"), S("p"), &it) == 0);
    const uint8_t *k, *v; size_t kl, vl;
    CHECK(kv_iter_next(it, &k, &kl, &v, &vl) == KV_DONE);
    kv_iter_close(it);
    kv_put(t1, S("zz"), S("1"));
    CHECK(put1(db, "n1", "1") == 0);
    CHECK(kv_commit(t1) == KV_ERR_CONFLICT);

    /* disjoint txns do not conflict */
    kv_begin(db, KV_TXN_READ_WRITE, &t1);
    kv_begin(db, KV_TXN_READ_WRITE, &t2);
    get1(t1, "a1", b, sizeof b); kv_put(t1, S("a2"), S("1"));
    get1(t2, "b1", b, sizeof b); kv_put(t2, S("b2"), S("1"));
    CHECK(kv_commit(t1) == 0);
    CHECK(kv_commit(t2) == 0);
    CHECK(kv_close(db) == 0);
}

static void test_iter(void)
{
    fresh("iter");
    kv_db_t *db = open_db(true);
    kv_txn_t *t; kv_begin(db, KV_TXN_READ_WRITE, &t);
    const uint8_t hi[] = { 0xff, 0x01 };
    kv_put(t, S("b"), S("B")); kv_put(t, S("a"), S("A")); kv_put(t, S("ab"), S("AB"));
    kv_put(t, S("c"), S("C")); kv_put(t, hi, 2, S("HI"));
    kv_commit(t);

    kv_begin(db, KV_TXN_READ_WRITE, &t);
    kv_delete(t, S("b"));
    kv_put(t, S("bb"), S("BB"));
    kv_put(t, S("a"), S("A2"));
    kv_iter_t *it; kv_iter_open(t, NULL, 0, NULL, 0, &it);
    const char *want[] = { "a", "A2", "ab", "AB", "bb", "BB", "c", "C" };
    const uint8_t *k, *v; size_t kl, vl; int i = 0;
    while (kv_iter_next(it, &k, &kl, &v, &vl) == KV_OK) {
        if (i < 8) {
            CHECK(kl == strlen(want[i]) && !memcmp(k, want[i], kl));
            CHECK(vl == strlen(want[i + 1]) && !memcmp(v, want[i + 1], vl));
        } else {
            CHECK(kl == 2 && k[0] == 0xff);       /* unsigned byte order */
        }
        i += 2;
    }
    CHECK(i == 10);
    kv_iter_close(it);

    /* half-open bounds */
    kv_iter_open(t, S("ab"), S("c"), &it);
    int cnt = 0;
    while (kv_iter_next(it, &k, &kl, &v, &vl) == KV_OK) cnt++;
    CHECK(cnt == 2);                              /* ab, bb */
    kv_iter_close(it);
    kv_abort(t);
    CHECK(kv_close(db) == 0);
}

static void test_recovery(void)
{
    fresh("rec");
    kv_db_t *db = open_db(true);
    char key[32], val[32];
    for (int i = 0; i < 10; i++) {
        snprintf(key, sizeof key, "k%d", i); snprintf(val, sizeof val, "v%d", i);
        CHECK(put1(db, key, val) == 0);
    }
    CHECK(kv_close(db) == 0);

    struct stat st; stat(logp, &st);
    CHECK(truncate(logp, st.st_size - 5) == 0);   /* tear the last record */
    db = open_db(true);
    for (int i = 0; i < 9; i++) {
        snprintf(key, sizeof key, "k%d", i); snprintf(val, sizeof val, "v%d", i);
        CHECK(has(db, key, val));
    }
    CHECK(has(db, "k9", NULL));
    CHECK(put1(db, "after", "ok") == 0);          /* log is appendable after recovery */
    CHECK(kv_close(db) == 0);

    db = open_db(true);
    CHECK(has(db, "after", "ok") && has(db, "k8", "v8") && has(db, "k9", NULL));
    CHECK(kv_close(db) == 0);

    /* garbage appended after the tail is discarded */
    FILE *f = fopen(logp, "ab"); fwrite("\x10\x00\x00\x00garbage-garbage", 1, 20, f); fclose(f);
    db = open_db(true);
    CHECK(has(db, "after", "ok"));
    CHECK(kv_close(db) == 0);

    /* torn file header from an interrupted create */
    fresh("rec2");
    FILE *g = fopen(logp, "wb"); fwrite("KVLO", 1, 4, g); fclose(g);
    db = open_db(true);
    CHECK(put1(db, "q", "1") == 0);
    CHECK(kv_close(db) == 0);
    db = open_db(true);
    CHECK(has(db, "q", "1"));
    CHECK(kv_close(db) == 0);
}

#define NTHREADS 4
#define NINC 200
static kv_db_t *shared_db;

static void *inc_worker(void *arg)
{
    (void)arg;
    for (int i = 0; i < NINC; i++) {
        for (;;) {
            kv_txn_t *t; kv_begin(shared_db, KV_TXN_READ_WRITE, &t);
            char b[32]; int cur = 0;
            if (get1(t, "ctr", b, sizeof b) == 0) cur = atoi(b);
            char nb[32]; snprintf(nb, sizeof nb, "%d", cur + 1);
            kv_put(t, S("ctr"), S(nb));
            int rc = kv_commit(t);
            if (rc == 0) break;
            if (rc != KV_ERR_CONFLICT) { failures++; return NULL; }
        }
    }
    return NULL;
}

static void test_threads(void)
{
    fresh("thr");
    kv_options_t o; kv_options_default(&o); o.sync_on_commit = false;
    CHECK(kv_open(path, &o, &shared_db) == 0);
    pthread_t th[NTHREADS];
    for (int i = 0; i < NTHREADS; i++) pthread_create(&th[i], NULL, inc_worker, NULL);
    for (int i = 0; i < NTHREADS; i++) pthread_join(th[i], NULL);
    char want[16]; snprintf(want, sizeof want, "%d", NTHREADS * NINC);
    CHECK(has(shared_db, "ctr", want));
    CHECK(kv_close(shared_db) == 0);
}

int main(void)
{
    snprintf(dir, sizeof dir, "/tmp/kvtest_%d", (int)getpid());
    mkdir(dir, 0755);
    test_basic();
    test_snapshot();
    test_isolation();
    test_iter();
    test_recovery();
    test_threads();
    CHECK(kv_strerror(KV_ERR_CONFLICT) != NULL && kv_strerror(12345) != NULL);
    char cmd[128]; snprintf(cmd, sizeof cmd, "rm -rf %s", dir); if (system(cmd)) {}
    if (failures) { fprintf(stderr, "%d failure(s)\n", failures); return 1; }
    puts("all tests passed");
    return 0;
}