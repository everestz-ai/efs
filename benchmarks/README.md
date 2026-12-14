# Benchmarks

Performance claims require this harness: pinned machine, SQLite source
ID (`dart run tool/sqlite_probe.dart` in `packages/efs` records it),
durability-matched comparisons, p50/p95/p99 + RSS + WAL high-water.
No throughput/latency number lands in docs or PRs without a run here.

## Phase 1 deliverables

- [x] SQLite qualification probe (`packages/efs/tool/sqlite_probe.dart`):
  loaded version/source-id, WAL mode, online-backup smoke.
  Observed 2026-12-14: `sqlite3` 3.9.3 → SQLite **3.54.1** on Windows
  x64 (includes the WAL-reset fix builds ≥ 3.53.0 require).
  After ADR-0005 the probe reports the system library used by the CLI.
  Windows x64 Build 26300 loaded `winsqlite3.dll` **3.53.4**.
- [ ] Backend-selection prototype (benchmark gate): direct SQLite
  actor (default) vs `sqlite_async` on equal behavior —
  pinned-txn backup, binary transfer cost, RSS, p99, then wall time.
  `sqlite_async` is **not** a dependency until this gate passes.
- [ ] Baselines: stock native fs (ext4/APFS/NTFS) and pinned upstream
  Rust/Go SDKs; SDK-to-SDK vs mounted-to-mounted reported separately.
- [x] CLI-to-CLI baseline vs pinned upstream v0.6.4 binary:
  `benchmarks/cli/` (driver, methodology, recorded standard-preset
  run in `RESULTS.md`). SDK-to-SDK lane still pending.

## Release gates (reference hardware)

| Scenario | Gate |
|---|---|
| Warm metadata, 100k entries | p95 `stat` ≤ 2 ms @ depth 8; bounded dir paging |
| 8 readers + 1 writer | p95 4 KiB ranged read ≤ 5 ms; p95 durable mutation ≤ 20 ms |
| Sequential | ≥ 75 MiB/s read, ≥ 30 MiB/s durable replace @ 1 GiB; RSS ≤ 64 MiB incremental |
| Snapshot under load | 1 GiB verified checkpoint ≤ 60 s; p95 write ≤ 2× steady |
| COW fork (Phase 9) | No content copy; ≤ 5 s, ≤ 25 MiB added @ 1 GiB + 10k entries |

Benchmark code lives here, never in `test/`.
