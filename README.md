# efs - embeddable filesystem

An embeddable filesystem and persistent state store for AI agents —
a POSIX-inspired virtual filesystem, KV store, and tool-call audit
trail in **one portable SQLite file**, with atomic cross-service
transactions, snapshots/restore, and workspace branching.
Written in Dart over stock SQLite; framework-, model-, and
cloud-agnostic; usable offline.

Efs keeps the upstream filesystem table shapes as its portable
interchange format and adds stronger runtime contracts via
`efs_*` extension tables. It is not a clone.
See [`ARCHITECTURE.md`](ARCHITECTURE.md) (design),
[`doc/adr/`](doc/adr/README.md) (decisions), and
[`roadmap.md`](roadmap.md) (future work).

**Platforms:** desktop Tier 1 — Linux x64/arm64, macOS arm64/x64,
Windows x64. Android/iOS/Web are out of scope and unsupported.

## What is Efs?

Agents need durable files, remembered state, and a trustworthy
record of what they did — usually spread across a host directory, a
database, and a log file, with no way to commit the three together
or snapshot them at one consistent point.

Efs embeds all three in a single workspace database:

- **Files** in a virtual filesystem (paths are virtual, never host
  paths), stored as fixed-size chunks.
- **State** in a KV store with TTL, namespaces, and
  compare-and-swap.
- **History** in a tool-call audit trail of runs and calls — plus a
  resumable change feed over every mutation.
- A file write, a KV update, and the audit record for them commit
  **atomically in one SQLite transaction**, events included.
- The workspace can be **snapshotted, restored, branched
  (copy-on-write), diffed, garbage-collected, exported, and
  imported** as managed artifacts.

There is no server to run and no network requirement: a workspace
is a portable SQLite file (managed repositories add a catalog and
sealed snapshot/generation artifacts beside it) that can be copied,
archived, tested, and handed to another tool. Use it from Dart via
the `efs` SDK package, or drive the same workspaces from the
standalone `efs` CLI.

