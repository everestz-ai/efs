# CLI benchmark results — 2026-12-14 (standard preset)

Recorded run of `benchmarks/cli/tool/bench_cli.dart` on Windows 11
x64 (NTFS, 24 CPUs; not the §15 Linux/NVMe reference hardware, so
these are comparative numbers, not §15 gate verdicts). Binaries:
`efs` 0.1.0 compiled AOT via `dart build cli` (exe sha256
`d1399df1…`, SQLite 3.54.1 bundled) vs upstream `agentfs` v0.6.4
release binary (exe sha256 `4b90b675…`, Turso engine). 773
invocations, 0 failures; every `cat` repetition hash-verified
against its seeded payload and both small writes hash-verified
after the scenario. Raw per-invocation records were written to
`runs.jsonl` by the run (gitignored output; regenerate anytime).

Headline findings (p50; read the §15 asymmetries in the summary
below before quoting any of these):

- **Startup dominates small ops.** `--version` floor: efs 43.4 ms
  vs agentfs 34.7 ms. Open-empty is at parity (47.9 vs 46.5 ms), as
  are empty timeline and 4 KiB cat. Per-invocation write/init totals
  land within ~10–20% — inside the startup-noise band on Windows.
- **Large reads favour efs.** `cat` throughput: 64 MiB at
  81.6 vs 56.2 MiB/s; 1 GiB at 87.3 vs 54.0 MiB/s (median stdout
  rates). At 1 MiB the startup floor still dominates and agentfs
  leads (49.8 vs 65.4 ms).
- **`tree_10k` is a >20% regression to investigate** (§15 rule):
  recursive listing p50 134.0 ms (efs `tree /`) vs 73.5 ms
  (agentfs `ls /`), despite agentfs emitting more bytes. Tracked
  as follow-up work; the SDK-lane metadata numbers (plan §15
  stat gates) are the right tool to localize it, not more CLI runs.
- **100k-entry listing is pagination-bound for efs:** 10 cursor
  pages (≤10,000/page, JSON) total 916.8 ms vs one recursive
  agentfs invocation at 494.3 ms. Per page efs moves more bytes
  (510 KB JSON vs 150 KB text) in 84.1 ms.
- **Init footprint differs in kind, not just size:** efs leaves a
  241,664 B checkpointed DB (WAL 0 B after close); agentfs leaves
  a 4,096 B DB plus 148,352 B uncheckpointed WAL.
- **efs-only by CLI capability:** 64 MiB durable staged write
  (stdin) p50 1,541 ms ≈ 41 MiB/s into the workspace. Upstream's
  CLI write (single argv string) has no equivalent channel.

The verbatim generated summary of the run follows.

# CLI benchmark summary

Preset: `standard` · generated 2026-12-14T12:53:47.378372Z (UTC)

| Item | Value |
|---|---|
| os | windows |
| os version | "Windows 11 Pro" 10.0 (Build 26300) |
| cpus | 24 |
| driver dart | 3.15.0-214.0.dev (dev) (Fri Dec 4 04:08:57 2026 -0800) on "windows_x64" |
| sqlite3 (driver/seeder) | 3.54.1 |
| sqlite3 source id | 2026-10-16 14:45:20 555e07ef33f69a0957d24d8e555b702464a131d6f1607f4c3c1e4551e8e6ca76 |
| efs exe | C:\Users\aumbh\AppData\Local\Temp\opencode\efs-bench\efs-bundle\bundle\bin\efs.exe |
| efs exe sha256 | d1399df13abca2e1668bc57a78ee4afe546cb4b91c808b7fa57006c5876a16ec |
| efs exe bytes | 7489536 |
| agentfs exe | C:\Users\aumbh\AppData\Local\Temp\opencode\efs-bench\upstream\agentfs.exe |
| agentfs exe sha256 | 4b90b6759ede8d5221528ebaae4986e05a253e6e94b75d1ab445d11333ab086b |
| agentfs exe bytes | 18509312 |
| efs version | efs 0.1.0 |
| agentfs version | agentfs v0.6.4 |

## Per-invocation wall time (ms)

