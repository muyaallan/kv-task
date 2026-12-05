<div align="center">

# kv-task

**A graded engineering task: build a crash-safe, serializable, bounded-memory key-value store in C11, plus the hidden verifier that scores it.**

[![C](https://img.shields.io/badge/C11-A8B9CC?style=for-the-badge&logo=c&logoColor=black)](https://en.cppreference.com/w/c/11)
[![Python](https://img.shields.io/badge/Python_3-3776AB?style=for-the-badge&logo=python&logoColor=white)](https://www.python.org/)
[![GNU Make](https://img.shields.io/badge/GNU_Make-6D6D6D?style=for-the-badge&logo=gnu&logoColor=white)](https://www.gnu.org/software/make/)
[![GCC](https://img.shields.io/badge/GCC-A42E2B?style=for-the-badge&logo=gnu&logoColor=white)](https://gcc.gnu.org/)
[![GitHub Actions](https://img.shields.io/badge/GitHub_Actions-2088FF?style=for-the-badge&logo=githubactions&logoColor=white)](https://github.com/features/actions)
[![PowerShell](https://img.shields.io/badge/PowerShell-5391FE?style=for-the-badge&logo=powershell&logoColor=white)](https://learn.microsoft.com/powershell/)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow?style=for-the-badge)](LICENSE)

</div>

---

## What this repository is

`kv-task` is an evaluation task for systems programming. A solver receives a public header, `kv_api.h`, and must implement a transactional key-value store in `src/kv.c`. The repository also contains the **verifier**, a hidden scorer that rebuilds the submission and tests it against five hard requirements.

It is a **task and test harness**, not a production database. The value is in the problem and in the way it is graded.

## The five requirements

| # | Requirement | What is checked |
|---|-------------|-----------------|
| 1 | **Bounded memory** | Resident heap stays within `cache_bytes` plus a fixed overhead. The whole dataset must not live in RAM. |
| 2 | **Corruption detection** | A torn tail from a crash is dropped silently. Bit-rot in durably committed data returns `KV_ERR_CORRUPT`, never wrong data. |
| 3 | **Serializable isolation** | No write skew and no phantoms in ranges or negative lookups. Disjoint keys and ranges must not conflict. |
| 4 | **Crash consistency** | All I/O goes through a VFS that can tear writes at 512-byte sectors, lose or reorder unsynced writes, and flip stored bytes. Recovery keeps every durable commit and no partial transaction. |
| 5 | **Performance** | Throughput and tail latency are measured at `-O2`. |

The code must compile with `-std=c11 -Wall -Wextra -Werror -pthread`.

## Repository layout

```
kv-task/
|-- environment/data/task/        # what the solver sees
|   |-- include/kv_api.h          #   public contract (read-only)
|   |-- src/kv.c                  #   starter implementation (in-memory)
|   |-- tests/test_kv.c           #   visible test suite
|   `-- Makefile                  #   make test | asan | tsan
|-- verifier/                     # hidden from the solver
|   |-- report.py                 #   scores /app/src and writes /out/reward.json
|   |-- test_score.py             #   pytest entry point that runs report.py
|   |-- include/kv_api.h          #   pristine header the scorer builds against
|   |-- tests/                    #   scoring tests (visible suite, semantics, crash, memory)
|   |-- reference_kv.c            #   reference engine (the gold answer)
|   `-- ref/                      #   reference source split into parts, with its own tests
`-- .github/workflows/            # CI: verify, check, ci, mutants
```

## How to use it

### As a solver

1. Read `environment/data/task/include/kv_api.h`.
2. Replace or extend `src/kv.c`. Any extra files under `src/` are allowed, as long as `make test` builds `src/kv.c`.
3. From `environment/data/task/`, on Linux with `gcc`:

```bash
make test    # build at -O2 and run the visible suite
make asan    # AddressSanitizer + UBSan
make tsan    # ThreadSanitizer
```

### As a task author or maintainer

The `verify` workflow in `.github/workflows/verify.yml` lays out the verifier, scores the reference answer, then scores a deliberately broken and an empty submission. The reference should score full marks and the others zero. Read the `PASS` / `FAIL` lines in the log, because the script exits 0 even when steps fail.

To run the scorer by hand on Linux:

```bash
APP_ROOT=/path/to/app OUT_DIR=/tmp/out python3 verifier/report.py
cat /tmp/out/reward.json
```

`APP_ROOT` must contain `src/kv.c`. The score is the weight of passed checks divided by the total weight, and it is 0 if the code does not build.

### On Windows

There is no `gcc` on a stock Windows machine. Use the GitHub Actions runs, WSL with a distribution installed, or a Linux container.

## Scored steps

`builds_clean`, `visible_tests`, `visible_asan_ubsan`, `visible_tsan`, `serializable_edges`, `crash_consistency`, `crash_sanitized`, `corruption_detection` and `bounded_memory`.

Heavier checks carry more weight: crash consistency, corruption detection and bounded memory count 3 each.

## Current status and known gaps

- The verifier is under development.
- There is no stress test for concurrent serializability under load, and no performance test yet. Requirements 3 and 5 are only partly covered.
- Crash and corruption steps assume `test_crash.c` accepts the `crash` and `rot` arguments. Confirm this in the CI log.

## What it can do for you

### For individuals

- **Learn storage-engine internals** with a concrete target: copy-on-write B+trees, checksummed pages, write-ahead recovery, snapshot isolation and serializable validation.
- **Practise for systems interviews** on durability, fsync ordering, torn writes and concurrency control.
- **Learn to test failure** by working against a fault-injecting VFS rather than a happy-path disk.

### For companies and teams

- **Assess engineers** with a task where correctness under failure matters more than a passing happy path.
- **Evaluate AI coding models and agents** on a long, multi-requirement problem with an automatic, weighted score and a reference answer.
- **Check that a grader discriminates** by running it against known-good, known-bad and common-mistake submissions (the `mutants` workflow serves this purpose).
- **Reuse the fault-injection approach** to test the durability claims of your own storage code.

## Languages and tools

| | Used for |
|---|---|
| <img src="https://cdn.jsdelivr.net/gh/devicons/devicon/icons/c/c-original.svg" width="28" /> **C11** | The key-value store, the reference engine and the tests |
| <img src="https://cdn.jsdelivr.net/gh/devicons/devicon/icons/python/python-original.svg" width="28" /> **Python 3** | The scorer (`report.py`) and the pytest entry point |
| <img src="https://cdn.jsdelivr.net/gh/devicons/devicon/icons/gcc/gcc-original.svg" width="28" /> **GCC** | Builds with `-Werror`, AddressSanitizer, UBSan and ThreadSanitizer |
| <img src="https://cdn.jsdelivr.net/gh/devicons/devicon/icons/githubactions/githubactions-original.svg" width="28" /> **GitHub Actions** | CI that scores the reference and broken submissions |
| <img src="https://cdn.jsdelivr.net/gh/devicons/devicon/icons/powershell/powershell-original.svg" width="28" /> **PowerShell** | Local setup scripts on Windows |

## Keep the verifier private

Everything under `verifier/` is meant to stay hidden from solvers. If you share the task, share only `environment/data/task/`. Publishing `reference_kv.c` gives away the answer.

## License

Released under the [MIT License](LICENSE). Copyright (c) 2026 muyaallan.