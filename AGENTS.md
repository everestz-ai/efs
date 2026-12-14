# AGENTS.md — Guide for AI Agents Working on efs (Dart)

> Read this file before making any change. For the full design, read
> [`SPEC.md`](./SPEC.md) (normative contract),
> [`ARCHITECTURE.md`](./ARCHITECTURE.md) (current design), and
> [`docs/adr/`](./docs/adr/README.md) (decisions). Future work lives in
> [`roadmap.md`](./roadmap.md). This file is the operational summary.

---

## 1. Project mission

Build a **production-quality, open-source, embeddable filesystem + persistent
state infrastructure for AI agents**, written primarily in **Dart**, backed
by **SQLite**, framework-agnostic, model-agnostic, cloud-agnostic, usable
offline, and **not requiring Flutter** for the core SDK or CLI.

It provides: a POSIX-inspired virtual filesystem, persistent agent state
(KV), tool-call auditing / execution history, atomic state changes,
snapshots + restore, workspace branching with copy-on-write, portable
single-file databases, crash recovery, change notifications, and optional
native filesystem mounting.

**It is not a clone of the upstream project.** It aims for wire/format compatibility
with the upstream FS Specification v0.4 where practical, with a
stronger, better-specified runtime contract. See §5 (Compatibility).

Reference (audit pinned at `0a014ebd4918615baff589ed17486e557e7c6a23`):

- Upstream repository
- `SPEC.md` (upstream FS Specification v0.4)
- `MANUAL.md` (upstream manual)
- https://pub.dev/packages/sqlite3 · https://pub.dev/packages/sqlite_async
- https://www.sqlite.org/
- Flutter Stable Native Interop: https://flutter.dev/blog/stable-native-interop

---

## 2. Current state of this repository

- **Core implemented** (ADR-0001 scaffold 2026-12-14; ADR-0002
  fencing/audit/batch; ADR-0003 managed repositories/export/import;
  ADR-0004 COW): pub-workspace monorepo with `packages/efs` (core:
  public API, spec-0.4 + `efs_*` schema v2 bootstrap/detection +
  v1→v2 migration, bare-mode `Efs.open`, managed repositories via
  `Efs.openWorkspace`, single-owner fencing via `<db>.owner` +
  bounded startup sweep, FS engine with handles/streaming and COW
  inherited-chunk resolution, KV/TTL/CAS, atomic FS+KV+audit batches
  with call attribution, watch, audit lifecycle/timeline/export,
  bare + managed snapshots/restore/checkout/diff/gc, spec-0.4
  export/import) and `packages/efs_cli` (full CLI surface incl.
  snapshot group; only `mount`/`unmount` remain planned stubs
  exiting 78). Writable opens are fenced: a second writer fails
  `busy` (covers same-process, alias, and cross-process cases).
- Dependencies are trimmed to named uses: core = `ffi`,
  `crypto`, `path`; CLI = `args`, `path`, `efs`. SDK floor is Dart
  **3.14** (min + current stable in CI).
- Target structure is the monorepo layout in `ARCHITECTURE.md`. Migrate
  toward it incrementally; don't prematurely split packages or create later-phase dirs
  (`efs_native`, `sdk/typescript`, `native/`) before their phase.
- **Platform scope is desktop-only (Tier 1): Linux x64/arm64, macOS
  arm64/x64, Windows x64** for the core SDK + CLI. Android/iOS/Web are
  **out of scope / unsupported**: no CI lanes, packaging, binaries, Pigeon
  targets, or support claims. Revisit only on a concrete mobile consumer
  (see `ARCHITECTURE.md`).

---

## 3. How to work in this repo (agent workflow)

1. **Read the relevant doc for your task first** (formats and invariants
   in `SPEC.md`/`docs/formats/`, design in `ARCHITECTURE.md`, decisions
   in `docs/adr/`, future work in `roadmap.md`). If your change
   contradicts SPEC/ARCHITECTURE, update the spec/architecture/ADR in
   the same change — don't silently diverge.
