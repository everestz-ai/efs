# efs_cli

Command-line interface for [Efs](https://pub.dev/packages/efs)
workspaces: a virtual filesystem, KV store, audit timeline,
snapshots, and spec-0.4 import/export over a single SQLite file.

Desktop only (Linux/macOS/Windows). Database commands load
**SQLite 3.53.0 or newer** from the host system library at runtime
(Windows: `winsqlite3.dll`; Linux: `libsqlite3.so.0`; macOS: the OS
library or Homebrew's). Update the host library if the CLI reports an
older build.

## Install

Activate from pub.dev:

```bash
dart pub global activate efs_cli
```

Or install a standalone single-file executable with the one-line
installers from the
[GitHub releases](https://github.com/everestz-ai/efs/releases)
(Windows PowerShell: `irm https://raw.githubusercontent.com/everestz-ai/efs/master/install.ps1 | iex`;
macOS/Linux: `curl -fsSL https://raw.githubusercontent.com/everestz-ai/efs/master/install.sh | sh`).

## Usage

```bash
efs --db agent.db init                 # create (refuses overwrite)
efs --db agent.db mkdir /notes
printf 'ship it\n' | efs --db agent.db write /notes/todo.txt
efs --db agent.db cat /notes/todo.txt
efs --db agent.db ls /
efs --json --db agent.db inspect       # machine-readable mode
efs --db agent.db kv set agent/model muse
efs --db agent.db kv get agent/model
efs --db agent.db timeline
efs --db agent.db doctor               # read-only verification
efs --db agent.db snapshot create --to backup.db
efs --db agent.db export --to portable.db
```

Managed repositories use `--workspace NAME --repo DIR` instead of
`--db` (the two selectors are mutually exclusive). `mount`/`unmount`
are planned stubs (exit 78) until the native-mount phase lands.

Exit codes: 0 ok · 64 usage · 65 data · 66 missing · 70 internal ·
73 create · 74 I/O · 75 busy · 77 permission · 78 unsupported ·
130 interrupt. `cat`/`write` stream raw bytes and refuse `--json`.

## Examples

The repository's
[`example/`](https://github.com/everestz-ai/efs/tree/master/example)
directory contains runnable, self-checking programs for bare
FS + KV + audit batches, managed snapshots and copy-on-write forks,
and portable export/import. The minimal SDK quickstart lives in
[`packages/efs/example/quickstart.dart`](https://github.com/everestz-ai/efs/blob/master/packages/efs/example/quickstart.dart).

## License

Apache-2.0 (see `LICENSE`).
