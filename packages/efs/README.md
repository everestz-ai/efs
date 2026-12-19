# efs

An embeddable filesystem and persistent state store for AI agents —
a POSIX-inspired virtual filesystem, a KV store, and a tool-call
audit trail in **one portable SQLite file**, with atomic cross-service
transactions, snapshots/restore, workspace branching, and portable
interchange. Written in Dart over stock SQLite; framework-, model-,
and cloud-agnostic; usable offline.

## What is Efs?

AI agents need durable places to put files, remember state, and
record what they did — and those three things usually end up in
different systems (a host directory, a database, a log file) with no
way to commit them together or snapshot them consistently.

Efs puts them in one embedded workspace instead:

- **Files** live in a virtual filesystem inside the database. Paths
  are virtual, never host paths.
- **State** lives in a key-value store with TTL and compare-and-swap.
- **History** lives in a tool-call audit trail (runs and calls).
- A file write, a KV update, and the audit record describing them
  can commit **atomically, in one SQLite transaction** — readers
  never see one without the others.
- The whole workspace can be **snapshotted, restored, branched,
  diffed, exported, and imported** as managed artifacts.

A workspace is a single SQLite database file (plus, for managed
repositories, a small catalog and sealed snapshot/generation
artifacts). There is no server to run, no account, and no network
requirement: open the file, use the SDK, close it. That also makes a
workspace easy to copy, archive, test, and hand to another tool.

Efs is for embedding in agent runtimes, tool dispatchers, eval
harnesses, and other host processes that want transactional
file + state + audit semantics without operating a database service.

