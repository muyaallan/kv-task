# Context

## Environment
- Debian (trixie), C17, `gcc` and `make`. AddressSanitizer, UBSan and ThreadSanitizer are available.
- Working directory: `/app`.

## Layout
- `include/kv_api.h` is the public contract. It is read-only and is restored before grading, so edits to it are discarded.
- `src/kv.c` is a starter implementation. It is functional but simple; see "About the starter" below.
- `tests/test_kv.c` is a visible test suite covering the basics: transactions, snapshots, isolation, iteration, recovery after a torn tail, and a multi-threaded counter.
- `Makefile` targets: `make test` (build at `-O2` and run), `make asan` (ASan + UBSan), `make tsan`, `make all` (static library), `make clean`.
- Only the contents of `/app/src/` are graded. The Makefile compiles `src/kv.c` alone, so any other source file you add under `src/` must be pulled in with `#include` from `kv.c`.

## How your work is evaluated
The visible tests are a subset of what is checked. Expect the grader to additionally exercise:
- concurrent transactions and serializable isolation under contention;
- crash recovery through a fault-injecting VFS, with torn writes, lost or reordered unsynced writes, failed I/O calls, and corrupted bytes;
- memory use as the data set grows well beyond `cache_bytes`;
- throughput and tail latency, built at `-O2`.

Passing the visible tests is necessary but not sufficient.

## File I/O
All file access must go through the `kv_vfs_t` in `kv_options_t` (the default is the POSIX implementation in the starter). Do not call `open`, `read`, `write`, `fsync` or similar directly in the engine, apart from inside that default VFS. The VFS contract is described in `include/kv_api.h`.

## Conventions the visible tests rely on
- `kv_open(path, ...)` stores its data in the file `<path>.kvlog`. The recovery test truncates and appends to that file directly, so keep that name for the main data file.
- With `sync_on_commit == true`, a database that is closed and then has the last few bytes of its file removed must reopen without error and without that last transaction.
- A zero-length or very short file left by an interrupted create must open as a new empty database.

## About the starter
The starter keeps every key and every version in memory, never frees old versions, ignores `cache_bytes`, and loads the entire log on open. It also stops recovery at the first bad record, so damage in the middle of the log is treated like a torn tail. You are free to keep it, modify it, or replace it entirely.

## Practical notes
- Build warnings are errors (`-Wall -Wextra -Werror`), including in the sanitizer builds.
- There is no network access.
- Keep `make asan` and `make tsan` clean as you work; the grader builds with them too.