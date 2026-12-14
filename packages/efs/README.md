# efs

Embeddable filesystem and persistent agent state over SQLite: a
POSIX-inspired virtual filesystem, a KV store, and a tool-call audit
trail in **one portable SQLite file**, with atomic cross-service
transactions, snapshots/restore, workspace branching, and `spec-0.4`
interchange. Written in Dart over stock SQLite; framework-, model-,
and cloud-agnostic; usable offline; **no Flutter required**.

Efs preserves the upstream FS Specification v0.4 shapes as its portable
interchange profile (`spec-0.4`) and adds stronger runtime contracts
via `efs_*` extension tables.

## Platforms

Desktop Tier 1: **Linux x64/arm64, macOS arm64/x64, Windows x64**.
Android/iOS/Web are out of scope and unsupported.

Database commands load **SQLite 3.53.0 or newer** from the host system
library at runtime (Windows: `winsqlite3.dll`; Linux: `libsqlite3.so.0`;
macOS: the OS library or Homebrew's). Update the host library if Efs
reports an older build.

## Install

```bash
dart pub add efs
```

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

## Features

- Virtual filesystem with file handles, hard/symbolic links, bounded
  streaming, and paginated listings — every mutation is one SQLite
  transaction including its change events.
- KV store with namespaces, TTL, CAS tokens, and idempotent atomic
  `WriteBatch` commits spanning FS + KV + audit.
- Tool-call audit lifecycle (runs/calls) with pre-persistence
  redaction, a resumable `(epoch, seq)` watch feed, and timeline export.
- Bare and managed snapshots (pinned-boundary capture, restore,
  checkout forks with copy-on-write branching, diff, gc), plus
  spec-0.4 export/import with validated reconstruction.
- Single-owner fencing: a second writable open fails `busy` instead of
  corrupting state. Read-only `doctor` verification for integrity.
- Explicit durability: WAL + `synchronous=FULL` by default; reduced
  modes are named opt-ins.

Native mounts and OS sandboxing are **not** included — workspace
capabilities scope SDK operations only. See the
[specification](https://github.com/everestz-ai/efs/blob/master/SPEC.md),
[architecture](https://github.com/everestz-ai/efs/blob/master/ARCHITECTURE.md),
and [roadmap](https://github.com/everestz-ai/efs/blob/master/roadmap.md)
in the repository.

## License

Apache-2.0 (see `LICENSE`). SQLite itself is public domain
(sqlite.org/copyright.html); wrapper licenses apply separately.
