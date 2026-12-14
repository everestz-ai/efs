// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

/// Snapshot contracts (plan §9).
///
/// Capture is a pinned-boundary SQLite online backup, sealed before
/// publication — never a raw copy of a live database file. Capture
/// pins one committed boundary (workspace revision + audit-seq
/// high-water) *before* copying; writers may commit after the pin
/// without leaking into the artifact. Sealing removes internal
/// stages, handle-only inodes, and request receipts inside the copy,
/// then validates it before the artifact becomes visible.
///
/// Two modes share the boundary machinery:
///
/// * **Bare mode (Phase 8a, implemented):** artifacts are standalone
///   files at host-supplied paths. [`Snapshots.createToFile`] captures
///   to a new file; [`Snapshots.restoreToFile`] builds a *new* workspace
///   file with the snapshot's FS/KV, the current workspace's audit
///   history, and a fresh generation epoch. Nothing is overwritten in
///   place; opening an artifact read-only (`Efs.open`) gives the exact
///   historical view (audit as-of capture).
/// * **Managed repositories (Phase 8b):** a repository catalog seals
///   artifacts and flips a generation head; restore rolls FS/KV back
///   while preserving current audit history in the same workspace.
///   COW branching is Phase 9.
library;

import '../fs/types.dart';
import '../workspace/workspace.dart';

/// Metadata recorded for one sealed snapshot artifact.
final class SnapshotInfo {
  /// Creates snapshot metadata.
  const SnapshotInfo({
    required this.id,
    required this.name,
    required this.sourceEpoch,
    required this.sourceRevision,
    required this.auditSeq,
    required this.capturedAt,
    required this.byteSize,
    required this.digest,
  });

  /// Catalog snapshot id.
  final String id;

  /// Workspace-scoped snapshot name.
  final String name;

  /// Epoch of the generation the snapshot was captured from.
  final String sourceEpoch;

  /// Workspace revision pinned at capture.
  final int sourceRevision;

  /// Audit high-water mark pinned at capture.
  final int auditSeq;

  /// Capture time (UTC).
  final DateTime capturedAt;

  /// Sealed artifact size in bytes.
  final int byteSize;

  /// SHA-256 digest (hex) of the sealed artifact. A consistency check,
  /// not a signature/trust assertion.
  final String digest;

  @override
  String toString() =>
      'SnapshotInfo($name, rev: $sourceRevision, audit: $auditSeq, $byteSize bytes)';
}

/// Metadata for one sealed bare-mode snapshot artifact file.
final class SnapshotArtifact {
  /// Creates artifact metadata.
  const SnapshotArtifact({
    required this.path,
    required this.sourceEpoch,
    required this.sourceRevision,
    required this.auditSeq,
    required this.capturedAt,
    required this.byteSize,
    required this.digest,
  });

  /// Host path of the sealed artifact (as supplied by the caller).
  final String path;

  /// Epoch of the generation captured (for a restore target: the new
  /// generation's epoch).
  final String sourceEpoch;

  /// Workspace revision pinned at capture.
  final int sourceRevision;

  /// Audit high-water mark pinned at capture.
  final int auditSeq;

  /// Capture time (UTC).
  final DateTime capturedAt;

  /// Sealed artifact size in bytes.
  final int byteSize;

  /// SHA-256 digest (hex) of the sealed artifact. A consistency check,
  /// not a signature/trust assertion.
  final String digest;

  @override
  String toString() =>
      'SnapshotArtifact($path, rev: $sourceRevision, audit: $auditSeq, '
      '$byteSize bytes)';
}

/// One endpoint of a [WorkspaceDiff].
final class DiffEndpoint {
  /// Creates an endpoint descriptor.
  const DiffEndpoint({
    required this.kind,
    required this.reference,
    required this.epoch,
    required this.revision,
  });

  /// `snapshot` or `current`.
  final String kind;

  /// Snapshot id (snapshot endpoints) or workspace id (current).
  final String reference;

  /// Generation epoch observed at scan time.
  final String epoch;

  /// Workspace revision observed at scan time.
  final int revision;
}

/// How one path changed between diff endpoints.
enum DiffChange { added, removed, modified }