2. **Work in roadmap order** (`roadmap.md`). Don't start mounts,
   sandboxing, or other later items before their dependencies land.
3. **Small, verifiable changes.** Every change ships with tests. Run checks
   before claiming done (§11). Never claim a test/platform passes without running it.
4. **Verify package/platform APIs against primary docs** (pub.dev pages,
   API docs, sqlite.org) — never invent APIs or claim support unverified.
   Context7 may be quota-limited; fall back to primary sources and say so.
5. **Keep changes scoped.** Don't refactor unrelated code, rename public APIs
   casually, or add dependencies without justification (§7).
6. **Update docs with behavior:** SPEC/architecture/ADR note for decisions, `CHANGELOG.md`
   for user-visible changes, README/SPEC sections when they become true.
   Don't document unimplemented features as if they exist — mark
   `unsupported`/`planned` explicitly (e.g. CLI `mount` until qualified).

---

## 4. Architecture invariants (non-negotiable)

These are recorded in the ADRs under `docs/adr/`. Violating one needs an ADR update, not a silent edit.

1. **One canonical engine.** Dart + stock SQLite + direct SQL. No ORM. FS,
   KV, audit, snapshots share transactions inside one core package.
2. **Single owner per workspace.** One managed owner process owns a
   workspace DB generation; it may serve many isolates/agents/clients.
   No concurrent raw writers; no second writable engine on the same DB.
   Ownership is fenced via a separate owner-control SQLite file (reserved
   txn held for owner lifetime), never by deleting `-wal`/`-shm` files.
3. **Atomicity by transaction.** Every mutation entry point (create, write,
   rename, unlink, KV write, audit terminal,…) runs as **one** SQLite
   transaction including its `efs_event` rows. Readers never see mixed
   content+metadata commits. Multi-step path ops without a txn are bugs.
4. **Resolve in the using transaction.** Path resolution, permission/quota/
   revision checks, and the mutation happen under the same write txn.
   Symlinks resolved component-by-component *before* interpreting later
   components (never lexical-normalize `link/../x`). No host-path fallback,
   ever — virtual paths only; host import/export is a separate trusted op.
5. **Bounded everything.** No whole-file/whole-directory loads into memory
   or isolate messages. Bounded buffers/windows (≤1 MiB payloads), cursors,
   queues, handles, WAL growth, snapshot time/space. Streaming is default
   for large data; `readFile` is size-capped.
6. **Handles pin inodes, not paths.** Unlink removes dentry immediately;
   zero-link inode lives while handles/stages pin it. Rename/replacement
   don't retarget open handles. Generation change stales all handles.
7. **Snapshots are full page backups, sealed, then published.** Never
   `cp` a live DB file. Pin a read boundary (revision + audit high-water)
   *before* copying. Restore builds a **new generation** and flips the
   catalog head — never overwrite an open DB in place. Restore rolls back
   FS/KV but **preserves audit history**; exact historical checkout is a
   separate operation.
8. **Exports are explicit projections.** `spec-0.4` (portable) and
   `upstream-sdk-0.4` (audit dialect, once qualified) are generated new
   files with a loss report. Managed files are never directly opened for
   writing by foreign SDKs.
9. **Durability is explicit.** Default WAL + `synchronous=FULL`. Reduced
   durability modes must be named, opted into, and never marketed as
   power-loss-safe without the §15/§16 tests. Unacknowledged commit =
   `outcomeUnknown`, never assumed success/failure.
10. **Isolation ≠ sandbox.** Workspace capabilities scope SDK operations;
    they do **not** contain arbitrary code. Never claim OS sandboxing from
    a VFS/mount/COW layer. Sandbox/mount/encryption are separate,
    separately-qualified features (§10).

---

## 5. Compatibility rules (upstream FS v0.4)

