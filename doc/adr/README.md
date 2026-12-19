# Architecture Decision Records

Decisions that diverge from, extend, or instantiate the contracts in
[`ARCHITECTURE.md`](../../ARCHITECTURE.md) and
[`AGENTS.md`](../../AGENTS.md) are recorded here in the same change
(AGENTS.md §3). Numbering in this directory is canonical and
sequential; new ADRs append, never reuse.

| ADR | Title | Status |
|---|---|---|
| [0001](0001-project-name-and-layout.md) | Project name `efs`, workspace layout, scaffold scope | Accepted 2026-12-14 |
| [0002](0002-ownership-audit-batch.md) | Ownership fencing + startup sweep, audit semantics, FS+audit batches | Accepted 2026-12-14 |
| [0003](0003-managed-repository-snapshots.md) | Managed repository catalog, restore generations, gc, export/import | Accepted 2026-12-14 |
| [0004](0004-cow-branching.md) | COW branching representation and flattening points | Accepted 2026-12-14 |
| [0005](0005-system-sqlite-ffi.md) | System SQLite via FFI for a single-file desktop CLI | Implementation; desktop qualification in progress |
| [0006](0006-one-line-installer-releases.md) | One-line installers over GitHub Release assets | Implemented in repo; first GitHub Release pending |
