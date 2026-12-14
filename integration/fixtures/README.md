# Fixtures

Generated interop fixtures belong here, produced by pinned scripts
(upstream commit `0a014ebd4918615baff589ed17486e557e7c6a23`) — never
hand-edited binaries and never databases containing secrets/payloads
(AGENTS.md §14). `.gitignore` excludes `*.db` by default; fixture
databases are added deliberately with their generation script + hashes.

Planned fixture sets (Phases 1/6/8):

- Per-SDK (Go/Rust/TS/Python) spec-0.4 databases: audit dialects
  (completed vs `status`), sparse holes, overlay DBs, legacy timestamps.
- Old-schema managed databases for migration-detection tests.
- Rejected-input corpus: encrypted files, unknown overlay bases,
  corrupt/ambiguous encodings (import must refuse with diagnostics).
