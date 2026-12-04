# kv-task

Task template: implement a crash-safe, serializable, transactional key-value
store in C against an immutable public header.

## Layout

| Path | Purpose |
|---|---|
| `environment/data/task/include/kv_api.h` | Public contract. Immutable for solvers. |
| `environment/data/task/src/kv.c` | Starter implementation (single log, all in RAM; known gaps listed at bottom of file). |
| `environment/data/task/tests/test_kv.c` | Starter tests. |
| `environment/data/task/Makefile` | `make test`, `make asan`, `make tsan`. |
| `verifier/pristine_api.h` | Byte-identical copy of the header, used by the verifier. |
| `scripts/sync-pristine.ps1` | Re-copies the header to the verifier and checks hashes. |

## Reusing this as a template

1. Click **Use this template** on GitHub (or `gh repo create NAME --template OWNER/kv-task`).
2. Edit `kv_api.h`, then run `scripts/sync-pristine.ps1`. CI fails if the two headers differ.
3. Replace the placeholder VFS block in `kv_api.h` with the real `dop_vfs_t` once the grader kit is available.

## Notes

- Keep all files LF (enforced by `.gitattributes`).
- Run on Linux (pthreads/POSIX). CI covers this; no local WSL needed.