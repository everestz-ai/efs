# ADR-0004: COW branching representation and flattening points

| | |
|---|---|
| Status | Accepted 2026-12-14 |
| Extends | Plan §5.2, §9; ADR-0003 |
| Slices | Phase 9 (schema v2, FS resolution, fork build, snapshot/export flattening) |

## Representation

A COW generation is an ordinary managed database (`profile='cow'`)
whose eager copies (inodes, dentries, symlinks, KV, audit) are
branch-local, while regular-file *content* for inherited ranges
stays in the immutable sealed snapshot artifact that already lives
in `<repo>/snapshots/`. `efs_branch(singleton, base_snapshot_id,
base_digest)` identifies the base; `efs_content_ref(ino, base_ino,
inherit_bytes)` records per-inode inherited ranges (full logical
size at fork). Schema v2 adds two tables; v1 databases migrate
transactionally on writable open under fencing (read-only v1 refused).

## Resolution and materialization

Reads resolve local chunk → base chunk (clamped to
`inherit_bytes`) → zeros, inside the FS engine
(`readChunkRange` resolver + `_readResolvedChunk`). Splice
read-modify-write therefore materializes only touched chunks.
Truncate-shrink clips `inherit_bytes` in the same transaction —
re-expansion then reads zeros, never resurrected base bytes
(the boundary chunk is materialized trimmed even when the resolved
view is already clamped). Hardlinks share the inode and its ref;
a handle-pinned unlinked inode keeps its ref until reaped (FK
cascade). `openRead(snapshot)` pinned-aux mode is disabled for COW
(the aux snapshot cannot coherently see ref clips mid-stream); the
revision-checked path resolves and detects changes.

## Attach verification

Opening a COW generation resolves the base artifact — via the
catalog generation base for repository handles, or the sibling
`../snapshots/<base_id>.db` convention for bare opens — verifies
its SHA-256 against `efs_branch.base_digest`, and opens it
read-only. Missing/tampered/chained bases refuse `corrupt`.
Attach failure closes the generation database (no fencing leak).

## Fork build and flattening

`checkout` builds the branch by backing up the artifact, inserting
refs for every regular inode, deleting local `fs_data`, and
`VACUUM`-ing the private candidate (branch disk ∝ metadata).
The catalog generation row pins `base_snapshot_id` (existing gc
pinning). Flattening happens at the two checkpoint points, never
by chaining: snapshot capture materializes inherited chunks into
the artifact and drops branch descriptors (`profile='dense'`);
export emits the resolved logical view. Doctor on a live COW
workspace skips density/length checks for ref'd inodes with one
explicit warning — full checks apply to flattened artifacts.

## Consequences

- Gates: `cow_test.dart` (no-copy fork size, single-chunk
  materialization, truncate clip/no-resurrection, hardlink +
  pinned-unlink semantics, snapshot flattening, COW export,
  tampered/missing base refusal, sibling bare open);
  `migration_test.dart` (v1↔v2 both directions).
- Single-step backups (`nPage: -1`) replace the sqlite3 package's
  250 ms-per-5-pages stepping for our pinned/quiescent sources —
  a stepped copy of a 1 GiB database was measured impractical.
- Known limits: open-time base digest verification hashes the
  whole artifact per open; live-COW doctor density is partial;
  snapshot-under-write-load performance on COW branches follows
  the same pinned-boundary rules as dense.
