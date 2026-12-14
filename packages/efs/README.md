# efs

Embeddable filesystem and persistent agent state over SQLite:
POSIX-inspired virtual filesystem, KV store, and tool-call audit in one
portable file — with atomic cross-service transactions, snapshots, and
`spec-0.4` interchange. Desktop Tier 1 (Linux/macOS/Windows).

**Status:** bare-mode open/bootstrap with single-owner fencing
(`<db>.owner`) and a bounded startup sweep, the filesystem engine
(VFS operations, file handles, bounded streaming), KV/TTL/CAS,
atomic FS+KV+audit batches, the watch feed, the audit
lifecycle/timeline engine, read-only `Workspace.doctor`
verification, bare and managed snapshots (pinned-boundary capture,
restore, checkout forks, diff, gc), COW branching, and spec-0.4
export/import. See the repository root `README.md`, `SPEC.md`, and
`ARCHITECTURE.md`.

```dart
import 'package:efs/efs.dart';

final efs = await Efs.open('agent.db', const OpenOptions(create: true));
print(efs.info.workspaceId);
await efs.close();
```

Apache-2.0.
