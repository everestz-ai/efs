# efs_cli

Command-line interface for [Efs](../efs) workspaces.

**Status:** Implemented (Phases 7–8): `init` (no-overwrite; bare
`--db` or managed `--workspace/--repo`), `inspect`, the FS group
(`ls/mkdir/cat/write/rm/tree/stat/cp/mv/ln/readlink`), `kv`
(get/set/delete/list/cas), `timeline`, `doctor` (read-only, deep by
default), the snapshot group (`snapshot create|list|restore`, `fork`,
`diff`, `gc`; managed, plus bare `snapshot create --to FILE`),
`export --to FILE [--lossy]`, `import SRC --to DEST`, `--version`,
`--json` machine mode, pinned exit codes. Only `mount`/`unmount`
remain planned stubs (exit 78, Phase 11).
`cat`/`write` stream raw bytes and refuse `--json`; `write` publishes
via the engine's staged atomic replace.

```bash
dart run efs_cli:efs --db agent.db init
dart run efs_cli:efs --json --db agent.db inspect
```

Exit codes: 0 ok · 64 usage · 65 data · 66 missing · 70 internal ·
73 create · 74 I/O · 75 busy · 77 permission · 78 unsupported · 130 interrupt.

Apache-2.0.