- **Portable profile = upstream shapes exactly:** `fs_config`, `fs_inode`,
  `fs_dentry`, `fs_data`, `fs_symlink`, `kv_store`, `tool_calls`
  (exact DDL in `packages/efs/lib/src/db/schema.dart`). Root inode = 1 (`040755`, no dentry).
  `chunk_size` immutable per DB (default `4096`, decimal text); emit
  `schema_version=0.4`. Optional `fs_whiteout`/`fs_origin` recognized.
- **No extra constraints/triggers on portable tables** — they can break
  other implementations' write order. Engine + verifier enforce invariants:
  valid refs, rooted acyclic tree, correct `nlink`, valid nsec fractions,
  dense contiguous chunks ending at exact logical size, no dir content,
  valid JSON, completed audit rows (result XOR error, duration ≥ 0).
- **Audit dialect trap:** spec requires completed insert-only `tool_calls`;
  upstream Rust/TS/Python SDKs write pending rows + `status` updates; Go
  follows the spec. Keep execution lifecycle in `efs_*` extension tables;
  project into `tool_calls` on completion. Export the SDK dialect only as
  the named, fixture-qualified `upstream-sdk-0.4` profile.
- **Import = validated reconstruction** into a fresh managed DB: allowlisted
  schema only, **never execute source DDL**, bind values only. Normalize
  recognized sparse holes/legacy timestamps; reject ambiguous/corrupt/
  encrypted/unknown-overlay inputs with actionable errors. Flattening an
  upstream overlay requires the actual base file — a recorded host path is
  not permission.
- **Migrations:** detect before writing; small forward migrations
  transactional w/ version+checksum (`efs_migration`); large/incompatible
  → rebuild into new generation + head switch, keep old generation until
  recovery resolves. Never reuse ino within a live generation.
- DTOs/IDs: 64-bit IDs/offsets/counters are decimal **strings** in JSON
  interfaces. Virtual paths are absolute UTF-8, `/`-separated, case-sensitive,
  bytewise; `\` is an ordinary virtual character.

---

## 6. Repository layout (target) & boundaries

```text
efs/                                  # this repo (packages/efs + packages/efs_cli exist)
  packages/
    efs/                              # core SDK — start here
      lib/efs.dart                    # public API only
      lib/src/{db,fs,kv,audit,snapshot,workspace,diagnostics}/
      test/
    efs_cli/                          # bin/efs.dart thin trampoline; logic in lib/src/
    efs_native/                       # Phase 11 only — mount shims
    efs_flutter/                      # Phase 11 only — Pigeon plugin (optional, macOS only)
      pigeons/messages.dart
      macos/
  sdk/typescript/                     # Phase 10 only
  native/{linux,macos,windows}/       # Phase 11+ only (desktop mounts)
  benchmarks/  integration_tests/{fixtures,interop,crash,mount}/
  examples/  docs/{adr,protocol,formats,security}/
  SPEC.md  ARCHITECTURE.md  README.md
  roadmap.md                                       # future work
  AGENTS.md                                          # this file
