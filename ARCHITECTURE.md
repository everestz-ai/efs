# Efs Architecture

> Current architecture. Normative contract: [`SPEC.md`](SPEC.md).
> Decisions: [`docs/adr/`](docs/adr/README.md). Future work:
> [`roadmap.md`](roadmap.md).

## Shape

One canonical engine in Dart over stock SQLite. FS, KV, audit, and
snapshots share transactions inside the core package (`packages/efs`).
Today the SDK and CLI run the engines synchronously on the caller's
isolate under a single workspace owner; a writer-isolate actor is
future work (see roadmap). Future adapters — TypeScript worker, mount
helpers, macOS Flutter plugin — go through the public workspace API or
the workspace owner, never the database file directly.

```text
Today:
Trusted host / agent dispatcher ── issues a workspace capability ──┐
Dart SDK ────────────────┐                                          │
CLI ─────────────────────┼──► Workspace owner (one process) ────────┤
                         │        synchronous engines               ▼
                         │        FS + KV + audit transactions
                         └───────────────────┬──────────────────────┘
                                             ▼
                                   Managed SQLite + WAL
                                             │
                          online backup / export / restore
                                             ▼
                         Repository catalog + sealed artifacts

Future adapters (not yet built): TypeScript worker ── local RPC ──┐
Mount helpers (libfuse / WinFsp / FSKit) ── local IPC ────────────┴─► owner
```

Commit boundary: validate capability → `BEGIN IMMEDIATE` → FS/KV/audit
changes + `efs_event` rows → `COMMIT` → reply/wake subscribers.
Restore boundary: fence writes → build + verify a **new generation** →
switch catalog head → reopen (old handles stale). Neither mode ever
overwrites an open SQLite file in place.

## Repository map

| Path | Contents |
|---|---|
| `packages/efs/lib/efs.dart` | Public API barrel (only supported import) |
| `packages/efs/lib/src/errors.dart`, `events.dart`, `diagnostics.dart` | Typed errors, change feed types, diagnostics hook |
| `packages/efs/lib/src/fs/` | `VirtualPath` validation; FS engine with handles + bounded streaming |
| `packages/efs/lib/src/db/` | Schema DDL + detection/bootstrap; `<db>.owner` fencing + bounded startup sweep; system-SQLite FFI wrapper (`system_database.dart`, bindings in `lib/src/third_party/`) |
| `packages/efs/lib/src/kv/` | KV/TTL/CAS engine |
| `packages/efs/lib/src/audit/` | Audit lifecycle/timeline/export engine (ADR-0002) |
| `packages/efs/lib/src/snapshot/` | Bare + managed snapshot engines, repository catalog, diff/gc, COW, export/import |
| `packages/efs/lib/src/workspace/` | `Efs`, `Workspace`, grants, options, FS+KV+audit batches, watch feed |
| `packages/efs/tool/sqlite_probe.dart` | Loaded-SQLite qualification probe |
| `packages/efs_cli/` | `bin/efs.dart` trampoline; full CLI surface incl. snapshot group + export/import (bare `--db` and managed `--workspace/--repo`); `mount`/`unmount` planned stubs |
| `benchmarks/`, `integration/` | Harness/fixture homes (placeholders with phase gates) |
| `docs/adr/` | Repository-level decisions (canonical numbering) |

Deferred by design (created at their phase, see `roadmap.md`):
`packages/efs_native`, `packages/efs_flutter`, `sdk/typescript/`,
`native/{linux,macos,windows}/`.

## Key decisions

Local records in [`docs/adr/`](docs/adr/README.md):

- **Engine:** stock system SQLite via generated direct FFI bindings,
  direct SQL, upstream v0.4 schema for interchange — `docs/adr/0005`.
- **Ownership:** one owner process per workspace; fenced by a reserved
  transaction on a separate control file, plus audit/batch semantics —
  `docs/adr/0002`.
- **Repositories/snapshots:** managed catalog, restore generations,
  gc, export/import — `docs/adr/0003`.
- **Branching:** immutable flat bases + COW inherited ranges,
  flattening at snapshot/export — `docs/adr/0004`.
- **Name/layout:** `efs` naming and monorepo layout — `docs/adr/0001`.

Recorded in `SPEC.md` invariants rather than standalone ADRs:
capabilities scope SDK operations (isolation ≠ sandbox); WAL +
`synchronous=FULL` default durability; exports are projections, imports
are reconstructions. Execution-model evolution (writer isolate) is
tracked in `roadmap.md`.

## Non-negotiables

Atomicity by transaction · resolve-in-the-using-transaction · bounded
everything · handles pin inodes · sealed-then-published snapshots ·
explicit durability · no host-path fallback from virtual paths.
Full list: `SPEC.md` Invariants and AGENTS.md §4. Anything that would
violate one needs an ADR.
