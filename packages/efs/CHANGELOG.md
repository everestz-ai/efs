# Changelog

## Unreleased

## 0.1.2 - 2026-12-19

- Dart 3.14 modernization: strict analyzer/lint policy, public API
  documentation, and value-type `@immutable` annotations via `meta`.
  No API, storage-format, or behavior changes.

## 0.1.1 - 2026-12-15

- Internal: project cleanup

## 0.1.0 - 2026-12-14

- COW branching (Phase 9, ADR-0004): schema v2 adds `efs_branch` +
  `efs_content_ref` with transactional v1→v2 migration on writable
  open (read-only v1 refused). `checkout` forks build branches
  (eager metadata, inherited content ranges, chunk strip + VACUUM);
  `FsEngine` resolves inherited chunks and materializes on write,
  truncate clips `inherit_bytes`; attach digest-verifies the base
  artifact. Snapshot capture and export flatten branches to dense;
  doctor reports partial density on live COW workspaces. Backups
  now copy single-step (`nPage: -1`).
- Managed repositories (Phase 8b, ADR-0003): `Efs.openWorkspace`
  resolves by catalog id or name over `<repo>/catalog.db`;
  catalog snapshot create/list/openView/restore (sealed candidate →
  generation build → head flip → handle generation switch; busy
  fencing on handles/stages/pending audit), checkout forks,
  snapshot-vs-current `diff`, and `gc` (retired generations,
  unpublished candidates; pinned bases kept).
- Portable export/import (Phase 8c): `exportToFile` (spec-0.4,
  loss-inventory gated, lossy opt-in) and `Efs.importDatabase`
  validated reconstruction (allowlist inspection, shared doctor in
  sparse-tolerant portable mode, rechunking to 4096, sparse zero
  fill, SDK-dialect pending rows skipped + reported, overlays and
  unknown tables refused). Doctor gained portable/sparse modes.
- Bare-mode snapshots (Phase 8a): `Snapshots.createToFile` captures a
  pinned-boundary sealed artifact (read-txn pin → online backup →
  seal stages/handle-only inodes/receipts → doctor-validate →
  standalone-file publish; post-pin commits excluded, writers never
  blocked). `Snapshots.restoreToFile` builds a new workspace file
  with snapshot FS/KV + current audit history, fresh epoch, reset
  event feed, and one `workspace.restore` event. Managed catalog
  operations are covered below (Phase 8b). Pinned-backup semantics
  were probe-verified against the host SQLite library; Windows
  dir-sync durability remains best-effort (no host API) per §17 Q7.
- `Workspace.doctor` verification (Phase 7): read-only quick/deep
  tiers — SQLite `quick_check`/`integrity_check` + `foreign_key_check`
  plus semantic checks (rooted tree, link counts, dense chunk
  layout/lengths, symlink rows, KV/tool-calls JSON validity,
  logical-bytes accounting, event floor). Reports capped, sanitized
  `DoctorFinding`s; never writes or repairs. New public types in
  `src/db/verify.dart` (`DoctorMode`, `DoctorSeverity`,
  `DoctorFinding`, `DoctorReport`); the semantic checks are groundwork
  for Phase 8 import validation.
- Single-owner fencing + startup sweep (Phase 2 slice, ADR-0002):
  writable file-backed opens hold a reserved transaction on a separate
  `<db>.owner` control file; a second writer (same process, path
  alias, or another process) fails `busy`. `:memory:`/read-only opens
  are exempt. After acquiring ownership, a bounded sweep reaps
  dead-owner `efs_stage` trees and unpinned nlink-0 inodes, and pending
  audit records of dead owners are marked `interrupted`.
- Audit engine (Phase 6): `beginRun`/`endRun`/`beginCall`/`finishCall`
  with audit-seq allocation in the write transaction, exactly-once
  terminals (`conflict` on a second), projection of succeeded/failed
  calls into portable `tool_calls` (upstream second-formula duration
  with wall-clock-backward clamp; true elapsed preserved in
  `efs_call_end.elapsed_us`), seek-paginated timeline with captured
  high-water, and versioned NDJSON export. Payloads are redacted and
  size-limited before persistence by the new trusted
  `OpenOptions.auditRedaction` policy (`AuditRedactionPolicy`).
- `WriteBatch` now spans FS + KV + audit: typed FS commands
  (write/mkdir/remove/rename/copy/link/symlink/setMetadata) and audit
  commands (begin run/call, finish call, end run; caller-supplied ids
  where in-batch references are needed) apply in the one batch
  transaction with the KV commands. FS/KV commands may carry a
  `callId` attributing their `efs_event` rows (previously unused) and
  recording `efs_audit_change` summaries. Commit capabilities now
  follow command kinds (mutate for FS/KV, audit for lifecycle).
- Filesystem engine (Phases 3-4): virtual filesystem over the managed
  SQLite schema — component-at-a-time resolver (symlinks, `.`/`..`,
  bounded expansions), stat/list with keyset pagination, mkdir/write/
  remove/rename/copy/link/symlink, metadata updates, and temp creation.
  Every mutation is one transaction including its `efs_event` rows and
  logical-byte accounting. File handles pin inodes (unlink-while-open,
  rename/replace never retarget), with serialized cursor operations.
  Streaming includes bounded-window `openRead` (latest-detects-change,
  pinned-snapshot for file-backed databases) and staged, atomically
  published `replaceFileStream`. FS/kv/audit/snapshot operations are
  capability-checked per workspace grant.
- KV engine, atomic batches, and watch (Phase 5): default JSON
  namespace in portable `kv_store` (+ `efs_kv_meta` revision/expiry)
  and named JSON/binary namespaces in `efs_kv_extra`; missing ≠ JSON
  null, keyset prefix lists, CAS with epoch+revision tokens (ABA-safe),
  one sampled time per op for TTL (expired reads as absent;
  `sweepExpired` emits `kv.expired`), bounded keys/values. `WriteBatch`
  gains typed KV commands (`KvSetCommand`/`KvDeleteCommand`/
  `KvCompareAndSwapCommand`) applied after preconditions in one
  transaction with rollback, plus idempotent request receipts
  (`requestReceiptTtl`). Watch is a resumable `(epoch, seq)` feed over
  `efs_event` (post-commit hub + poll fallback, domain/prefix filters,
  `resyncRequired` for foreign/stale cursors, prompt unsubscribe).

- Foundation: public API contracts (`Efs`, `Workspace`, fs/kv/audit/
  snapshot types, `EfsException`), spec-0.4 + `efs_*` schema
  bootstrap/detection for bare-mode databases (detect-before-write,
  never silently downgraded), virtual-path validation, SQLite
  qualification probe (`tool/sqlite_probe.dart`), and a runnable
  example.
