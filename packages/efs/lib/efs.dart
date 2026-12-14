// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

/// Efs public API.
///
/// Embeddable filesystem + persistent agent state over a single SQLite
/// file: a POSIX-inspired virtual filesystem, KV store, and tool-call
/// audit trail with atomic cross-service transactions, snapshots, and
/// portable `spec-0.4` interchange (plan §8).
///
/// Everything under `lib/src/` is internal; this barrel is the only
/// supported import surface for the core package. Desktop Tier 1 only
/// (Linux/macOS/Windows) — Android/iOS/Web are out of scope. A system
/// SQLite 3.53.0+ library is required at runtime.
///
/// Implemented: bare-mode open/bootstrap with single-owner fencing and
/// startup sweep, the filesystem engine with handles and bounded
/// streaming, the KV/TTL/CAS, atomic-batch, and watch engines, the
/// audit lifecycle/timeline engine, doctor verification, bare and
/// managed snapshots/restore/fork/diff/gc with copy-on-write
/// branching, and spec-0.4 export/import. Native mounts and OS
/// sandboxing are not included; capabilities scope SDK operations
/// only.
library;

export 'src/audit/audit.dart';
export 'src/db/schema.dart'
    show defaultChunkSize, managedSchemaVersion, portableSchemaVersion, rootIno;
export 'src/db/verify.dart';
export 'src/diagnostics.dart';
export 'src/errors.dart';
export 'src/events.dart';
export 'src/fs/path.dart';
export 'src/fs/types.dart';
export 'src/kv/kv.dart';
export 'src/snapshot/snapshot.dart';
export 'src/workspace/efs.dart';
export 'src/workspace/workspace.dart';