/// One changed path (or KV key, as `kv:<key>`) in a [WorkspaceDiff].
///
/// Rename detection is advisory-only and not attempted: a rename
/// surfaces as one removal plus one addition unless retained event
/// history proves the move (plan §9), which diff does not consult.
final class DiffEntry {
  /// Creates a diff entry.
  const DiffEntry({
    required this.path,
    required this.change,
    required this.contentChanged,
    required this.metadataChanged,
    this.fromType,
    this.toType,
    this.fromSize,
    this.toSize,
  });

  /// Virtual path, or `kv:<key>` for default-namespace KV changes.
  final String path;

  /// Added, removed, or modified.
  final DiffChange change;

  /// Content (bytes, link target, KV value, or type) differs.
  final bool contentChanged;

  /// Mode/uid/gid/mtime (or KV expiry) differs.
  final bool metadataChanged;

  /// FS type at the from-endpoint (null for KV and additions).
  final FileType? fromType;

  /// FS type at the to-endpoint (null for KV and removals).
  final FileType? toType;

  /// Logical size at the from-endpoint (null for KV and additions).
  final int? fromSize;

  /// Logical size at the to-endpoint (null for KV and removals).
  final int? toSize;
}

/// Result of `Snapshots.diff`: changes from a snapshot to the current
/// workspace state (plan §9). Both endpoints are identified.
final class WorkspaceDiff {
  /// Creates a diff (copied unmodifiable).
  WorkspaceDiff({
    required this.from,
    required this.to,
    required List<DiffEntry> entries,
  }) : entries = List.unmodifiable(entries);

  /// Snapshot endpoint.
  final DiffEndpoint from;

  /// Current-workspace endpoint.
  final DiffEndpoint to;

  /// Changed paths/keys, sorted by path.
  final List<DiffEntry> entries;
}

/// Result of `Snapshots.gc` (plan §9): what was (or, with
/// `dryRun`, would be) reclaimed. Named ready snapshots are user
/// artifacts and are never deleted by gc; retired generations,
/// unpublished candidate files, and finalized `deleting` snapshots
/// are. Generations that pin a snapshot keep it alive.
final class GcReport {
  /// Creates a GC report.
  const GcReport({
    required this.dryRun,
    required this.generationsRetired,
    required this.snapshotFilesDeleted,
    required this.candidateFilesDeleted,
    required this.bytesReclaimed,
    required this.pinnedSnapshotsKept,
  });

  /// Whether nothing was actually deleted.
  final bool dryRun;

  /// Retired (non-head) generation rows removed.
  final int generationsRetired;

  /// `deleting`-state snapshot artifacts finalized (file + row).
  final int snapshotFilesDeleted;

  /// Unpublished candidate files removed from the managed dirs.
  final int candidateFilesDeleted;

  /// Total bytes of files deleted (or that would be, when dry).
  final int bytesReclaimed;

  /// Ready snapshots of this workspace referenced by a live
  /// generation base (kept; counted for reporting).
  final int pinnedSnapshotsKept;
}

/// Portable interchange profiles for export (plan §5.4).
enum ExportProfile {
  /// Upstream FS Specification v0.4 shapes exactly: dense FS,
  /// default JSON KV, completed audit rows only.
  spec04,

  /// Upstream SDK audit dialect (`status` pending rows + updates).
  /// Exported only after fixture qualification against pinned SDKs.
  upstreamSdk04,
}

/// Result of a successful portable export.
final class ExportReport {
  /// Creates an export report (copied unmodifiable).
  ExportReport({
    required this.path,
    required this.profile,
    required this.digest,
    required this.byteSize,
    required Map<String, int> omitted,
  }) : omitted = Map.unmodifiable(omitted);

  /// Host path of the exported file.
  final String path;

  /// Profile that was exported.
  final ExportProfile profile;

  /// SHA-256 digest (hex) of the exported file.
  final String digest;

  /// Exported file size in bytes.
  final int byteSize;

  /// Loss inventory: omitted-feature counts (empty when lossless).
  /// Only present/allowed under an explicit lossy export.
  final Map<String, int> omitted;
}

