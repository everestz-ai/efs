# Examples

Runnable, self-checking examples against the public Dart API. Each
runs in a fresh temp directory, prints what it proves, and exits
non-zero if any check fails. Run from the repository root:

| Example | Demonstrates | Run |
|---|---|---|
| [`bare_fs_kv_audit.dart`](bare_fs_kv_audit.dart) | Bare-mode FS (handles pin inodes), KV CAS/TTL/binary namespaces, atomic FS+KV+audit `WriteBatch` with call attribution + idempotent receipts, redacted audit export, resumable watch, bare snapshot/restore-to-file, doctor | `dart run examples/bare_fs_kv_audit.dart` |
| [`managed_snapshots_cow.dart`](managed_snapshots_cow.dart) | Managed repository: catalog snapshots, COW `checkout` forks (inherited reads, touched-chunk materialization, truncate clipping), diff vs base, branch snapshot flattening, catalog restore + gc | `dart run examples/managed_snapshots_cow.dart` |
| [`export_import.dart`](export_import.dart) | Portable interchange: spec-0.4 export loss gating + loss inventory, `upstream-sdk-0.4` profile gating, validated import reconstruction with disposition report | `dart run examples/export_import.dart` |

The minimal getting-started snippet lives with the core package
(pub convention): [`packages/efs/example/quickstart.dart`](../packages/efs/example/quickstart.dart)
— `cd packages/efs && dart run example/quickstart.dart`.

For the CLI surface (`init`/`ls`/`kv`/`snapshot`/`fork`/`diff`/`gc`/
`export`/`import`/…), see the root README quickstart and
`packages/efs_cli/README.md`.
