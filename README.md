# efs - embeddable filesystem

An embeddable filesystem and persistent state store for AI agents —
a POSIX-inspired virtual filesystem, KV store, and tool-call audit
trail in **one portable SQLite file**, with atomic cross-service
transactions, snapshots/restore, and workspace branching.
Written in Dart over stock SQLite; framework-, model-, and
cloud-agnostic; usable offline; **no Flutter required** for the core
SDK or CLI.

Efs preserves the upstream FS Specification v0.4 shapes as its portable
interchange profile (`spec-0.4`) and adds stronger, better-specified
runtime contracts via `efs_*` extension tables. It is not a clone.
See [`SPEC.md`](SPEC.md) (normative contract),
[`ARCHITECTURE.md`](ARCHITECTURE.md) (design),
[`docs/adr/`](docs/adr/README.md) (decisions), and
[`roadmap.md`](roadmap.md) (future work).

**Platforms:** desktop Tier 1 — Linux x64/arm64, macOS arm64/x64,
Windows x64. Android/iOS/Web are out of scope and unsupported.

## Install

Install the CLI with one line. No Dart, git, or admin rights are needed;
the installer downloads the prebuilt executable for your OS/architecture
from the GitHub Release, verifies its SHA-256 checksum, installs it
per-user, and puts it on your PATH. Open a **new terminal** afterwards,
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
`https://raw.githubusercontent.com/everestz-ai/efs/v0.1.0/install.ps1`),
or set `EFS_VERSION=v0.1.0` before running the unix installer. Re-running
an installer upgrades in place. Database commands load SQLite 3.53.0+ from
the host library (see below); the installers smoke-test this for you.

Uninstall: delete `%LOCALAPPDATA%\Programs\Efs` (Windows) or
`~/.local/bin/efs` (unix) and remove that folder's PATH entry (the
`# efs installer` block in your shell rc file on unix).

See [ADR-0006](docs/adr/0006-one-line-installer-releases.md) for the
distribution design. To build from source instead, continue below.

## Build the desktop CLI

From the repository root, run `dart pub get`, then
`dart compile exe packages/efs_cli/bin/efs.dart -o efs` (`-o efs.exe`
on Windows). Distribute the executable alone. Database commands load
SQLite **3.53.0 or newer** from the host: Windows uses System32's
`winsqlite3.dll`, Linux uses the system loader's `libsqlite3.so.0`, and
macOS tries the OS library and then SQLite installed by Homebrew at its
standard prefix. Update the host library if Efs reports an older build.
See [ADR-0005](docs/adr/0005-system-sqlite-ffi.md) for platform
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

## Status

The core SDK and CLI are implemented: virtual filesystem with handles
and bounded streaming, KV with TTL/CAS/namespaces, atomic FS+KV+audit
batches, resumable watch feed, audit lifecycle with redaction, bare and
managed snapshots/restore/fork/diff/gc, COW branching, and spec-0.4
export/import. Native mounts, the TypeScript SDK, and OS sandboxing
are future work — see [`roadmap.md`](roadmap.md). `mount`/`unmount`
currently exit 78 as planned stubs.

## Layout

```text
packages/efs/        core SDK — lib/efs.dart is the public API
packages/efs_cli/    efs CLI — bin/efs.dart trampoline, logic in lib/src/
benchmarks/          performance harness (gated claims only)
integration/         cross-implementation and fault-injection suites
docs/adr/            decision records
docs/formats/        on-disk format documentation
docs/security/       threat model
SPEC.md  ARCHITECTURE.md  roadmap.md  AGENTS.md
```

Later-phase packages (`efs_native`, `efs_flutter`, `sdk/typescript/`)
are created at their phase, not before.

## License

Apache-2.0 (see `LICENSE`). SQLite itself is public domain
(sqlite.org/copyright.html); wrapper licenses apply separately.
Upstream code/assets are not copied; fixtures will be generated
from pinned SDKs under `integration/fixtures/`.