Efs is **not** a general-purpose client/server database, a host
filesystem replacement, an OS sandbox, or a native filesystem mount.
See [Limitations](#limitations) below.

| | |
|---|---|
| Engine | Dart + stock SQLite, direct SQL, no ORM |
| Storage | One SQLite workspace file (portable tables + managed `efs_*` extension tables, schema v2) |
| Platforms | Desktop Tier 1: Linux x64/arm64, macOS arm64/x64, Windows x64 |
| Runtime requirement | System SQLite 3.53.0+ (see below); Dart SDK `^3.14.0` |
| Dependencies | `ffi`, `crypto`, `path`, `meta` — each with a named use (see [Implementation](#implementation)) |
| License | Apache-2.0 |

Efs keeps the upstream filesystem table shapes as its portable
interchange format and adds stronger runtime contracts via
`efs_*` extension tables. It is not a clone.

## Install

```bash
dart pub add efs
```

Database commands load **SQLite 3.53.0 or newer** from the host system
library at runtime — the package does not bundle a SQLite binary:

- Windows: System32's `winsqlite3.dll`
- Linux: the system loader's `libsqlite3.so.0`
- macOS: the OS library, then Homebrew's SQLite at its standard prefix

Update the host library if Efs reports an older build.
Android/iOS/Web are out of scope and unsupported.

## Quickstart

```dart
import 'dart:convert';

import 'package:efs/efs.dart';

Future<void> main() async {
  final efs = await Efs.open('agent.db', const OpenOptions(create: true));
  final workspace = efs.workspace(
    WorkspaceGrant(
      workspaceId: efs.info.workspaceId,
      capabilities: const {Capability.admin},
    ),
  );

  // Virtual filesystem (paths are virtual, never host paths).
  await workspace.fs.mkdir('/notes');
  await workspace.fs.writeFile('/notes/todo.txt', utf8.encode('ship it\n'));
  final bytes = await workspace.fs.readFile('/notes/todo.txt');
  print(utf8.decode(bytes)); // ship it

  // KV store with TTL/CAS.
  await workspace.kv.set('agent/model', 'muse');
  final entry = await workspace.kv.get('agent/model');
  print(entry?.value); // muse

  await efs.close();
}
```

See `example/quickstart.dart` in the package for a runnable version.

### Atomic FS + KV + audit batches

Individual operations each commit in their own transaction. When a
step must appear all-or-nothing across services, use a `WriteBatch`:
preconditions are evaluated inside the applying transaction, then
commands run in order — any failure rolls back everything, including
the revision bump and the change events.

```dart
await workspace.commit(
  WriteBatch(
    commands: [
      FsWriteFileCommand('/notes/done.txt', utf8.encode('done\n')),
      KvSetCommand('agent/state', 'done'),
    ],
  ),
  // Optional request id: retries replay the recorded result instead
  // of re-executing; reusing the id with a different batch fails.
  requestId: 'req-42',
);
```

## Features

### Virtual filesystem

- POSIX-inspired tree of regular files, directories, hard links,
  and symlinks (dangling links are legal). Virtual paths are
  absolute, `/`-separated, UTF-8, case-sensitive, and bytewise;
  `\` is an ordinary virtual character, never a separator.
- `stat` follows a final symlink; `lstat`, `readLink`, `rename`, and
  `unlink` do not. Symlinks are resolved component-by-component
  inside the using transaction — never by lexically normalizing
  `link/../x` — and there is no host-path fallback, ever.
- File content is stored in fixed 4096-byte chunks (immutable per
  database). Large data streams in bounded windows (≤ 1 MiB);
  whole-file `readFile` is hard-capped; directory listings are
  keyset-paginated. Nothing loads a whole file or directory into
  memory by default.
- Open handles pin **inodes, not paths**: unlink removes the dentry
  immediately while open handles keep the inode alive, and
  rename/replacement never retargets an open handle. A generation
  change (restore) stales all handles.
- `writeFile` mutates the named inode in place (hard-link identity
  is preserved); staged `replaceFileStream` atomically swaps the
  dentry so existing handles keep the old inode. Also included:
  `mkdir` (with parents), bounded recursive copy/remove, rename,
  link/symlink creation, metadata updates, temp files/directories,
  ranged and pinned-snapshot streaming reads, and append-at-EOF
  chosen inside the writer transaction.

### KV store

- A default JSON namespace stored in the portable `kv_store` table,
  so it survives portable export; named namespaces add binary
  values and further JSON entries. A missing key is distinct from a
  stored JSON `null`.
- TTL with a single sampled time per operation, an explicit
  `sweepExpired`, and expired entries invisible to reads even before
  sweeping.
- Optimistic concurrency via `(epoch, revision)` version tokens:
  `compareAndSwap` writes only if the current version matches, and
  delete + recreate cannot satisfy an old token (ABA prevention).
- Keyset-paginated, prefix-filtered listing; bounded key/value sizes.

### Atomic batches

- `Workspace.commit(WriteBatch)` applies filesystem, KV, and audit
  commands in **one** `BEGIN IMMEDIATE` transaction, `efs_event`
  rows included.
- Preconditions (workspace revision, KV version) are checked inside
  that transaction; a mismatch fails the whole batch with
  `conflict` and rolls back every command.
- An optional `requestId` makes commit idempotent through a request
  receipt: a retry replays the recorded result, and reusing the id
  with a different fingerprint fails instead of double-applying.

### Tool-call audit trail

- Run/call lifecycle: begin a run before dispatch, begin calls
  inside it, finish each call and end the run exactly once. A second
  terminal transition is a `conflict`.
- Terminal statuses are `succeeded`, `failed`, `cancelled`, and
  `interrupted` — the last is recorded only after ownership recovery
  proves the former owner is gone; it never implies the external
  action did not run.
- On completion, succeeded/failed calls are projected into the
  portable `tool_calls` table in the same transaction (the
  insert-only shape other implementations read).
- Seek-paginated timeline over a common audit sequence, plus
  versioned NDJSON export.
- Redaction is a trusted-host policy (`OpenOptions.auditRedaction`)
  applied **before** persistence; it is never agent-controlled
  input. Batch commands can carry a `callId` so their change events
  are attributed to the audit call that caused them.

### Change feed

- `Workspace.watch` exposes the commit-ordered, resumable
  `(epoch, seq)` event stream written by every mutation, with
  optional domain filtering (filesystem, KV, audit). Delivery is
  at-least-once across reconnects — dedupe by cursor. Foreign or
  stale cursors fail with `resyncRequired` rather than silently
  skipping history.
- Per-namespace KV watch feeds provide the same resumable
  invalidation signal for KV subscribers.

### Snapshots, restore, and branching

- **Bare mode** (`Efs.open`): capture a sealed standalone artifact
  pinned at a revision + audit high-water boundary
  (`snapshots.createToFile`) and restore it to a new file
  (`restoreToFile`). Restore rebuilds filesystem/KV state but
  preserves audit history.
- **Managed repositories** (`Efs.openWorkspace`): a catalog database
  (`<repo>/catalog.db`) tracks workspaces, snapshots, generations,
  and the current head over `snapshots/` + `generations/` artifacts.
  Manage snapshot create/list/restore, checkout forks, `diff`, and
  `gc` through `workspace.snapshots`.
- Restore never overwrites an open database in place: it builds and
  verifies a **new generation**, flips the catalog head, and reopens
  — pre-restore handles and cursors go stale, by design.
- **Copy-on-write branching:** a checkout fork carries its metadata,
  KV, and audit eagerly plus inherited content ranges into the
  sealed base snapshot. Reads resolve local → base → zeros; writes
  materialize only the chunks they touch; truncation clips
  inheritance. Snapshot/export of a branch flattens to dense form.
- Snapshots are pinned-boundary online backups that are sealed and
  verified before they are published — a live database file is
  never copied as-is.

### Portability

- Export writes a **new** file in the portable interchange format
  (`fs_config`, `fs_inode`, `fs_dentry`, `fs_data`, `fs_symlink`,
  `kv_store`, `tool_calls`; root inode 1)
  with a loss inventory; lossy export requires explicit opt-in.
- Import is validated reconstruction into a fresh managed database:
  allowlisted schema only, source DDL is never executed, values are
  bound as parameters. Recognized sparse holes and legacy shapes are
  normalized (including rechunking); the upstream SDK audit dialect
  is accepted on import with pending rows skipped and reported.
  Corrupt, ambiguous, encrypted, or unknown-overlay inputs are
  rejected with actionable errors, and flattening an upstream
  overlay requires the actual base file — a recorded host path is
  not permission.
- Not yet qualified: upstream-SDK-dialect *export* (the dialect with
  pending rows and `status` updates) currently refuses, and overlay
  flattening on import is refused pending base-file qualification.

### Safety, integrity, and durability

- **Single-owner fencing.** One process owns a writable workspace
  generation, fenced by a reserved transaction on a separate
  `<db>.owner` control file. A second writable open — same process,
  alias path, or another process — fails `busy` instead of
  corrupting state. On acquiring ownership, a bounded startup sweep
  clears dead-owner stages, unpinned zero-link inodes, and
  interrupted pending audit records. Live `-wal`/`-shm` files are
  never deleted to "fix" a lock.
- **Capabilities.** A `WorkspaceGrant` carries `read`, `mutate`,
  `audit`, `snapshot`, or `admin` (which implies all). Grants scope
  SDK operations; IDs alone are never authorization. This is
  isolation between SDK callers, **not** an OS sandbox.
- **`doctor`** runs read-only verification — SQLite integrity plus
  semantic checks (tree shape, link counts, chunk density,
  accounting) in quick or deep mode. Findings are reported, never
  silently repaired.
- **Explicit durability.** Default is WAL with `synchronous=FULL`:
  a committed transaction survives power loss on qualified local
  filesystems. `DurabilityMode.relaxed` (WAL + `NORMAL`) is a named
  opt-in that may lose recent commits on power loss. A commit whose
  acknowledgement is lost is reported as `outcomeUnknown` — never
  assumed to have succeeded or failed, and never blindly replayed.
- **Typed errors** (`EfsException` with stable codes such as
  `notFound`, `conflict`, `busy`, `staleHandle`, `quotaExceeded`)
  that do not leak host paths, SQL, credentials, or payloads.

## Implementation

### Shape

```text
Trusted host / agent dispatcher ── issues a workspace capability ──┐
Dart SDK ────────────────┐                                          │
                         ├──► Workspace owner (one process) ────────┤
                         │        synchronous engines               ▼
                         │        FS + KV + audit transactions
                         └───────────────────┬──────────────────────┘
                                             ▼
                                   Managed SQLite + WAL
                                             │
                         online backup / export / restore
                                             ▼
                         Repository catalog + sealed artifacts
```

One canonical engine lives in the core package: filesystem, KV,
audit, snapshots, watch, and batches all share one connection and
one transaction discipline. Today the engines run synchronously on
the caller's isolate under the single-owner constraint (any number
of agents/isolates can be served by the owner process through the
public API); a writer-isolate actor is future work. Future adapters
(TypeScript worker, native mounts, Flutter plugin) go through the
public workspace API or the owner — never the database file
directly. Everything under `lib/src/` is internal; `lib/efs.dart`
is the only supported import surface.

### Storage model

Two layers share one file:

- **Portable format** — upstream table shapes exactly, with no
  extra constraints or triggers on these tables, so other
  implementations can read and write them in their own order.
  The engine and `doctor` verifier enforce the invariants instead.
- **Managed extensions (`efs_*`, schema v2)** — migration checksums,
  space/epoch identity, per-inode revisions, staging, KV metadata,
  audit ordering and run/call lifecycle, the `efs_event` change
  feed, idempotent request receipts, and COW branch descriptors.
  Schema v1 databases migrate transactionally to v2 on writable
  open; unknown revisions are never silently downgraded.

A managed repository adds a separate catalog database
(`efs_repo_*` tables) beside sealed snapshot and generation
artifacts. The live workspace database stays a portable single
file either way.

### Transaction and resolution rules

Every mutation entry point follows the same boundary:

```text
validate capability → BEGIN IMMEDIATE → resolve paths, check
quotas/revisions, apply FS/KV/audit changes + efs_event rows
→ COMMIT → reply / wake watch subscribers
```

- Path resolution happens **inside the using transaction**,
  component by component, with bounded symlink expansion — guards
  against `link/../x` tricks and against checking one path while
  mutating another.
- Content moves in ≤ 1 MiB windows; chunk writes are batched and
  range-scanned by `(ino, chunk_index)`. Quotas are validated
  before values are bound.
- Static SQL with bound parameters everywhere; there is no raw-SQL
  surface and no extension loading from untrusted input.
- Timestamps are UTC seconds + nanoseconds (matching the portable
  columns); inodes are never reused within a generation, and
  64-bit IDs/offsets are decimal strings at JSON boundaries.

### SQLite access

SQLite is reached through generated direct FFI bindings to the
**host system library** (3.53.0+, for the WAL-reset fix), not a
vendored copy — the loaded build is qualified at runtime, and
`tool/sqlite_probe.dart` in the package reports its version,
source ID, and compile options and exercises WAL + online backup.
Core dependencies are deliberately minimal: `ffi` (system SQLite
calls), `crypto` (SHA-256 digests for migration checksums and
snapshot/export integrity), `path` (host paths for the database
and repository locations only — never virtual-path resolution),
and `meta` (`@immutable` annotations for value-type equality
contracts).

### Bare vs. managed mode

| | Bare (`Efs.open`) | Managed (`Efs.openWorkspace`) |
|---|---|---|
| Layout | One `.db` file | Repository directory: catalog + sealed artifacts |
| Snapshots | To/from standalone files | Cataloged create/list/restore, checkout forks, `diff`, `gc` |
| Branching | — | Copy-on-write forks over sealed bases |
| Typical use | Embedded agent workspace, tests, tooling | Long-lived agent state with history and rollback |

In both modes the live workspace is the same engine and the same
single-file format.

## Limitations

- **Desktop only.** Linux x64/arm64, macOS arm64/x64, and Windows
  x64 are supported; Android/iOS/Web are unsupported, with no
  targets, binaries, or support claims.
- **A qualifying system SQLite (3.53.0+) must be installed** on the
  host; Efs loads it at runtime rather than bundling one.
- **No native mounts and no OS sandboxing.** Presenting a workspace
  as a host directory (FUSE/WinFsp/FSKit) and sandbox runtimes are
  separately qualified future work. Workspace capabilities scope
  SDK operations only and must not be read as containment of
  arbitrary code.
- **No TypeScript SDK yet.** The planned TypeScript surface is a
  long-lived compiled Dart worker speaking a framed local protocol,
  not a second filesystem implementation.
- **Fixture-gated interop.** Upstream-SDK-dialect export and upstream
  overlay flattening on import are refused until their fixtures are
  qualified against the pinned upstream SDKs.
- **Pre-1.0.** The package is at `0.1.2`; minor versions may break
  Dart APIs, while portable-format changes always ship migrations
  and fixtures.

## License

Apache-2.0 (see `LICENSE`). SQLite itself is public domain
(sqlite.org/copyright.html); wrapper licenses apply separately.
