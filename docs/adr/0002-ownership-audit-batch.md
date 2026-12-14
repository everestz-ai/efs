# ADR-0002: Ownership fencing, audit engine semantics, FS+audit batches

| | |
|---|---|
| Status | Accepted 2026-12-14 |
| Extends | Plan §5.2, §6, §7, §8; ADR-0001 |
| Slices | Phase 2-lite (fencing + sweep), Phase 6 (audit), batch FS/audit commands |

## 1. Single-owner fencing + startup sweep

- Writable, file-backed opens acquire a **separate `<db>.owner` SQLite
  control file** (path derived from the canonicalized data path, so
  aliases map to one control file) and hold a `BEGIN IMMEDIATE`
  reserved transaction for the handle's lifetime. The transaction is
  never committed; close rolls it back, and abrupt process death
  releases it via the OS/hot-journal recovery. Acquisition fails fast
  (`busy_timeout = 0`): contention is `EfsErrorCode.busy`
  ("workspace is owned by another process"), never a silent wait or a
  second writable engine.
- `:memory:` and read-only opens are exempt: they hold no writable
  ownership, create no control file, and run no sweep/recovery.
- **Startup sweep** (after ownership is acquired, before the handle is
  returned), in bounded transactions with no revision bump and no
  events: reap every `efs_stage` tree (all stages at this point belong
  to a dead owner — fencing proved it), then unpinned nlink-0 inodes.
  Logical-byte accounting is untouched (detach already subtracted
  pinned inodes; stage inodes were never counted).
- The database owner's identity (`ownerId`, fresh per writable open)
  is stamped as `efs_stage.owner_id` / `efs_run.owner_id`. Audit
  recovery (layered in `Efs.open` after the DB-level sweep, so the
  audit engine owns its SQL) marks pending calls/runs of any *other*
  owner `interrupted` — calls before their runs, in bounded
  transactions. A clean close leaves pending records pending; only the
  next owner interrupts them. `interrupted` never implies the external
  action did not run.

## 2. Audit engine (Phase 6)

- Lifecycle writes are single transactions allocating their seq from
  `efs_audit_order` in the same txn. Standalone audit writes **do not
  bump `efs_space.revision` and write no `efs_event` rows**: the watch
  feed is the FS/KV invalidation feed; audit has its own seq-ordered
  timeline. (Inside a batch, FS/KV commands still bump once.)
- Terminals are exactly-once: a second terminal is `conflict`,
  unknown ids are `notFound`, beginning work in an ended run/parent is
  `conflict`, and a parent call from another run is an
  `ArgumentError`. Status payload rules: succeeded carries a result
  (JSON `"null"` when absent) and no error; failed carries an error
  (synthesized `{"message": ...}` when absent) and no result;
  cancelled/interrupted carry an error only.
- **Projection** (§7): only succeeded/failed calls project into
  `tool_calls`. `duration_ms` uses the upstream second formula —
  `(completed_at - started_at) * 1000` over second-resolution
  timestamps — with `completed_at` clamped up to `started_at` when
  wall time went backwards. The caller's actual elapsed (monotonic
  map when available in-session, else the supplied `elapsed`, else
  null) is preserved in `efs_call_end.elapsed_us`.
- **Redaction policy location (decision):** a new trusted-host type,
  `AuditRedactionPolicy`, supplied via `OpenOptions.auditRedaction`
  (alongside the existing diagnostics callback) — never
  agent-controlled. Sensitive-key values (case-insensitive exact match
  against `redactedKeys`, defaulting to credential-like keys) are
  replaced, and oversized payloads persist as omission markers.
  Applied before binding in begin/finish/end, so extension rows, the
  portable projection, timeline payloads, and NDJSON export only ever
  see redacted text. Payloads must be JSON-encodable or `Uint8List`
  (stored base64-tagged); errors may also be a `String` or
  `Exception`/`Error` (stored as `{"message": ...}`).
- **Timeline:** `efs_audit_order.seq` seek pagination. The first page
  captures the high-water seq; cursors carry it, so terminals arriving
  mid-pagination do not change earlier pages ("pending as of
  high-water"). Filters: `runId` (run + its calls), `name` (call
  entries), `status` (terminal entries). Malformed cursors and
  out-of-range limits are `ArgumentError`.
- **Export:** versioned NDJSON (`"v": 1` per line, header line pins the
  captured high-water; 64-bit counters as decimal strings), batched
  reads bounded at 100 rows.

## 3. FS + audit commands in `WriteBatch`

- `FsEngine` exposes txn-scoped `apply*` methods (mirroring
  `KvEngine.applySet`); public FS ops wrap them in their own
  transaction. `WriteBatch` gains FS commands (write/mkdir/remove/
  rename/copy/link/symlink/setMetadata) and audit commands (begin
  run/call, finish call, end run). Staged streaming
  (`replaceFileStream`) and handle operations remain unbatchable
  (multi-transaction/stateful by design).
- **Attribution:** FS and KV commands carry an optional `callId`.
  When set, the command's `efs_event` rows record `call_id` (the
  previously-unused parameter), and one `efs_audit_change` summary per
  attributed event is written in the same transaction (domain/kind/
  subject/destination/inode only — never payloads; the call must exist
  when the command applies, else the batch fails `notFound` and rolls
  back). Standalone FS/KV ops are unattributed.
- In-batch audit begins may supply caller-chosen ids so later commands
  in the same batch can reference them; generated ids are
  unreferenceable within the batch (use standalone begin when the id
  must escape). Audit-only batches bump no revision.
- **Capabilities follow command kinds:** FS/KV commands require
  `mutate`, audit lifecycle commands require `audit`, an empty batch
  requires `read` (previously every non-empty batch required
  `mutate`).
- All new commands participate in the idempotency fingerprint
  (FS bytes hashed, not embedded).

## Consequences

- Gates: same-process/alias/cross-process (incl. abrupt kill) fencing
  tests on Windows (`ownership_test.dart`); audit terminal-idempotency,
  canary-redaction, portable-parity/clamp, timeline high-water, and
  dead-owner interruption tests (`audit_test.dart`); FS+KV+audit
  rollback and attribution tests (`batch_fs_audit_test.dart`).
- Snapshot work (Phase 8) can now rely on: fenced ownership, a real
  audit high-water (`efs_audit_order`), and batch semantics that
  already span FS+KV+audit.
