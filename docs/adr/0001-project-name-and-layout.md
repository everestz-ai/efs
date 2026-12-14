# ADR-0001 — Project name `efs`, workspace layout, and scaffold scope

- **Status:** Accepted (2026-12-14)
- **Context:** Recorded 2026-12-14 during the initial scaffold.
  AGENTS.md §2/§6/§7.
- **Supersedes naming in:** the project's earlier internal design draft
  (removed in the 2026-12-14 docs cleanup; preserved in git history),
  which used the upstream product name for this project. This ADR
  records the naming/scope substitutions applied to it. Upstream
  references (upstream FS
  Specification v0.4, upstream SDKs) are named generically; this
  repository uses no upstream vendor naming anywhere.

## Decision

### 1. Name mapping (plan text → this repository)

| Plan | This repo |
|---|---|
| AgentFS (this project) | **Efs** / `efs` |
| `AgentFS.open(...)` | `Efs.open(...)` |
| `AgentFsException` | `EfsException` |
| `packages/agentfs/` | `packages/efs/` |
| `packages/agentfs_cli/`, `bin/agentfs.dart` | `packages/efs_cli/`, `bin/efs.dart` (executable `efs`) |
| `packages/agentfs_native/` (Phase 11) | `packages/efs_native/` |
| `packages/agentfs_flutter/` (Phase 11) | `packages/efs_flutter/` |
| `afs_*` managed tables/indexes | `efs_*` |
| `repo_*` catalog tables | `efs_repo_*` |
| CLI invocation `agentfs …` | `efs …` |

Unchanged: portable profile name `spec-0.4`, table shapes
(`fs_config`, `fs_inode`, …, `tool_calls`), upstream commit pin
`0a014ebd4918615baff589ed17486e557e7c6a23`, and all plan semantics.

### 2. Additive error code

`EfsErrorCode.unsupported` is added to the plan §8 code list. It exists
so phase-gated scaffold surfaces fail with a stable, typed code that
names the roadmap phase, instead of leaking `UnsupportedError` or
pretending to work. CLI mapping: exit 78. Remove/keep decision is
revisited when Phase 7 freezes the API; it is pinned by tests meanwhile.

### 3. Workspace layout (Phase 1 slice of plan §14)

- Root `pubspec.yaml` is a pub-workspaces root (`resolution: workspace`
  in members): `packages/efs`, `packages/efs_cli`.
- `packages/efs_native`, `packages/efs_flutter`, `sdk/typescript/`, and
  `native/` are **not** created until Phases 10–11 (AGENTS.md §6).
- Root `benchmarks/`, `integration_tests/{fixtures,interop,crash,mount}/`,
  `docs/{protocol,formats,security}/`, `examples/` exist as documented
  placeholders with phase gates; they gain executable content at their
  phase.
- SDK floor raised to Dart `^3.12.0` with Phase 1 (min + current stable
  in CI), as AGENTS.md §2 directed.

### 4. Dependencies trimmed to named uses (plan §13, AGENTS.md §7)

- Core `efs`: `sqlite3` (engine), `crypto` (SHA-256: migration checksum
  now, snapshot/export digests in Phase 8), `path` (host paths only).
- CLI `efs_cli`: `args`, `path`, `efs`.
- Removed from the template candidate list: `freezed*`, `glob`,
  `path_provider`, `pigeon` (Phase 11 `efs_flutter` only), `uuid`
  (ids from `Random.secure`), `watcher`, `mason_logger`, `yaml`, `file`,
  `collection`, `meta`, `sqlite_async` (benchmark candidate behind the
  plan §15 selection gate — not a dependency until measured), `cli_util`
  (add when the CLI first spawns a Dart subprocess), `very_good_analysis`
  (single analysis policy is `lints/recommended`, as scaffolded).

### 5. Scaffold scope vs. phases

Landed now (Phase 1 + the bootstrap slice of Phase 2):

- Public API contracts (`Efs`, `Workspace`, fs/kv/audit/snapshot types,
  `EfsException` codes, events, options) — shape-complete per plan §8.
- Managed-database detection + one-transaction bootstrap of the
  portable + managed schema (`lib/src/db/`), WAL/durability pragmas.
- CLI: `init`/`inspect` implemented for bare mode; all other §8 commands
  registered as planned stubs (exit 78, phase named).
- `tool/sqlite_probe.dart` qualifying the loaded SQLite build
  (observed: `sqlite3` 3.9.3 → SQLite 3.54.1, WAL + backup verified).

Explicitly **not** landed (next steps, in order): writer-isolate actor
and owner fencing (Phase 2 proper, ADR-002/003), VFS engine (Phase 3).
`Efs.open` currently connects on the caller's isolate; opening one file
through two handles concurrently is unsupported until Phase 2.

## Consequences

- [+] One consistent name across packages, binary, types, and schema;
  no production databases exist yet, so the `efs_*` prefix is free.
- [+] CLI surface and exit codes are pinned by tests before engines land.
- [−] Plan text and this repo differ in naming; readers must apply the
  table above. A future plan revision should fold this ADR in.
- [−] `dart run efs` is ambiguous in-workspace (core package `efs` vs.
  CLI executable `efs`); use `dart run efs_cli:efs …` inside
  `packages/efs_cli`, or `dart run bin/efs.dart …`.
