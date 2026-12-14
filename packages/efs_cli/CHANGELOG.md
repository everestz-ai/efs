# Changelog

## Unreleased

- Snapshot group (Phase 8b/8c): `snapshot create|list|restore`,
  `fork`, `diff`, `gc [--dry-run]` (managed `--workspace/--repo`;
  bare `snapshot create --to FILE`), `export --to FILE [--lossy]`,
  `import SRC --to DEST`; managed `init`/`inspect` selection.
  Only `mount`/`unmount` remain planned stubs (Phase 11).
- CLI Phase 7 wiring: FS group (`ls`/`mkdir`/`cat`/`write`/`rm`/
/// `tree`/`stat`/`cp`/`mv`/`ln`/`readlink`), `timeline`, and
  read-only `doctor` (deep by
  default, `--quick` cheap tier; exit 74 on error findings) are
  implemented over the core engines, replacing their planned stubs
  (exit 78). `cat`/`write` stream raw bytes and refuse `--json`.
  Version const is now guarded against both pubspecs by test
  (plan §13 single-source versioning).
- Bare-mode databases are now single-owner fenced by the core: a
  second concurrent CLI invocation on a writable database fails
  `busy` (exit 75) instead of corrupting workspace state. Existing
  `init`/`inspect`/`kv` behavior is unchanged.
- Planned-stub notes corrected: core FS/audit engines have landed;
  the remaining stub commands are unwired CLI surface (Phase 7).

## 0.1.0

- Initial scaffold release: `CommandRunner`-based `efs` executable with
  `init`/`inspect` for bare-mode databases, `--json` envelopes with
  string-encoded counters, sysexits-style exit-code mapping, and
  phase-gated planned stubs for the remaining plan §8 commands.
