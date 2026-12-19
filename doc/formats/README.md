# Formats

Byte-level format documentation. Exact DDL is normative in
`packages/efs/lib/src/db/schema.dart`; profile contracts are in
[`AGENTS.md`](../../AGENTS.md) §5 and
[`ARCHITECTURE.md`](../../ARCHITECTURE.md). This page summarizes layout
and rules so the formats can be read without the implementation.

## `spec-0.4` portable profile

Export creates a **new** SQLite file containing only the portable
tables: `fs_config` (`schema_version=0.4`, decimal-text `chunk_size`),
`fs_inode`, `fs_dentry`, `fs_data`, `fs_symlink`, `kv_store`,
`tool_calls`, plus their indexes. Root inode is 1 (`040755`, no dentry).
Portable tables carry no extra constraints or triggers — the engine
and verifier enforce invariants (rooted acyclic tree, `nlink`
correctness, dense contiguous chunks ending at exact logical size).

Export is an explicit projection: managed-only data (named/binary KV,
TTLs, pending or non-projected audit records) is omitted only under an
explicit lossy opt-in, with an omission inventory either way.

## Managed profile (`efs_*`, schema v2)

Managed databases add the `efs_*` tables described in
[`AGENTS.md`](../../AGENTS.md) §2 and §5 to the portable profile.
Version truth is the `efs_migration` table
(version + SHA-256 of the DDL that produced it), **not**
`PRAGMA user_version`:

- Fresh bootstrap writes portable + managed DDL, `fs_config`, root
  inode, and the v2 migration row in one transaction.
- v1 → v2 (COW tables) applies transactionally on writable open under
  exclusive ownership.
- Unknown/absent versions are refused — never silently downgraded.
  A spec-0.4-shaped file without managed extensions is never
  write-opened directly; use validated import (below).

## Repository catalog

Managed repositories keep a separate catalog database
(`<repo>/catalog.db`, `efs_repo_*` tables) beside `snapshots/`
(immutable sealed artifacts) and `generations/` (workspace DB files).
The catalog is never enlisted in filesystem operation transactions.
Catalog heads flip only after a new generation is built and verified;
the previous generation is closed first (restore fencing).

## Import reconstruction

Imported databases are rebuilt into a fresh managed database:
allowlisted schema inspection only (**source DDL is never executed**),
values bound, never interpolated. Sparse holes are materialized as
zeros (and counted), foreign chunk sizes are rechunked to 4096,
SDK-dialect pending rows are skipped and reported, and overlay
(`fs_whiteout`/`fs_origin`) databases are refused without the actual
base file. The destination is doctor-validated before it becomes
visible.

## NDJSON export

Audit timeline export is versioned NDJSON (one JSON object per line)
with 64-bit IDs/counters as decimal strings. The exact record shapes
are defined by the audit export types in
`packages/efs/lib/src/audit/`; this page intentionally does not
duplicate wire fields that can drift from code.
