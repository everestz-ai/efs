# Integration suites

Cross-implementation and fault-injection evidence lives here, one
directory per gate (see `benchmarks/README.md`). Unit/property tests live with the
packages (`packages/efs/test/`, `packages/efs_cli/test/`); this tree
holds the slower, environment-bound proof:

| Directory | Contents | Status |
|---|---|---|
| [`crash/`](crash/README.md) | Process-death and publication-boundary tests (kill before/after commit, mid-stage-publish, head-switch interruption, disk-full/lock injection) | Owner-lock portion landed (`ownership_test.dart`); remainder planned |
| [`fixtures/`](fixtures/README.md) | Generated interop fixtures from pinned scripts (per-SDK spec-0.4 DBs, old-schema DBs, rejected-input corpus) — never hand-edited binaries | Planned (generation scripts pending) |
| [`interop/`](interop/README.md) | Read exports back with pinned upstream readers; import upstream DBs; dialect/legacy/sparse qualifications | Planned (fixture-gated) |
| [`mount/`](mount/README.md) | Native mount adapter gates per platform (linux FUSE → macOS FSKit → Windows WinFsp) | Phase 11 — not yet active |

Environment-unavailable results are reported as such, never as
passes (AGENTS.md §11).
