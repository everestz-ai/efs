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
/// (Linux/macOS/Windows) — Android/iOS/Web are out of scope.
///
/// Status: bare-mode open/bootstrap with single-owner fencing and
/// startup sweep (Phase 2 slice), the filesystem engine with handles
/// and bounded streaming (Phases 3-4), the KV/TTL/CAS, atomic-batch,
/// and watch engines (Phase 5), and the audit lifecycle/timeline
/// engine (Phase 6), doctor verification (Phase 7), and bare-mode
/// snapshots (Phase 8a) are implemented; managed repository catalogs
/// (Phase 8b) still report [EfsErrorCode.unsupported] until then.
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