| Scenario | Side | Group | n | p50 | p95 | p99 | mean | stdout bytes (median) | stdout MiB/s (median) | failures |
|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| version | efs |  | 50 | 43.39 | 52.91 | 54.35 | 43.05 | 10 | - | 0 |
| version | agentfs |  | 50 | 34.69 | 43.81 | 45.31 | 34.44 | 15 | - | 0 |
| open_empty | efs |  | 50 | 47.92 | 57.37 | 62.73 | 45.11 | 258 | - | 0 |
| open_empty | agentfs |  | 50 | 46.49 | 58.16 | 60.34 | 46.74 | 0 | - | 0 |
| init | efs |  | 20 | 66.66 | 77.27 | 89.72 | 65.51 | 348 | - | 0 |
| init | agentfs |  | 20 | 59.93 | 75.48 | 107.01 | 63.66 | 0 | - | 0 |
| write_small_100 | efs |  | 50 | 55.97 | 70.12 | 74.07 | 55.40 | 0 | - | 0 |
| write_small_100 | agentfs |  | 50 | 46.47 | 55.28 | 111.92 | 45.59 | 0 | - | 0 |
| write_small_4096 | efs |  | 50 | 54.92 | 69.58 | 183.55 | 58.58 | 0 | - | 0 |
| write_small_4096 | agentfs |  | 50 | 45.86 | 56.80 | 62.11 | 45.82 | 0 | - | 0 |
| cat_4096 | efs |  | 50 | 50.72 | 59.86 | 62.13 | 51.29 | 4096 | 0.1 | 0 |
| cat_4096 | agentfs |  | 50 | 43.81 | 49.34 | 51.53 | 43.34 | 4096 | 0.1 | 0 |
| cat_1mib | efs |  | 30 | 65.38 | 81.56 | 90.63 | 64.02 | 1048576 | 14.9 | 0 |
| cat_1mib | agentfs |  | 30 | 49.83 | 63.95 | 67.61 | 51.25 | 1048576 | 19.9 | 0 |
| cat_64mib | efs |  | 5 | 784.07 | 845.42 | 845.42 | 788.25 | 67108864 | 81.6 | 0 |
| cat_64mib | agentfs |  | 5 | 1139.45 | 1282.20 | 1282.20 | 1169.97 | 67108864 | 56.2 | 0 |
| cat_1gib | efs |  | 3 | 11723.69 | 11809.42 | 11809.42 | 11718.45 | 1073741824 | 87.3 | 0 |
| cat_1gib | agentfs |  | 3 | 18980.21 | 19264.84 | 19264.84 | 19074.16 | 1073741824 | 54.0 | 0 |
| write_large_64mib | efs |  | 3 | 1541.40 | 1692.13 | 1692.13 | 1576.30 | 0 | - | 0 |
| ls_flat_1000 | efs |  | 30 | 53.47 | 56.44 | 63.24 | 54.19 | 8000 | 0.1 | 0 |
| ls_flat_1000 | agentfs |  | 30 | 46.61 | 51.15 | 51.28 | 46.73 | 15007 | 0.3 | 0 |
| tree_10k | efs |  | 5 | 133.98 | 156.32 | 156.32 | 139.64 | 120072 | 0.9 | 0 |
| tree_10k | agentfs |  | 5 | 73.50 | 89.39 | 89.39 | 77.21 | 140060 | 1.8 | 0 |
| ls_flat_100k_paginated | efs | page | 20 | 84.14 | 95.67 | 97.15 | 85.12 | 510084 | 5.7 | 0 |
| ls_flat_100k_paginated | efs | total | 2 | 916.78 | 921.01 | 921.01 | 918.89 | 5100818 | 5.3 | 0 |
| ls_flat_100k_paginated | agentfs |  | 2 | 494.25 | 513.27 | 513.27 | 503.76 | 1500007 | 2.8 | 0 |
| timeline_empty | efs |  | 30 | 44.83 | 55.21 | 59.08 | 45.39 | 0 | - | 0 |
| timeline_empty | agentfs |  | 30 | 43.20 | 49.84 | 74.13 | 43.97 | 20 | - | 0 |

## Startup floor (--version p50, ms)

Per-invocation totals for small operations are dominated by process spawn + runtime init + DB open. Compare each small-op p50 against its side's floor here: differences at/below the floor are within startup noise and must not be read as engine cost (subtraction was tried and produced negative costs on Windows, where spawn+AV variance is several ms).

| Side | --version p50 | open-empty p50 |
|---|---:|---:|
| efs | 43.39 | 47.92 |
| agentfs | 34.69 | 46.49 |

## Known asymmetries (read before quoting)

- `write_large_64mib` is efs-only: upstream CLI write takes CONTENT as a single argv string (text, argv-length-limited); there is no stdin/file channel to compare at 64 MiB/binary.
- `ls_flat_1000`/`tree_10k` scope: upstream `fs ls` only supports `/` and is recursive; efs `ls` is one directory page (limit ≤ 10,000) and `tree` is the recursive form. Scenarios pair scope-equivalent outputs; stdout bytes differ by format.
- `ls_flat_100k_paginated`: efs has no single-invocation form (10 × 10,000-entry JSON pages; `total` group sums them); upstream is one recursive invocation.
- `timeline_empty` measures empty-timeline cost on both. Populated timelines are not equivalent workloads (different audit models) and are excluded.
- Seeded datasets bypass both engines (spec-0.4 SQL inserts after a CLI init); `doctor` on a seeded efs DB reports the bypassed accounting mismatch. Read paths are unaffected.
- Durability: efs defaults to WAL + synchronous=FULL; upstream binary defaults are its own (Turso engine). Totals include each side's commit path; no matched-durability claim.

## 2026-12-14 — Single-file executable, Windows x64

Same host and standard preset. The CLI used system SQLite 3.53.4
(`bf7c7f300318…`); the independent seeder still used bundled SQLite
3.54.1. No invocation failures. These are CLI measurements, not SDK
or cross-platform performance claims.

| Metric | Bundled baseline | System SQLite |
|---|---:|---:|
| `--version` p50 | 43.39 ms | 44.60 ms |
| Open-empty p50 | 47.92 ms | 48.77 ms |
| 64 MiB `cat`, median | 81.6 MiB/s | 84.2 MiB/s |
| 1 GiB `cat`, median | 87.3 MiB/s | 81.3 MiB/s |
| 64 MiB staged write p50 | 1541.40 ms | 1960.21 ms |

The initial staged-write result missed the migration target. An immediate
focused repeat (`--preset large --only write_large_64mib`, five samples
per executable) measured **1635.28 ms** bundled and **1529.19 ms** system
SQLite. The slowdown did not reproduce.

