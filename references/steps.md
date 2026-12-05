Read kv_api.h end to end and list the hard requirements: limits, status codes, recovery rules, memory bound, isolation level, VFS fault model.
Read the starter kv.c and test_kv.c, then run make test, make asan and make tsan to get a clean baseline before changing anything.
Audit the starter against the contract and write down the violations: whole data set in RAM, versions never freed, cache_bytes ignored, full-log replay on open, mid-log damage treated as a torn tail, iterators that materialise the range.
Choose a storage design whose index lives on disk behind a bounded cache, and justify the choice against the memory, durability and corruption requirements.
Define an on-disk format of fixed-size checksummed pages that also record their own page number, so damaged or misdirected pages are detected on read.
Implement a page cache with pinning and eviction, and test that resident pages never exceed the configured budget.
Implement the ordered index with insert, delete, lookup and range cursor, supporting 1 KiB keys, 64 KiB values and unsigned byte ordering, and check it against an in-memory oracle with randomised operations.
Make each commit atomic by writing its data first and publishing it through a single checksummed commit record, so a transaction is never partially present.
Order writes and fsyncs deliberately: data before the commit record, and fsync on commit only when sync_on_commit is set or at checkpoint and close.
Implement recovery that replays to the last valid commit, validates checksums and the sequence chain, discards a torn or unsynced tail, and leaves the file appendable.
Separate a torn tail from corruption: damage to data known to be durable returns KV_ERR_CORRUPT from open or from the read that touches it, and the engine never returns wrong data.
Guarantee the prefix property when sync_on_commit is false: after a crash with reordered or torn unsynced writes, the recovered state equals the state after some prefix of the commit order.
Give each transaction a stable snapshot plus read-your-own-writes, and make read-only transactions never conflict.
Implement serializable isolation by recording point reads (including negative lookups) and scanned ranges and validating them at commit, with no false conflicts between disjoint keys and ranges.
Keep validation state and iterators memory-bounded: cap the retained history with a conservative conflict fallback, and stream iterator results instead of copying the range.
Protect shared state with a clear locking discipline and prove it with a concurrent increment test plus a mixed reader, writer and iterator stress run under ThreadSanitizer.
Handle every VFS failure on every path: return KV_ERR_IO, leave the database consistent by rolling back or refusing further commits, and leak nothing (verified under ASan).
Build a fault-injecting VFS that tears writes at 512-byte sectors, drops or reorders unsynced writes and flips bits, then run randomised crash-and-recover loops that check durability and the prefix property.
Measure at -O2: resident memory against data-set size, commit throughput, tail latency, file growth and reopen time, then fix the worst hotspot found.
Finish with make test, make asan and make tsan all clean under -Werror, kv_api.h untouched, and everything required living under src/.