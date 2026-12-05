# Task: a transactional key-value store in C17

Implement the contract in `/app/include/kv_api.h` (read-only; do not edit it) by
completing `/app/src/kv.c`. Build and test with `make test`, `make asan` and
`make tsan` from `/app`. Only the contents of `/app/src/` are graded.

## Hard requirements (all are graded)

1. **Bounded memory.** Resident heap must stay within the configured `cache_bytes`
   plus a fixed overhead that does not depend on dataset size, plus the working set
   of live transactions and iterators. Keys, values, versions and scan results must
   not accumulate in RAM as the dataset grows. Storing the whole dataset in memory
   fails this requirement.
2. **Corruption detection.** A torn or invalid tail left by a crash is discarded
   silently on recovery. A checksum or format failure in data that was durably
   committed must return `KV_ERR_CORRUPT` (from `kv_open` or from the read that
   touches it). The engine must never return wrong data as if it were valid.
3. **Serializable isolation.** Concurrent committed transactions must behave as if run
   one at a time: no write skew, no phantoms in ranges or negative lookups. Transactions
   on disjoint keys and ranges must not conflict.
4. **Crash consistency.** All file I/O goes through the VFS in `kv_options_t`. Writes can
   tear at 512-byte sector granularity, unsynced writes can be lost or reordered, and
   stored bytes can rot. After a crash the recovered state must contain every durably
   committed transaction, no partial transaction, and, with `sync_on_commit == false`,
   must equal the state after some prefix of the commit order.
5. **Performance.** Throughput and tail latency are measured at `-O2`.

The code must compile cleanly with `-std=c11 -Wall -Wextra -Werror -pthread`.

The starter in `/app/src/kv.c` works for small data sets but keeps everything in memory and does not meet requirements 1 and 2. You may replace it entirely; `/app/src/` may contain any files, as long as `make test` builds `src/kv.c`.
