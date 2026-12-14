# Efs Specification

> Normative contract for Efs formats and behavior. Implementation map:
> [`ARCHITECTURE.md`](ARCHITECTURE.md). Decisions: [`docs/adr/`](docs/adr/).
> Exact DDL and migration rules: `packages/efs/lib/src/db/schema.dart`
> and [`docs/formats/`](docs/formats/README.md).

Efs is an embeddable filesystem + persistent state store for AI agents,
backed by a single SQLite file. It preserves the upstream **FS
Specification v0.4** table shapes as its portable interchange profile and
adds namespaced `efs_*` extensions for stronger runtime contracts
(atomic cross-service transactions, handle lifetime, execution history,
change cursors, workspace management).

## Profiles

| Profile | Description | Status |
|---|---|---|
| `spec-0.4` (portable) | Upstream v0.4 shapes exactly: `fs_config` (`schema_version=0.4`, immutable `chunk_size`, default 4096), `fs_inode` (root ino 1, mode `040755`), `fs_dentry`, `fs_data`, `fs_symlink`, `kv_store`, `tool_calls`. Optional `fs_whiteout`/`fs_origin` recognized on import. No extra constraints/triggers; engine + verifier enforce invariants. | Export + validated import implemented; overlay flattening refused pending base-file qualification |
| managed (`efs_*`) | `efs_migration`, `efs_space`, `efs_inode_rev`, `efs_stage`, `efs_kv_meta`, `efs_kv_extra`, `efs_audit_order`, `efs_run`/`efs_run_end`, `efs_call`/`efs_call_end`, `efs_event`, `efs_audit_change`, `efs_request_receipt`, `efs_branch`, `efs_content_ref` (schema v2). | Implemented |
| `upstream-sdk-0.4` | Audit-dialect export (pending rows + `status` updates) matching upstream Rust/TS/Python SDKs. Named, fixture-qualified only. | Export gated on fixture qualification; import accepts the dialect (pending rows skipped + reported) |
| repository catalog (`efs_repo_*`) | Workspace/snapshot/generation/head lifecycle tables in a separate catalog DB (`<repo>/catalog.db`, artifacts under `snapshots/` + `generations/`). | Implemented (ADR-0003) |

The managed tables use the `efs_*` prefix (ADR-0001).

## Invariants

1. One canonical engine (Dart + stock SQLite, direct SQL, no ORM);
   one managed owner process per workspace generation.
2. Every mutation entry point is one SQLite transaction including its
   `efs_event` rows; path resolution happens in the using transaction.
3. Bounded everything: windows ≤ 1 MiB, capped `readFile`, cursors,
   quotas. Handles pin inodes, not paths.
4. Snapshots are pinned-boundary online backups, sealed then published;
   restore builds a new generation and preserves audit history.
5. Exports are explicit projections into new files with a loss report;
   imports are validated reconstructions — source DDL is never executed.
6. Default durability WAL + `synchronous=FULL`; reduced modes are named
   opt-ins. Unacknowledged commit = `outcomeUnknown`.
7. Workspace capabilities scope SDK operations; isolation ≠ sandbox.

## Compatibility

Interoperability is fixture-qualified per pinned upstream SDK
(commit `0a014ebd4918615baff589ed17486e557e7c6a23`), not assumed from
schema similarity. 64-bit IDs/offsets/counters are decimal strings in
JSON interfaces. Virtual paths are absolute UTF-8, `/`-separated,
case-sensitive, bytewise; `\` is an ordinary virtual character.
