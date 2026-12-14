# Security model

## Trust boundaries

**Trusted:** the host process, the capability issuer, the workspace
owner, the patched SQLite library, and repository directory
permissions.

**Untrusted:** agent-controlled virtual paths and data, IPC payloads,
imported files, tool results, and arbitrary native programs — unless
they run inside an enforced OS sandbox (not provided; see below).

Direct write access to a workspace or catalog database file is
**outside** SDK capability enforcement: anyone who can write the file
can write the data. Host directory permissions are part of the
boundary — WAL files, temps, and backups must stay workspace-private.

## Controls

| Threat | Control |
|---|---|
| Traversal / symlink escape | One virtual-path resolver used by every API; no host-path fallback, ever. Resolution, authorization, and mutation happen in the same transaction. Host import/export is a separate trusted operation with explicit symlink/name policy. |
| Cross-agent access | Opaque per-workspace capability grants (read/mutate/audit/snapshot/admin). IDs are identifiers, never authorization. Handles, cursors, and sessions bind to grant + epoch. No subtree grants. |
| Hostile imports / SQL injection | Static SQL with bound parameters only; allowlisted schema inspection on import (source DDL never executed); defensive SQLite settings where supported. |
| Resource exhaustion | Bounded everything: payload windows, stream/handle/cursor caps, quotas, deadlines. Logical-byte quotas are accounting, separate from physical stage/publication reservations. |
| Sensitive records / at-rest | Trusted redaction policy applied **before** persistence and logging (audit rows, exports, diagnostics). OS disk encryption first; encrypted managed files are not plain SQLite interchange. |
| Untrusted executables / mount clients | A mount or COW workspace does **not** constrain host syscalls. Running untrusted code requires a separately qualified OS sandbox (planned Linux pilot — see `roadmap.md`); fail closed if a policy cannot be applied. |

## Non-claims

- **Isolation ≠ sandbox.** Workspace capabilities scope SDK
  operations; they do not contain arbitrary code. Never claim OS
  sandboxing from a VFS/mount/COW layer.
- **Audit rows are editable SQLite records** — tamper-evident by
  process, not tamper-proof. Redaction runs before persistence, so
  secrets configured for redaction never reach disk, but anyone with
  file write access can edit history.
- **No at-rest encryption by default.** Rely on OS disk encryption and
  directory permissions until/unless an encrypted build is separately
  qualified.

Per-feature security gates (import trust boundary, fuzzing,
canary-secret redaction tests) land with their features; see
AGENTS.md §11–§12 for the verification bar.