It is for agent runtimes, tool dispatchers, eval harnesses, and
hosts that want transactional file + state + audit semantics
without operating a database service. It is **not** a
client/server database, a host-filesystem replacement, an OS
sandbox, or a native filesystem mount (see
[Status](#status) and [Limitations](#limitations)).

| | |
|---|---|
| Engine | Dart + stock SQLite, direct SQL, no ORM |
| Storage | One SQLite workspace file: portable tables + managed `efs_*` extensions (schema v2); managed repos add a separate catalog |
| Surfaces | Dart SDK (`packages/efs`, public API in `lib/efs.dart`) and standalone CLI (`packages/efs_cli`) |
| Platforms | Linux x64/arm64, macOS arm64/x64, Windows x64 |
| Runtime requirement | System SQLite 3.53.0+ loaded from the host library; Dart SDK `^3.14.0` to build |
| License | Apache-2.0 |

## Install

Install the CLI with one line. Open a **new terminal** afterwards,
then run `efs --version`.

Windows (PowerShell):

```powershell
irm https://raw.githubusercontent.com/everestz-ai/efs/master/install.ps1 | iex
```

macOS/Linux:

```bash
curl -fsSL https://raw.githubusercontent.com/everestz-ai/efs/master/install.sh | sh
```

Pin a specific version by using the tag URL (Windows:
`https://raw.githubusercontent.com/everestz-ai/efs/v0.1.2/install.ps1`),
or set `EFS_VERSION=v0.1.2` before running the unix installer. Re-running
an installer upgrades in place. Database commands load SQLite 3.53.0+ from
the host library (see below); the installers smoke-test this for you.

For the Dart SDK instead, add the package to your project
(`dart pub add efs`) and see
[`packages/efs/README.md`](packages/efs/README.md).

Uninstall: delete `%LOCALAPPDATA%\Programs\Efs` (Windows) or
`~/.local/bin/efs` (unix) and remove that folder's PATH entry (the
`# efs installer` block in your shell rc file on unix).

See [ADR-0006](doc/adr/0006-one-line-installer-releases.md) for the
distribution design. To build from source instead, continue below.

## Build the desktop CLI

From the repository root, run `dart pub get`, then
`dart compile exe packages/efs_cli/bin/efs.dart -o efs` (`-o efs.exe`
on Windows). Distribute the executable alone. Database commands load
SQLite **3.53.0 or newer** from the host: Windows uses System32's
`winsqlite3.dll`, Linux uses the system loader's `libsqlite3.so.0`, and
macOS tries the OS library and then SQLite installed by Homebrew at its
standard prefix. Update the host library if Efs reports an older build.
See [ADR-0005](doc/adr/0005-system-sqlite-ffi.md) for platform
qualification status.

To check the release dependency graph, compile, and smoke-test the
executable, run `dart run tool/verify_executable.dart` in `packages/efs_cli`
on a host with a qualifying SQLite library.

## Quickstart

```bash
dart pub get                        # workspace root: resolves all members
dart format --set-exit-if-changed .
dart analyze                        # per package: packages/efs, packages/efs_cli
dart test                           # per package
```

```bash
# CLI (from packages/efs_cli — `dart run efs` is ambiguous in-workspace)
dart run efs_cli:efs --db agent.db init        # creates; refuses overwrite (73)
dart run efs_cli:efs --json --db agent.db inspect
dart run efs_cli:efs --db agent.db ls /        # lists the virtual root
```

A workspace is selected with `--workspace` XOR `--db` (bare file vs.
managed repository); `--json`/NDJSON machine mode is available on
commands that support it, and exit codes follow the pinned sysexits
set. `cat`/`write` stream raw bytes (`--json` is refused there);
`doctor` exits 74 when it reports error findings.

```dart
import 'package:efs/efs.dart';

final efs = await Efs.open('agent.db', const OpenOptions(create: true));
final workspace = efs.workspace(
  WorkspaceGrant(
    workspaceId: efs.info.workspaceId,
    capabilities: {Capability.admin},
  ),
);
// workspace.fs, workspace.kv, workspace.audit, workspace.snapshots
await efs.close();
```

Diagnostics: `dart run tool/sqlite_probe.dart` (in `packages/efs`)
reports the loaded SQLite build (version, source id, compile options)
and exercises WAL mode and online backup.

## Examples

`example/main.dart` is the minimal quickstart. The `example/`
directory also contains runnable, self-checking end-to-end programs
for bare FS + KV + audit, managed snapshots and copy-on-write forks,
and portable export/import; see
[`example/README.md`](example/README.md) for the full list and run
commands.

## Features

- **Virtual filesystem.** POSIX-inspired regular files, directories,
  hard links, and symlinks (dangling links legal). Virtual paths are
  absolute, `/`-separated, UTF-8, case-sensitive, and bytewise —
  `\` is an ordinary character, never a separator, and host paths
  are never accepted. Content lives in immutable 4096-byte chunks;
  large files stream in bounded ≤ 1 MiB windows, `readFile` is
  hard-capped, and listings are keyset-paginated. Handles pin
  inodes, not paths: unlink is immediate while open handles keep
  the inode alive, and rename/replacement never retargets them.
- **KV store.** Default JSON namespace in the portable `kv_store`
  table (survives export) plus named JSON/binary namespaces; TTL
  with explicit sweep, expired entries invisible to reads, and
  `(epoch, revision)` CAS tokens that delete + recreate cannot
  satisfy. A missing key is distinct from a stored JSON `null`.
- **Atomic batches.** `WriteBatch` commits FS + KV + audit commands
  in one `BEGIN IMMEDIATE` transaction including its `efs_event`
  rows. Preconditions (revision, KV version) are evaluated inside
  the transaction; any failure rolls back everything. An optional
  request id makes commit idempotent via a request receipt.
- **Audit trail.** Run/call lifecycle with exactly-once terminal
  records (`succeeded`/`failed`/`cancelled`/`interrupted`),
  projection into portable `tool_calls` on completion,
  seek-paginated timeline and NDJSON export, per-command `callId`
  attribution, and trusted-host redaction applied before
  persistence. A resumable `(epoch, seq)` watch feed covers FS, KV,
  and audit changes.
- **Snapshots and branching.** Bare-mode sealed artifacts
  (`createToFile`/`restoreToFile`) and managed repositories
  (`Efs.openWorkspace`: catalog + `snapshots/`/`generations/`)
  with create/list/restore, checkout forks, `diff`, and `gc`.
  Restore builds a new generation, flips the catalog head, and
  preserves audit history — it never overwrites an open database.
  Forks are copy-on-write over a sealed base (reads resolve
  local → base → zeros; writes materialize touched chunks only)
  and flatten at snapshot/export.
- **Portability.** Portable export writes a new portable file
  with a loss inventory (lossy export is an explicit opt-in);
  import is validated reconstruction into a fresh managed database
  — allowlisted schema only, source DDL never executed. The
  upstream SDK audit dialect is accepted on import (pending rows
  skipped and reported); its export, and flattening upstream
  overlays without the actual base file, are fixture-gated refusals
  for now.
- **Safety and durability.** Single-owner fencing via a reserved
  transaction on a separate `<db>.owner` control file — a second
  writable open fails `busy` instead of corrupting state — plus a
  bounded startup sweep of dead-owner residue. Capabilities
  (`read`/`mutate`/`audit`/`snapshot`/`admin`) scope SDK
  operations; they are not an OS sandbox. Read-only `doctor`
  verification (integrity + tree/link/chunk/accounting checks)
  reports findings without repairing. Default durability is WAL +
  `synchronous=FULL`; reduced modes are named opt-ins, and an
  unacknowledged commit is `outcomeUnknown`, never blindly replayed.

### CLI surface

Filesystem (`ls`, `mkdir`, `cat`, `write`, `rm`, `tree`, `stat`,
`cp`, `mv`, `ln`, `readlink`), `kv get|set|delete|list|cas`,
`timeline`, `inspect`, `doctor`, the `snapshot` group, `fork`,
`diff`, `export`, `import`, and `gc` — over either a bare `--db`
file or a managed `--workspace`/`--repo` repository.
`mount`/`unmount` are registered planned stubs (exit 78).

## Implementation

### Shape

```text
Trusted host / agent dispatcher ── issues a workspace capability ──┐
Dart SDK ────────────────┐                                          │
CLI ─────────────────────┼──► Workspace owner (one process) ────────┤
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

One canonical engine in `packages/efs` serves both surfaces:
filesystem, KV, audit, snapshots, watch, and batches share one
connection and one transaction discipline, and the CLI goes through
the same public workspace API — it never opens a database file
behind the engine's back. Today the engines run synchronously on
the caller's isolate under the single-owner constraint; a
writer-isolate actor is future work. Future adapters (TypeScript
worker, native mounts, macOS Flutter plugin) likewise go through
the public API/owner, never the file directly.

Commit boundary: validate capability → `BEGIN IMMEDIATE` → resolve
paths component-by-component **in the using transaction**, check
quotas/revisions, apply changes + `efs_event` rows → `COMMIT` →
reply/wake subscribers. Readers never see mixed content+metadata
commits. There is no host-path fallback from virtual paths, ever.

### Storage model

Two layers in one file (schema v2):

- **Portable format**: `fs_config` (immutable `chunk_size`,
  default 4096), `fs_inode` (root ino 1,
  mode `040755`), `fs_dentry`, `fs_data`, `fs_symlink`, `kv_store`,
  `tool_calls` — exact upstream shapes, no extra
  constraints/triggers, so other implementations can read/write
  them in their own order. The engine and verifier enforce
  invariants (rooted acyclic tree, link counts, dense contiguous
  chunks, completed audit rows).
- **Managed (`efs_*`)**: migration checksums, space/epoch identity,
  inode revisions and staging, KV metadata, audit ordering and
  run/call lifecycle, the change feed, request receipts, and COW
  branch descriptors (`efs_branch`/`efs_content_ref`). Databases
  migrate v1 → v2 transactionally on writable open; unknown
  revisions are never silently downgraded.
- **Repositories**: a separate catalog database (`<repo>/catalog.db`,
  `efs_repo_*` tables) tracks workspaces, snapshots, generations,
  and the head, over sealed artifacts in `snapshots/` +
  `generations/`.

Snapshots pin a revision + audit high-water boundary *before*
copying via SQLite's online backup, then are sealed, verified, and
published. Exports are explicit projections into new files with a
loss report; imports are validated reconstructions — never a copy
of a live file, never executed source DDL.

### SQLite access and dependencies

SQLite is reached through generated direct FFI bindings to the
**host system library** (3.53.0+, for the WAL-reset fix) — no
vendored binary, and the loaded build can be inspected with the
probe above. That is what lets a single compiled CLI executable be
distributed alone. Core dependencies are minimal and each has a
named use: `ffi` (system SQLite calls), `crypto` (SHA-256 digests
for migration checksums and snapshot/export integrity), `path`
(host paths only, never virtual-path resolution), and `meta`
(`@immutable` annotations for value-type equality contracts). The
CLI adds `args` and `path`. See [ADR-0005](doc/adr/0005-system-sqlite-ffi.md)
for platform qualification status.

### Non-negotiables

Atomicity by transaction · resolve-in-the-using-transaction ·
bounded everything (windows, cursors, queues, quotas) · handles
pin inodes · sealed-then-published snapshots · explicit durability
· no host-path fallback. Violating one takes an ADR, not a silent
edit — see `AGENTS.md` §4 and `ARCHITECTURE.md`.

## Status

The core SDK and CLI are implemented: virtual filesystem with handles
and bounded streaming, KV with TTL/CAS/namespaces, atomic FS+KV+audit
batches, resumable watch feed, audit lifecycle with redaction, bare and
managed snapshots/restore/fork/diff/gc, COW branching, and portable
export/import. Native mounts, the TypeScript SDK, and OS sandboxing
are future work — see [`roadmap.md`](roadmap.md). `mount`/`unmount`
currently exit 78 as planned stubs.

## Limitations

- **Desktop only.** Linux x64/arm64, macOS arm64/x64, Windows x64;
  Android/iOS/Web are unsupported — no targets, binaries, or claims.
- **Host SQLite 3.53.0+ required** at runtime (loaded, not bundled).
- **No mounts, no sandbox.** FUSE/WinFsp/FSKit presentation and OS
  sandboxing are separately qualified future adapters; workspace
  capabilities scope SDK operations only.
- **Fixture-gated interop.** Upstream-SDK-dialect export and overlay
  flattening on import refuse until qualified against pinned
  upstream SDK fixtures.
- **Pre-1.0 (0.1.2).** Minor versions may break Dart APIs;
  portable-format changes always ship migrations and fixtures.
  Performance claims are made only through the gated
  `benchmark/` harness, never assumed.

## Layout

```text
packages/efs/        core SDK — lib/efs.dart is the public API
packages/efs_cli/    efs CLI — bin/efs.dart trampoline, logic in lib/src/
benchmark/           performance harness (gated claims only)
integration/         cross-implementation and fault-injection suites
example/             minimal quickstart + self-checking examples
doc/adr/             decision records
doc/formats/         on-disk format documentation
doc/protocol/        future TypeScript worker protocol
doc/security/        threat model
ARCHITECTURE.md  roadmap.md  AGENTS.md
```

Inside the core package: `src/fs/` (paths + FS engine with handles
and streaming), `src/db/` (schema/bootstrap, owner fencing,
system-SQLite FFI, verification), `src/kv/`, `src/audit/`,
`src/snapshot/` (bare + managed snapshots, catalog, COW,
export/import), and `src/workspace/` (`Efs`/`Workspace`, grants,
batches, watch). Everything under `lib/src/` is internal.

Later-phase packages (`efs_native`, `efs_flutter`, `sdk/typescript/`)
are created at their phase, not before.

## License

Apache-2.0 (see `LICENSE`). SQLite itself is public domain
(sqlite.org/copyright.html); wrapper licenses apply separately.
Upstream code/assets are not copied; fixtures will be generated
from pinned SDKs under `integration/fixtures/`.