```

Boundary rules:

- Public API in `lib/efs.dart` (and package barrels). Everything under
  `lib/src/` is **internal** — CLI/adapters/tests must not import private
  chunk queries or reach into other packages' `src/`.
- FS/KV/audit/snapshot modules cooperate **inside** the core package (shared
  txns). CLI, TypeScript worker, mount helpers, Flutter plugin all go
  through the public workspace API / owner — never open the DB directly.
- Don't create `efs_native`, `sdk/typescript`, or native dirs until
  their phase. Don't split the core into micro-packages prematurely.
- Generated code (Pigeon for macOS, FFIgen, freezed if adopted) is committed;
  CI regenerates and diff-checks for drift where set up.

---

## 7. Tech stack & dependency policy

**Core:** Dart, stock system SQLite (FFIgen bindings, native online
backup, ADR-0005), direct SQL, `dart:isolate` workers (writer + ≤2
readers/workspace default, lazy), `crypto` (SHA-256 digests).

Current `pubspec.yaml` candidates (verify on pub.dev before relying):
`sqlite3 ^3.9.3` (dev-only fixture reader) · `sqlite_async ^0.14.8` (benchmark candidate,
**not** adopted — benchmark gate in `benchmarks/README.md`) · `pigeon ^30.0.4` (Phase 11
macOS Flutter plugin only) · `args`, `path`, `crypto`, `collection`, `meta`,
`cli_util` (scaffold/CLI utils — keep only if used).

Policy:

- **Prefer no dependency.** `async`, `collection`, `meta`, `logging`,
  `path_provider`, `uuid`, `watcher`, `glob`, `yaml`, `file`, `mason_logger`,
  `freezed*` from the scaffold: adopt individually only with a named use.
  Remove unused scaffold deps rather than carrying them.
- `sqlite_async` vs hand-rolled actor: **default is the direct SQLite
  actor** (plan ADR-002). Switch only via the measured §15 gate; one
  production backend only.
- Dev-only: `test`, `benchmark_harness`, `ffigen` (SQLite and native bindings),
  `lints`/`very_good_analysis` (pick one analysis policy, see §8).
- New dependency = justify in PR/commit (why, license, platform support,
  maintenance). Check license on pub.dev; Apache-2.0 is this project's
  license — flag copyleft/GPL native deps (libfuse split LGPL/GPL, WinFsp
  GPLv3 exception, macFUSE) before adopting for distribution.
- SQLite engine: qualify the **actually loaded** system build (source ID +
  compile options). Require SQLite ≥3.53.0 with the WAL-reset fix. Verify
  each desktop target separately (ADR-0005).

---

## 8. Dart coding conventions

- Format with `dart format`; analyze clean (`dart analyze`). Follow
  `analysis_options.yaml` (currently `lints/recommended`; `very_good_analysis`
  is in dev deps — adopt deliberately, don't half-enable).
- **Strong typing, null safety, async-first public API** (`Future<…>`,
  `Stream<…>`). No `dynamic` leakage in public types; SQLite row values
  convert at the DB boundary only.
- Immutability where practical: public models (`FileStat`, config, errors)
  are value types; internal records stay private. Prefer `final`, records/
  sealed types for variants (error codes, consistency modes).
- Errors: throw typed `EfsException` with stable codes (`notFound`,
  `alreadyExists`, `invalidPath`, `symlinkLoop`, `quotaExceeded`, `conflict`,
  `busy`, `staleHandle`, `staleRead`, `resyncRequired`, `outcomeUnknown`,
  `unsupportedFormat`, `corrupt`, `ioError`, …). Never leak host paths, raw
  SQL, credentials, or payloads in errors/logs by default.
- Concurrency: SQLite handles/statements live on their owning isolate.
  Messages = whole operations/batches, not per-SQL chatter. Bounded
  mailboxes/credits. Use `TransferableTypedData` for bounded binary slabs
  where it helps. No custom lock primitives — use SQLite/Dart mechanisms.
- **CLI:** thin `bin/*.dart` trampolines; logic in `lib/src/`. Use
  `CommandRunner<int>`, set `exitCode`, never `exit()` in normal flow.
  Data → stdout, diagnostics → stderr; usage errors → stderr + exit 64.
  Respect `NO_COLOR`/terminal detection. Resolve Dart subprocess exe via
  `cli_util`, never `Platform.resolvedExecutable` in AOT binaries.
- Logging: structured, via typed diagnostics callback in core (optional
  `logging` integration in CLI). Redact **before** persistence/logging.
  No `print` in library code.
- Comments: concise, explain *why* (invariants, txn boundaries), not narrate code.
  SPDX/license headers on new source files per project policy.

---

## 9. Database & filesystem implementation rules

- Static SQL + bound parameters everywhere. Allowlist query shapes; no raw
  SQL surface, no `ATTACH`, no extension loading from untrusted input.
- `BEGIN IMMEDIATE` for writes. Retry lock acquisition only at safe
  boundaries within the request deadline — **never blind-replay** a request
  that may have committed. Check cancellation between bounded steps.
- Prepared-statement cache per connection (bounded). Range-scan chunks by
  `(ino, chunk_index)`. Batch full-chunk writes; avoid read-modify-write on
  aligned chunks. Incremental BLOB API only if benchmarked (§15).
- WAL: normal auto-checkpoint first; measure tail latency before tuning.
  Recovery = let SQLite replay journal. **Never delete live `-wal`/`-shm`.**
  `VACUUM`/compaction is explicit, budgeted, new-file based.
- Resolver: component-at-a-time in the using txn; bound expansions/depth/
  bytes; `..` above root fails; trailing slash ⇒ directory; `stat` follows
  final link, `lstat`/`readLink`/rename/unlink don't. Dangling links legal.
- Writes: `writeFile` mutates inode in place (hardlink identity preserved);
  staged `replaceFileStream` swaps the named dentry atomically (handles keep
  old inode). Append chooses EOF inside the writer txn. Tree copy/delete
  bounded + staged; never recurse symlinks by default.
- Quotas: logical bytes per workspace (reachable files once per inode;
  separate stage/audit/KV/snapshot reservations). Validate arithmetic
  before binding. `doctor` recomputes and reports.
- Timestamps: UTC sec+nsec in upstream columns; `ctime` = metadata-change.
  Default `noatime`. Durations from monotonic clock; `null` if unknowable.
- `fsync`/`flush`: prefix writes must be durable per configured mode before
  returning success. Don't fake fsync (cf. upstream Rust temp PRAGMA flip —
  treat as anti-pattern).

### Schema changes

Any schema change requires: migration (`docs/formats/`), old-fixture test,
interruption-at-publish-step test, and the relevant format-doc update (`docs/formats/`/`SPEC.md`). Portable-profile
changes additionally require upstream-reader fixture verification.

---

## 10. Native integration, Pigeon & mounting rules

Basis: https://flutter.dev/blog/stable-native-interop (FFIgen for
C/Obj-C stable; Pigeon native-interop backend preview, ≥30.0).
**Desktop-only:** Linux/macOS/Windows. No JNIgen, no Android/iOS targets.

- **Core stays Flutter-free.** The core uses FFIgen for direct SQLite
  bindings; keep Pigeon in the optional Phase 11 macOS plugin.
  Never import Flutter into `packages/efs`.
- **Pigeon is the macOS Flutter plugin contract** (`pigeons/messages.dart`,
  `@ConfigurePigeon` with `swiftOptions: SwiftOptions(useFfi: true)` —
  macOS only; do not generate Android/iOS targets). Commit generated code;
  CI regenerates + diffs. Platform-channel fallback on macOS until the
  preview backend passes qualification there. (A future Linux/Windows
  Flutter plugin, if ever, would use platform channels or FFIgen shims —
  it is not in scope now.)
- Raw FFIgen for single-platform/mount helpers; hand-written shims
  only where platform requires (FSKit extension entitlements/signing,
  WinFsp daemon lifecycle, FUSE callback loops). Generated bindings are
  internal; thread affinity (`NativeCallable.isolateLocal` vs
  `isolateGroupBound`), buffer ownership, cancellation, teardown are
  explicitly tested (§15 gate) — the caller owns memory/thread rules.
- Future optional native adapter build hooks live in `hook/build.dart`/`hook/link.dart` using
  `package:native_toolchain_c` (`CLibrary`/`CBuilder`, tree-shaking via
  record-use mapping) — never shell out to gcc/clang/msvc. Precompiled
  downloads must be hash-verified with an offline local-build fallback.
  Keep hooks out of the standalone CLI's runtime dependency graph.
- Mounts are **optional adapters**, never core deps. Linux FUSE first
  (read-only → read/write, syscall-qualified), then macOS FSKit evaluation,
  Windows WinFsp evaluation — each separately gated (`roadmap.md` Phase 11): stable
  inos, dir cookies, short I/O, rename/unlink-open, fsync, locks, ACL/id
  mapping, cache invalidation, teardown, errno mapping. **Never expose
  virtual absolute symlinks verbatim to the host kernel.** Reject
  unrepresentable names instead of aliasing.
- **Mobile/Web are out of scope:** Android/iOS/Web are unsupported — no
  SDK, CLI, Pigeon targets, CI lanes, binaries, or support claims. The
  engine is portable in principle, but nothing mobile is qualified,
  tested, or shipped. Revisit only with a concrete mobile consumer
  (see `ARCHITECTURE.md`). Desktop (Linux/macOS/Windows) is sufficient.
- TypeScript (Phase 10) = long-lived compiled Dart worker + framed local
  RPC (stdout=protocol, stderr=diagnostics). No Node addon / public C ABI
  until a consumer justifies it. One engine — never a second FS impl.

---

## 11. Testing & verification (definition of done)

Run what applies; state exactly what you ran. A change is done when:

```bash
dart format --set-exit-if-changed .
dart analyze
dart test
```

Plus, per change type:

- **FS/KV/audit logic:** unit + property tests (seeded op sequences,
  in-memory reference model), differential vs native-fs subset where defined.
- **Txns/races/crashes:** concurrent read/write, cross-process owner lock,
  kill-before/after-commit, staged-publish and checkpoint interruption,
  disk-full/lock-timeout injection. Restart ⇒ old-or-new committed state.
- **Schema/migrations/interop:** old-fixture opens, import reconstruction,
  strict + SDK-dialect export read-back by pinned upstream readers,
  rejected-input cases. No silent downgrade of unknown revisions.
- **Snapshots/COW:** mutate FS+KV+audit during backup (no mixed boundary),
  restore fencing + preserved history, TTL-at-checkout rules, truncate/
  re-expand resurrection, pinned-base GC refusal.
- **Security:** fuzz paths/schema/protocol frames/quotas; assert no host
  I/O from VFS paths; canary-secret redaction test; capability-leak tests.
- **CLI:** in-memory `CommandRunner` unit tests (`<5ms` target) + subprocess
  tests for stdout/stderr separation and exit codes (CLI contract tests).
- **Native/Pigeon/mounts:** generated-code drift check, background-isolate
  call, buffer lifetime, cancellation/teardown; `pjdfstest` subset + native
  suites on the qualified platform only. Report env-unavailable as such.

Performance claims need the `benchmarks/` harness (pinned machine, SQLite source
ID, durability-matched comparisons, p50/p95/p99 + RSS + WAL high-water).
Benchmark code lives in `benchmarks/`, not `test/`.

---

## 12. Security non-negotiables

- Treat agent-controlled paths/data, IPC payloads, imports, and tool
  results as **untrusted**. Trusted: host process, capability issuer,
  workspace owner, patched SQLite, repo directory permissions.
- Capabilities: opaque per-workspace grants (read/mutate/audit/snapshot/
  admin). IDs are not authorization. Bind handles/cursors/jobs/RPC
  sessions to grant + epoch. (No subtree grants in v1.)
- Redaction config is trusted-code only, applied pre-persistence and
  pre-logging; default-restrict credentials, request bodies, env values,
  large results. Audit records are editable SQLite rows — never claim
  tamper-proofness or external-effect reproducibility.
- Host directory/file perms are part of the boundary (WAL, temps, backups
  are workspace-private). App-level encryption (SQLCipher/SQLite3MC) is
  optional/qualified later; OS disk encryption first. Encrypted files are
  not plain interchange.
- Sandbox integration (Phase 12) uses an existing reviewed Linux runtime
  w/ explicit policy; fail closed if unapplyable. Never default to syscall
  interception, host-root overlays, or broad-read profiles.

---

## 13. CLI & API surface discipline

- Public Dart API (`packages/efs/lib/efs.dart`) (`Efs.open/openWorkspace/workspace/close`,
  `Workspace.fs/kv/audit/snapshots`, `WriteBatch` commits, `watch`).
  Refine only via plan update; keep implementation details internal.
- CLI surface: `init/ls/mkdir/cat/write/rm/tree/stat/cp/mv/ln/readlink`,
  `kv …`, `timeline`, `inspect`, `snapshot …`, `fork`, `diff`, `export`,
  `import`, `doctor`, `gc`, `mount/unmount` (unsupported until qualified).
  `--workspace` XOR `--db`; `--repo` for trusted repo; `--json`/NDJSON
  machine mode (raw-stream XOR envelope); exit codes pinned in §8.
- Breaking API/schema/portable-format changes need migration + fixture +
  changelog, and a new exported profile name if semantics change.

---

## 14. Git & collaboration

- Small focused commits; imperative subjects (`feat(fs): …`, `fix(db): …`,
  `test(interop): …`, `docs(adr): …`). Reference plan phase/ADR in body
  for architectural changes.
- Don't commit: secrets, generated DBs/fixtures with payloads (fixtures are
  generated by pinned scripts under `integration_tests/fixtures/`), build
  outputs, `.dart_tool/`, or machine-local paths. Hash-verify any vendored
  native binary; prefer building via hooks.
- PR description: what + why (plan ref), tests run (exact commands +
  results), perf/security impact, follow-ups. Screenshots/logs where relevant.
- Licensing: Apache-2.0 for original code (SPDX headers). Verify rights
  before copying upstream code/assets (pinned tree has no root LICENSE;
  per-file/third-party notices apply). Run SBOM/scanner on native bundles.

---

## 15. Quick decision guide

| Situation | Do this |
|---|---|
| "Add feature X" | Find its plan phase (§16). If later phase, stop and confirm scope or implement the prerequisite. |
| "Make it faster" | Reproduce on §15 harness first. Optimize measured bottleneck; re-run correctness gates. No new storage subsystem without data. |
| "Support platform Y" | Desktop only (Linux/macOS/Windows, `ARCHITECTURE.md`). Android/iOS/Web are out of scope — do not add targets/CI/claims without a concrete consumer. Claim nothing until its tests pass there. |
| "Change schema/API" | SPEC/ADR update + migration + fixtures + changelog (§9, §13). |
| "Use package Z" | Verify version/license/API on pub.dev; justify; dev-only if possible (§7). |
| "It's urgent, skip txn/tests" | No. Invariants §4 exist because the failure modes are silent corruption, not loud crashes. |
| Unclear requirement | Ask, or write the smallest probe/test that decides it (Phase 1 style). Don't guess semantics — especially paths, links, TTL, restore, durability. |

---

## 16. References

- Spec: `./SPEC.md` · Architecture: `./ARCHITECTURE.md` · Decisions: `./docs/adr/` · Roadmap: `./roadmap.md`
- Upstream repository (SPEC.md, MANUAL.md, TESTING.md at pinned commit `0a014ebd4918615baff589ed17486e557e7c6a23`)
- Flutter native interop: https://flutter.dev/blog/stable-native-interop
- Dart: hooks https://dart.dev/tools/hooks · CLI build https://dart.dev/tools/dart-build ·
  workspaces https://dart.dev/tools/pub/workspaces
- SQLite: https://www.sqlite.org/wal.html · /c3ref/backup_finish.html ·
  /security.html · /lang_transaction.html · /copyright.html
- Packages: https://pub.dev/packages/sqlite3 · /sqlite_async · /pigeon · /ffigen
- Platforms (desktop only): libfuse https://github.com/libfuse/libfuse ·
  WinFsp https://github.com/winfsp/winfsp · FSKit (macOS)
  https://developer.apple.com/documentation/fskit
