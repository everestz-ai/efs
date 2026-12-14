# ADR-0005 — System SQLite via FFI for a single-file desktop CLI

## Decision

The desktop CLI ships as a single `dart compile exe` artifact. Efs loads
the host's SQLite library and calls its C API through `ffigen`-generated
bindings, as described in [Direct native interoperability](https://flutter.dev/blog/stable-native-interop).
The Dart workspace engine still owns SQL, connection lifecycle, locking,
and transactions. Existing portable, managed, and catalog schemas do
not change.

`sqlite3` remains a development dependency for independent database fixtures.
The production dependency is `ffi`; `ffigen` and libclang are for regeneration.
From `packages/efs`, run `dart run tool/ffigen.dart` and check the generated
file for changes. The vendored `sqlite3.h` is from the
[SQLite 3.53.4 amalgamation](https://www.sqlite.org/2026/sqlite-amalgamation-3530400.zip)
(archive SHA-256 `1e71ddf93849c6a6ecf58b827c0692073d2dd7ee40196158068f7b29f422e87d`).
It is a generator input; release builds do not compile it or ship a native sidecar.

## Runtime contract and qualification

Keep the repository's SQLite 3.53.0 minimum. It includes the
[WAL-reset fix](https://www.sqlite.org/wal.html#the_wal_reset_bug).
The numeric floor does not attempt to identify vendor backports with
older version numbers. A missing or older library fails before normal
workspace access. Run `dart run tool/sqlite_probe.dart` in `packages/efs`
to report version, source ID, compile options, WAL mode and backup behavior.
From `packages/efs_cli`, `dart run tool/verify_executable.dart` checks the
runtime dependency graph for hooks, compiles, and exercises an isolated copy
including bare snapshot content and managed restore.

| Target | Library selection | Evidence |
|---|---|---|
| Windows x64 | `%SystemRoot%\System32\winsqlite3.dll` (no DLL search fallback) | Build 26300: SQLite 3.53.4, source ID `bf7c7f300318…`; core and CLI suites and standalone smoke passed |
| Linux x64 | Loader's `libsqlite3.so.0` | Ubuntu 26.04.1 under WSL: default 3.46.1 refused; bare snapshot and managed restore smoke passed with a separately provisioned 3.54.1 library |
| Linux arm64 | Loader's `libsqlite3.so.0` | AOT compile checked; runtime qualification pending |
| macOS arm64/x64 | OS library, then the architecture's standard Homebrew `opt/sqlite` prefix | Build and runtime qualification pending on macOS |

Statement reuse is bounded per connection and limited to DML. SQLite
handles schema invalidation for `prepare_v2` statements. No operation is
replayed after an error. Bind buffers outlive SQLite's references until
clear/finalize; returned values are Dart-owned. Snapshot backup still
uses the native online-backup API, without copying live WAL files.

## Alternatives

The existing `dart build cli` bundle carries a native library sidecar.
Drift's native backend retains the `sqlite3` dependency and does not
meet single-file distribution. Pigeon is a Flutter plugin bridge;
there is no plugin host in this CLI. Replacing SQLite with a server
database would change the workspace storage model and interchange.
