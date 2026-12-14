# Mount tests (Phase 11 — not yet active)

Native mount adapters are Phase 11 and separately gated per platform
(Linux FUSE → macOS FSKit evaluation → Windows WinFsp evaluation).
No mount tests run until an adapter is qualified; `efs mount` exits 78
until then. Environment-unavailable results are reported as such,
never as passes (AGENTS.md §11).

Planned gates per adapter: stable inode IDs, directory cookies, short
I/O, rename/unlink with open handles, fsync/flush, locks, permission
mapping, cache invalidation, teardown, errno mapping; `pjdfstest`
subset + native suites on the qualified platform only.
