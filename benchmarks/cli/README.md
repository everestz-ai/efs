<!-- Copyright 2026 the Efs authors -->
<!-- SPDX-License-Identifier: Apache-2.0 -->

# CLI-to-CLI benchmarks

Per-invocation wall-clock comparison of the two compiled CLIs over
their common surface: `efs` (this repo, bare `--db` mode) versus the
pinned upstream release binary `agentfs` v0.6.4 (direct
database-path form). Engine-level (SDK) numbers are a different lane
and are not claimed here.

## Binaries under test

| Side | Artifact | Provenance |
|---|---|---|
| efs | `efs.exe` (AOT, single file; host SQLite ≥3.53.0) | `dart compile exe -t packages/efs_cli/bin/efs.dart` (ADR-0005). Earlier recorded runs used the `dart build cli` bundle described below. |
| agentfs | `agentfs.exe` | Official v0.6.4 release asset `agentfs-x86_64-pc-windows-msvc.zip`, sha256 `6386f8156399803ed40f324e712b57541600abb73ce30fc0d05a46eca5fa9641` (verified against the asset digest before use) |

`dart compile exe` cannot be used for efs: the SDK refuses it when
the package graph contains build hooks (`'dart compile' does not
support build hooks, use 'dart build' instead. Packages with build
hooks: sqlite3.` — reproduced 2026-12-14 on Dart 3.15.0-214.0.dev).
`dart build cli` is the SDK-directed compiled equivalent and the
form used for code-asset bundles. It is
not a lesser substitute: the bundle `efs.exe` is AOT-compiled by the
same pipeline — verified 2026-12-14 by building a hook-free control
program both ways, producing byte-identical executables; for efs the
only delta from a hypothetical single-file exe is the external
`lib/sqlite3.dll` its embedded manifest references. (A single-file
`dart compile exe` variant via a non-`bin/` preload entrypoint was
prototyped and rejected: it relies on an SDK gate implementation
detail and still requires the DLL beside the exe.) The
driver records both exe paths, sizes, and SHA-256 hashes in every
summary so a run is reproducible against exact binaries. Never
benchmark `dart run efs_cli:efs` as a headline: JIT/pub startup is a
developer-experience cost, not the shipped CLI cost.

## Run

From the repo root, after building both binaries:

```bash
dart build cli -t packages/efs_cli/bin/efs.dart -o out-efs-bundle
dart pub get --directory=benchmarks/cli   # driver deps (sqlite3/crypto/path)
dart benchmarks/cli/tool/bench_cli.dart \
  --efs out-efs-bundle/bundle/bin/efs.exe \
  --agentfs /path/to/agentfs.exe \
  [--preset quick|standard|large] [--only a,b] [--keep-work]
```

Outputs `runs.jsonl` (one record per invocation: scenario, side,
wall ms, exit code, stdout bytes + SHA-256, stderr bytes, DB/WAL
sizes where relevant) and `summary.md` under
`benchmarks/cli/results/run-<timestamp>/`. Work directories
(including multi-GiB seeded DBs) are deleted afterwards unless
`--keep-work` is passed.

## Methodology

- **Per-invocation timing**, spawn → exit, stdin fed and stdout
  drained to a counting sink (bytes + SHA-256). Exit codes asserted;
  write scenarios verify final content by hash; cat scenarios record
  `expected_match` per repetition.
- **Interleaving:** repetitions alternate efs/agentfs so thermal or
  antivirus drift hits both sides equally. Three untimed warmup
  invocations per binary precede the scenarios.
- **Startup floor:** `--version` and open-empty baselines are
  measured per side. On Windows, spawn+AV variance is several ms and
  small-op p50s sit at/below the floor; the summary therefore
  reports the floor instead of subtracting it (subtraction produced
  negative "costs" — the operation is simply below CLI timing
  resolution). Only large-transfer scenarios (cat/write at MiB+
  scale) resolve engine/IO cost through the CLI.
- **Seeding (setup, never timed):** datasets are built by direct
  inserts into the portable spec-0.4 tables (`fs_inode`,
  `fs_dentry`, `fs_data`) after a CLI `init`, identically on both
  sides modulo each engine's observed `nlink` convention (efs:
  directories 1; upstream: 2 + direct subdirs). Probed 2026-12-14:
  both CLIs read SQL-seeded trees correctly via `ls`/`cat`. Seeding
  bypasses engine accounting, so `efs doctor` on a seeded DB reports
  a logical-bytes mismatch — expected, and disclosed in summaries.
- **Durability:** efs defaults to WAL + `synchronous=FULL`;
  upstream defaults are its own (Turso engine). No
  matched-durability claim is made; totals include each commit path.

## Scenarios and CLI asymmetries (probed on the pinned binaries)

| Scenario | efs form | agentfs form | Notes |
|---|---|---|---|
| `version` | `--version` | `--version` | startup floor |
| `open_empty` | `inspect` | `fs <db> ls /` | open + minimal work |
| `init` | `--db x init` | `init bench` (cwd) | records DB/WAL sizes |
| `write_small_100/4096` | `write` (stdin) | `write <path> <CONTENT>` (argv) | hash-verified both sides |
| `cat_4096/1mib/64mib/1gib` | `cat` | `fs cat` | seeded pattern files; MiB/s reported |
| `write_large_64mib` | `write` (stdin file) | — | **efs-only**: argv CONTENT cannot carry binary/large payloads |
| `ls_flat_1000` | `ls /flat --limit 1000` | `fs ls /` | upstream ls only supports `/`, recursively |
| `tree_10k` | `tree /` | `fs ls /` | scope-equivalent recursive listing |
| `ls_flat_100k_paginated` | 10 × cursor pages (JSON, ≤10k/page) | one recursive `ls /` | efs `total` group sums its pages |
| `timeline_empty` | `timeline` | `timeline <db>` | empty only; populated audit models differ |

Upstream's `fs` group exposes only `ls/cat/write` (verified via
`agentfs fs --help` on v0.6.4): no CLI `mkdir/rm/stat/cp/mv/kv`
counterparts exist to benchmark. efs-only commands
(`mkdir/rm/stat/cp/mv/ln/tree/kv/doctor/snapshot/export/import`)
and upstream-only commands (`mount/exec/run/sync/serve/migrate`)
are outside this lane.

## Latest run

See `RESULTS.md` in this directory for the recorded standard-preset
run (environment, binary hashes, per-scenario p50/p95/p99).
