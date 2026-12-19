# ADR-0003: Managed repository catalog, restore generations, gc, export/import

| | |
|---|---|
| Status | Accepted 2026-12-14 |
| Extends | Plan §5.3, §5.4, §8, §9; ADR-0002 |
| Slices | Phase 8b (catalog, managed snapshots, diff, gc), Phase 8c (export/import) |

## 1. Repository layout and identity

- `<repo>/catalog.db` holds the `efs_repo_*` catalog; sealed snapshot
  artifacts live in `<repo>/snapshots/<id>.db` and workspace
  generations in `<repo>/generations/<id>.db`. File names are
  repo-generated (`<id>.db`); no user input reaches a path component.
- Catalog workspace id **is** the generation DB's
  `efs_space.workspace_id`. Creation bootstraps the first generation
  file first and adopts its id; checkout patches a freshly generated
  id into the forked copy. There is exactly one workspace identity.
- `Efs.openWorkspace(repo, ref)` resolves `ref` by catalog id, then by
  name. With `create: true` a missing workspace is created under
  `ref` as its name. Catalog connections are per-operation and short;
  the catalog is never enlisted in FS transactions (§5.3).

## 2. Publication and restore generations

- Candidates are sealed files renamed into place *before* the short
  catalog transaction publishes them (snapshot insert, or generation
  insert + head flip). A crash in between leaves an unpublished
  candidate that gc reclaims (§4).
- Managed `restore` builds a new generation from the artifact with
  the **current** audit history copied over (the 8a
  `_buildRestoredFile` path), rechecks settling (no open handles, no
  stages, no pending runs/calls) immediately before the flip, then
  flips the head in one catalog transaction. The live `Efs` handle
  then swaps its engine set to the new generation file; `Workspace`
  objects obtained earlier keep the closed old engine set and fail
  stale — that is the fencing contract (§9), and reopening resolves
  the new head.
- `checkout` (fork) is an exact historical copy: artifact audit
  history stands, epoch/workspace id are fresh, the event feed is
  reset, and one `workspace.checkout` event is appended. Captured
  pending records are marked `interrupted` by normal ownership
  recovery when the fork is first opened writable — the same rule as
  everywhere else, never a silent drop.
- Snapshot references in the managed API and CLI resolve by id, then
  by name. Artifact digest/size are verified against the catalog
  before any use (`openView`/`restore`/`checkout`/`diff`).

## 3. Diff

`diff(snapshot)` compares the snapshot against the **current**
workspace: streamed whole-tree scan (bounded SHA-256 windows, node
cap) plus default-namespace KV. Content (bytes/link target/KV
value/type) and metadata (mode/uid/gid/mtime/KV expiry) changes are
distinguished; rename detection remains advisory-only (not attempted).

## 4. GC scope

`gc` deletes only: retired (non-head) generations (file + owner
sidecar + row), unpublished artifact-shaped candidates
(`*.db`/`.partial-*` not in the catalog — live fencing/WAL sidecars
are never candidates), and rows stuck in `deleting` state (finalized
file-then-row). Ready snapshots are named user artifacts and are
never deleted; snapshots referenced as a generation base are pinned
and reported. Dry-run reports identical counts/bytes.

## 5. Export (spec-0.4) and loss inventory

Export writes a new portable-only file (no `efs_*` tables) at a
confirmed-absent path: FS without stages/handle-only inodes, default
JSON KV, completed `tool_calls`. Managed-only data that the
projection would lose — named/binary KV entries, KV TTLs, pending
calls/runs, cancelled/interrupted terminals — is inventoried; export
refuses (`unsupportedFormat`) unless the caller opts into lossy.
The `upstream-sdk-0.4` profile remains gated on fixture qualification
against pinned SDKs (§5.4) and currently refuses.

## 6. Import (validated reconstruction)

Sources are inspected, never executed: allowlisted table/column
shapes, `schema_version=0.4`, sane chunk size, then the shared doctor
semantic checks in portable mode with sparse tolerance. Unknown
tables and non-empty `fs_whiteout`/`fs_origin` overlays are refused
(flattening requires the actual base file). Reconstruction batches
into a fresh managed DB: inode numbers and hardlink topology are
preserved, content is rechunked to 4096 (foreign chunk sizes
accepted), sparse holes are materialized as zeros and counted, and
the destination is doctor-validated before it becomes visible.
SDK-dialect sources (extra `tool_calls.status`) import completed
rows; rows with neither result nor error are pending by shape and
are skipped + counted — never invented into outcomes.
`Efs.importDatabase` returns the opened workspace plus the full
`ImportReport` disposition.

## 7. CLI shape

`snapshot create NAME` (managed) vs `snapshot create --to FILE`
(bare); `list`/`restore`, `fork`, `diff`, and `gc` are managed-only
(bare selection → `unsupported`, exit 78). `export` works in both
modes; `import SRC --to DEST` takes no selection target. Catalog
snapshot references accept id or name.

## Consequences

- Gates: `repository_test.dart` (creation/resolution, restore
  rollback + generation swap + stale old handles, settling fences,
  checkout interruption + independence, diff, gc dry/apply, bare
  refusals); `export_import_test.dart` (loss gate, portable-only
  artifact, round-trip incl. hardlinks, 8192→4096 rechunk, sparse
  fill, dialect pending skip, overlay/non-DB refusals);
  `snapshot_command_test.dart` (CLI lifecycle, bare `--to`, exports).
- Known limits: upstream-sdk export and overlay flattening await
  fixture qualification; Windows directory-sync durability for
  publication renames remains best-effort (§17 Q7).
