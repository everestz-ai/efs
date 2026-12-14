# Roadmap

Future work only. Shipped history (Phases 1–9) lives in `CHANGELOG.md`;
the normative contract is `SPEC.md`, the current design is
`ARCHITECTURE.md`, and decisions live in `docs/adr/`.

Platforms are **desktop-only throughout** (Linux x64/arm64, macOS
arm64/x64, Windows x64). No item below includes Android/iOS/Web work.

## Now — 0.1 hardening

- **Platform qualification:** system-SQLite runtime verification on macOS
  (arm64/x64) and Linux arm64 (see ADR-0005 for status); clean-machine
  single-file exe smoke tests per OS.
- **CI/release:** workflows added — desktop lanes for
  format/analyze/test, exe graph check
  (`packages/efs_cli/tool/verify_executable.dart`), tag-driven release
  builds, and one-line installers (ADR-0006). Pending: first GitHub run
  once the repo is public, plus per-OS installer verification against a
  published Release. FFIgen/Pigeon regeneration drift checks remain.
- **Open-source readiness:** scrub machine-local paths from benchmark
  artifacts, add `SECURITY.md` disclosure policy and contribution notes.
- **Performance follow-ups (measured, not assumed):** `tree_10k`
  recursive-listing regression and 100k-entry pagination cost; SDK-lane
  benchmarks (warm `stat` by depth, mixed readers/writer) to localize
  them. Numbers only via the `benchmarks/` harness.

## Next

- **TypeScript SDK + local service:** framed protocol over a long-lived
  compiled Dart worker (`docs/protocol/`), capability sessions, binary
  streaming, disconnect/retry semantics. Gate: protocol conformance and
  hostile-frame tests on supported Node LTS.
- **`upstream-sdk-0.4` export dialect:** fixture-qualified export matching
  upstream SDK audit dialect. Import already accepts it (pending rows
  skipped and reported); export currently refuses.
- **Overlay flattening on import** with the actual base file present
  (currently refused).
- **Live COW doctor completeness:** full chunk-density checks for
  inherited ranges without flattening first (flattened artifacts are
  already fully checked).

## Later

- **Native mounts (Phase 11):** Linux FUSE read-only → read/write,
  syscall-qualified (`pjdfstest` subset, targeted `xfstests`); Windows
  WinFsp as a separate feasibility (case collisions, delete-pending, ACL
  mapping, FLOSS-exception compliance); macOS FSKit evaluation first
  (macOS 15.4+, signed extension), macFUSE only as a user-installed
  alternative. Mounts are adapters, never core dependencies, and a mount
  is not a sandbox.
- **macOS Flutter plugin (optional):** Pigeon native interop (`useFfi`),
  macOS only, with platform-channel fallback — see ADR-0005's companion
  constraints in `ARCHITECTURE.md`.
- **Linux sandbox pilot (Phase 12):** reviewed namespace-based runtime,
  explicit policy, fail-closed; forbidden host access demonstrated on a
  dedicated runner before any claim.
- **Performance optimization pass:** statement reuse/batching, admission
  and checkpoint tuning — each change re-runs correctness gates and
  publishes durability-matched comparisons.
- **Production readiness:** import trust-boundary hardening, fuzz/stress
  and migration matrices, SBOM, signed/notarized releases, restore
  drills, support/upgrade policy. Each feature gated independently.

## Explicit non-goals (revisit only on a concrete consumer)

Android/iOS/Web targets; server/Postgres backends (workspace files must
stay portable SQLite); Drift/SQLite-async backends (only via the
benchmarkharness gate in `benchmarks/README.md` and only if the
single-file desktop CLI still ships — see ADR-0005); global dedup and
compression; multi-level COW; distributed sync; public native C ABI;
cross-platform arbitrary-code sandboxing claims.
