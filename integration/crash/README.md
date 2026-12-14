# Crash / fault tests

Process-death and publication-boundary tests (see `ARCHITECTURE.md`
and `benchmarks/README.md`):

- Kill before/after commit, mid-stage-publish, mid-checkpoint, and at
  each artifact/catalog publish step → restart sees old-or-new only.
- Independent-process owner lock (same host paths/aliases, abrupt
  termination, Windows): landed with `<db>.owner` fencing; covered by
  `packages/efs/test/ownership_test.dart` (same-process, alias,
  read-only-exempt, cross-process kill, mid-stage kill sweep,
  dead-owner audit interruption).
- Disk-full, lock-timeout, and interrupted-I/O injection.
- Snapshot/restore under concurrent FS+KV+audit mutation (no mixed
  boundary), restore fencing, generation head-switch interruption.

Power-loss durability claims additionally need the §15/§16
sync-qualified tests on qualified local filesystems; process-kill
tests alone never justify them.