/// Result of a validated portable import.
final class ImportReport {
  /// Creates an import report.
  const ImportReport({
    required this.sourcePath,
    required this.destinationPath,
    required this.sourceChunkSize,
    required this.inodesImported,
    required this.dentriesImported,
    required this.chunksWritten,
    required this.sparseHolesFilled,
    required this.kvEntriesImported,
    required this.auditRowsImported,
    required this.auditRowsSkippedPending,
  });

  /// Host path the import read from.
  final String sourcePath;

  /// Host path of the new managed workspace file.
  final String destinationPath;

  /// Chunk size declared by the source (destinations always 4096;
  /// content is rechunked during import when sizes differ).
  final int sourceChunkSize;

  /// FS inodes reconstructed.
  final int inodesImported;

  /// FS dentries reconstructed.
  final int dentriesImported;

  /// Destination chunks written.
  final int chunksWritten;

  /// Missing source chunks materialized as zeros (recognized sparse
  /// dialect normalization).
  final int sparseHolesFilled;

  /// Default-namespace KV entries imported.
  final int kvEntriesImported;

  /// Completed audit rows imported into `tool_calls`.
  final int auditRowsImported;

  /// Pending SDK-dialect audit rows skipped (no completed outcome
  /// exists to import; reported, never invented).
  final int auditRowsSkippedPending;
}

/// Snapshot/restore surface of a workspace.
abstract interface class Snapshots {
  /// Bare mode: captures a pinned-boundary checkpoint of this
  /// workspace into a new sealed artifact file at host [path]
  /// (Phase 8a). Fails `alreadyExists` if [path] exists; never
  /// overwrites. The artifact is a standalone managed database:
  /// open it read-only for an exact historical view.
  Future<SnapshotArtifact> createToFile(String path);

  /// Bare mode: builds a new workspace file at [destinationPath]
  /// from the sealed artifact at [snapshotPath] (Phase 8a).
  ///
  /// The result carries the snapshot's FS/KV state, this workspace's
  /// *current* audit history (runs/calls/`tool_calls` copied over),
  /// a fresh generation epoch (old handles/cursors are stale), and
  /// one appended `workspace.restore` event naming the artifact
  /// digest. Fails `alreadyExists` if [destinationPath] exists and
  /// `corrupt` if the artifact fails verification.
  Future<SnapshotArtifact> restoreToFile(
    String snapshotPath,
    String destinationPath,
  );

  // -- Managed-repository surface (Phase 8b) --
  /// Captures a pinned-boundary checkpoint named [name] and publishes it.
  Future<SnapshotInfo> create(String name);

  /// Lists snapshots of the owning workspace.
  Future<List<SnapshotInfo>> list();

  /// Opens an immutable view of [snapshotId] (audit as-of capture, TTL
  /// evaluated at capture time) for exact historical inspection/checkout.
  Future<Workspace> openView(String snapshotId);

  /// Rolls FS/KV back to [snapshotId] as a new generation while
  /// preserving current audit history. Fails `busy` while owned handles
  /// or active runs have not settled.
  Future<void> restore(String snapshotId);

  /// Forks [snapshotId] into a new writable workspace named
  /// [workspaceName] (new epoch, current-time TTL; full copy until the
  /// Phase 9 COW fork).
  Future<Workspace> checkout(
    String snapshotId, {
    required String workspaceName,
  });

  /// Diffs catalog snapshot [snapshotId] (id or name) against the
  /// current workspace state (Phase 8b). Streams file contents for
  /// hashing in bounded windows; never loads whole files.
  Future<WorkspaceDiff> diff(String snapshotId);

  /// Reclaims retired generations and unpublished candidate files
  /// in the repository (Phase 8b). With [dryRun], only reports.
  Future<GcReport> gc({bool dryRun = false});

  /// Exports a portable projection of this workspace to a new file
  /// at host [path] (Phase 8c). Never overwrites. When the
  /// projection would lose managed-only data (named/binary KV,
  /// TTLs, pending or non-projected audit records) it fails with
  /// `unsupportedFormat` unless [lossy] is set; the loss inventory
  /// is reported either way in [ExportReport.omitted].
  Future<ExportReport> exportToFile(
    String path, {
    ExportProfile profile = ExportProfile.spec04,
    bool lossy = false,
  });
}
