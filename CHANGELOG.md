# Changelog

All notable changes to Efs. Format: [Keep a Changelog](https://keepachangelog.com/);
versioning: [SemVer](https://semver.org/) once 1.0 lands (pre-1.0 minors
may break APIs; portable-format changes always ship migrations + fixtures).

## [Unreleased]

## [0.1.2] - 2026-12-19

### Changed

- Dart 3.14 modernization: strict `very_good_analysis` lint policy,
  formatted sources, public API documentation, and `@immutable`
  value-type annotations via `meta`. No filesystem, storage-format,
  or CLI behavior changes.
- Repository layout and documentation cleanup: `docs/` → `doc/`,
  `benchmarks/` → `benchmark/`, runnable examples consolidated under
  `example/`, and a doc-only workspace library so dartdoc/pana can
  document the workspace package.

## [0.1.1] - 2026-12-15

### Changed

- `efs` republished as 0.1.1 (lockstep bump across workspace, core,
  and CLI pubspecs) with an expanded README and internal comment
  cleanup. No API, format, or behavior changes.

## [0.1.0] - 2026-12-14

### Added

- One-line installers (`install.ps1` for Windows, `install.sh` for
  macOS/Linux) over GitHub Release assets: per-user install with SHA-256
  verification, PATH setup, and a smoke test. GitHub Actions CI and
  tag-driven release workflows build and publish the standalone
  executables. See [ADR-0006](doc/adr/0006-one-line-installer-releases.md).

### Changed

- The desktop CLI can be built as a single executable with `dart compile exe`.
  Efs loads SQLite 3.53.0+ from the host through generated direct FFI
  bindings. Existing workspace and portable database formats are unchanged.
  See [ADR-0005](doc/adr/0005-system-sqlite-ffi.md).

### Added (Phase 9: COW branching)

- `checkout` forks are now copy-on-write: branch DBs carry eager
  metadata/KV/audit plus `efs_content_ref` inherited ranges into
  the sealed base snapshot; reads resolve local → base → zeros,
  writes materialize touched chunks only, truncate clips
  inheritance. Snapshot/export of a branch flatten to dense.
  Schema v2 (`efs_branch`/`efs_content_ref`) with transactional
  v1→v2 migration on writable open. Decisions: ADR-0004.

### Added (Phase 8b/8c: managed repositories, export/import)

- Managed repositories: `Efs.openWorkspace` over a catalog
  (`<repo>/catalog.db` + `snapshots/`/`generations/`), catalog
  snapshot create/list/restore with generation head-flip, checkout
  forks, `diff`, and `gc`. CLI snapshot group implemented
  (managed; bare `snapshot create --to`).
- Portable interchange: spec-0.4 `export` with loss inventory +
  lossy opt-in, validated-reconstruction `import` (rechunking,
  sparse fill, SDK-dialect pending skip; overlays refused).
  Decisions: ADR-0003. MVP gate (Phases 1–8) closed.

### Added (Phase 8a: bare-mode snapshots)

- `Workspace.snapshots.createToFile` / `restoreToFile`: pinned-boundary
  capture to a sealed standalone artifact and restore to a new file
  (snapshot FS/KV + current audit history, fresh epoch). Managed
  catalogs follow in Phase 8b. Details in `packages/efs/CHANGELOG.md`.

### Added (Phase 7: CLI wiring + doctor)

- CLI: FS group (`ls/mkdir/cat/write/rm/tree/stat/cp/mv/ln/readlink`),
  `timeline`, and read-only `doctor` wired over the core engines
  (planned stubs removed; snapshot-group and mount commands remain
  exit-78 planned). `cat`/`write` stream raw bytes (`--json`
  refused); `doctor` exits 74 on error findings.
- Core: `Workspace.doctor` — quick/deep read-only verification with
  semantic checks (tree, link counts, chunk density, accounting),
  capped sanitized findings. Details in `packages/efs/CHANGELOG.md`
  and `packages/efs_cli/CHANGELOG.md`.

### Added (Phase 2 fencing slice, Phase 6 audit, FS+audit batches)

- Single-owner fencing: writable file-backed databases are fenced by a
  reserved transaction on a separate `<db>.owner` control file, and
  the acquiring owner runs a bounded startup sweep (dead-owner stages,
  unpinned zero-link inodes, interrupted pending audit records).
  A second writer now fails `busy` instead of corrupting state.
  Decisions: ADR-0002.
- Audit engine: run/call lifecycle with exactly-once terminals,
  portable `tool_calls` projection, seek-paginated timeline, NDJSON
  export, and trusted pre-persistence redaction via
  `OpenOptions.auditRedaction`.
- `WriteBatch` spans FS + KV + audit atomically, with per-command
  audit-call attribution (`callId` → `efs_event.call_id` +
  `efs_audit_change`). Details in `packages/efs/CHANGELOG.md`.

### Added (Phase 5: KV, batches, watch)

- KV/TTL/CAS engine (default portable JSON namespace + named JSON/binary
  namespaces, epoch+revision CAS tokens, sampled-time TTL with explicit
  sweep), atomic `WriteBatch` KV commands with preconditions and
  idempotent request receipts, and the resumable `(epoch, seq)` watch
  feed — in core and as CLI `kv get|set|delete|list|cas`. Details in
  `packages/efs/CHANGELOG.md`.

### Added (scaffold)

- **Project renamed to Efs** (ADR-0001): packages `efs` / `efs_cli`,
  executable `efs`, public types `Efs` / `EfsException`, managed tables
  `efs_*`. Replaces the `dart create` template package `afs`.
- Pub-workspace monorepo: `packages/efs` (core) + `packages/efs_cli`
  (CLI); Dart SDK floor `^3.14.0`.
- Core public API contracts: `Efs.open`, `Workspace` (fs/kv/audit/
  snapshots), `FileStat`/handles, KV + audit types, events/cursors,
  grants/options/batches, typed `EfsException` codes (incl. additive
  `unsupported` for phase-gated surfaces).
- Bare-mode database bootstrap + detect-before-write: portable
  `spec-0.4` + managed `efs_*` schema in one transaction, root inode,
  WAL + durability pragmas, migration checksum (SHA-256). Portable-only
  databases enter through validated import (Phase 8c, above).
- Virtual-path lexical validation (`VirtualPath`): absolute, bytewise
  limits, no normalization (resolver semantics stay transactional).
- CLI: `init` (no-overwrite) and `inspect` implemented for `--db`;
  `--json` machine mode with string-encoded counters; pinned sysexits
  exit codes; all remaining §8 commands registered as planned stubs
  (exit 78 naming their phase). `--workspace` XOR `--db` enforced.
- `tool/sqlite_probe.dart` (loaded SQLite qualification: observed
  SQLite 3.54.1 via `sqlite3` 3.9.3; WAL + backup verified).
- Docs: `ARCHITECTURE.md`, ADR-0001, `benchmark/`, `integration/`,
  and `doc/{adr,protocol,formats,security}` placeholders, desktop-only
  CI workflow (Linux/macOS/Windows × Dart 3.14/stable).

### Removed

- Template `calculate()` library/bin/test and unused candidate
  dependencies (freezed, glob, path_provider, pigeon, uuid, watcher,
  mason_logger, yaml, file, collection, meta, sqlite_async, cli_util,
  very_good_analysis) per plan §13 dependency policy.

### Known limitations (by design, current scope)

- Desktop only (Linux/macOS/Windows); Android/iOS/Web unsupported.
  A system SQLite 3.53.0+ library is required at runtime (ADR-0005).
- `mount`/`unmount` remain planned stubs (exit 78, Phase 11); no OS
  sandboxing claims. The connection lives on the caller's isolate;
  single-owner fencing is in place (see above).
