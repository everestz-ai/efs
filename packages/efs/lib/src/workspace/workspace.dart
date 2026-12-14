// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

/// Workspace-level contracts: capabilities, open options, atomic batches,
/// and the [Workspace] surface (plan §3, §8).
///
/// A workspace is one managed SQLite generation under a single owner
/// process. Capabilities scope *SDK operations*; they are not an OS
/// sandbox and IDs alone are never authorization (plan §12).
library;

import '../audit/audit.dart';
import '../db/verify.dart' show DoctorMode, DoctorReport;
import '../diagnostics.dart';
import '../events.dart';
import '../fs/types.dart';
import '../kv/kv.dart';
import '../snapshot/snapshot.dart';

/// Durability mode of a workspace database (plan §6/§8).
///
/// Reduced modes must be named, opted into, and are never marketed as
/// power-loss-safe without the qualification tests.
enum DurabilityMode {
  /// WAL + `synchronous=FULL` (default). A committed transaction
  /// survives power loss on qualified local filesystems.
  full,

  /// WAL + `synchronous=NORMAL`. Faster, but a power loss may lose the
  /// most recent commits. Explicit opt-in only.
  relaxed,
}

/// Fine-grained workspace capabilities (plan §12). No subtree grants in
/// v1: a grant either covers the workspace or it does not.
enum Capability {
  /// Read files/KV/audit.
  read,

  /// Mutate filesystem/KV state.
  mutate,

  /// Write audit lifecycle records.
  audit,

  /// Create/list/restore snapshots.
  snapshot,

  /// Administrative operations (implies all others).
  admin,
}

/// An opaque per-workspace authorization grant issued by the trusted host.
final class WorkspaceGrant {
  /// Creates a grant for [workspaceId] with [capabilities] (copied).
  WorkspaceGrant({
    required this.workspaceId,
    required Set<Capability> capabilities,
  }) : capabilities = Set.unmodifiable(capabilities);

  /// Workspace this grant applies to. Identifiers are not authorization;
  /// the grant object itself is the capability.
  final String workspaceId;

  /// Granted capabilities (unmodifiable). [Capability.admin] implies all.
  final Set<Capability> capabilities;

  /// Whether capability [capability] is granted (directly or via admin).
  bool can(Capability capability) =>
      capabilities.contains(capability) ||
      capabilities.contains(Capability.admin);
}

/// Options for opening a bare-mode database (`Efs.open`).
///
/// Creation-time invariants: [chunkSize] is immutable per database and
/// fixed at 4096 in this scaffold (alternate sizes only after
/// fixture/perf qualification, plan §5.1); opening validates it before
/// any write.
final class OpenOptions {
  /// Creates open options.
  const OpenOptions({
    this.create = false,
    this.readOnly = false,
    this.durability = DurabilityMode.full,
    this.chunkSize = 4096,
    this.busyTimeout = const Duration(seconds: 5),
    this.diagnostics,
    this.auditRedaction = const AuditRedactionPolicy(),
  });

  /// Create and bootstrap the database if the file does not exist.
  /// Existing valid databases are reopened (never silently downgraded).
  final bool create;

  /// Open read-only; mutations fail with `readOnly`.
  final bool readOnly;

  /// Durability mode (see [DurabilityMode]).
  final DurabilityMode durability;

  /// Chunk size in bytes for a *new* database. Must be 4096 until
  /// alternate sizes are qualified; ignored for existing databases,
  /// whose stored value is authoritative.
  final int chunkSize;

  /// Bounded wait for database locks at safe boundaries. Lock acquisition
  /// is never retried by blind replay of a possibly-committed request.
  final Duration busyTimeout;

  /// Optional structured diagnostics sink. Never receives host paths,
  /// credentials, SQL, or payloads.
  final EfsDiagnosticsCallback? diagnostics;

  /// Trusted redaction policy for audit payloads, applied before
  /// persistence (plan §7/§12, ADR-0002). Host configuration only —
  /// never agent-controlled input.
  final AuditRedactionPolicy auditRedaction;
}

/// Identity/overview of an opened workspace generation.
///
/// Returned by `Efs.info`. [revision] is the value observed at open;
/// the live revision is exposed on `Workspace.revision`.
final class WorkspaceInfo {
  /// Creates workspace info.
  const WorkspaceInfo({
    required this.path,
    required this.workspaceId,
    required this.epoch,
    required this.revision,
    required this.chunkSize,
    required this.schemaVersion,
    required this.profile,
    required this.durability,
    required this.readOnly,
  });

  /// Host path as given to `Efs.open` (`:memory:` for ephemeral DBs).
  /// Supplied by the caller, so echoing it is not a disclosure.
  final String path;

  /// Stable workspace identifier (`efs_space.workspace_id`).
  final String workspaceId;

  /// Current generation epoch; changes on restore.
  final String epoch;

  /// Workspace revision observed at open.
  final int revision;

  /// Immutable per-database chunk size in bytes.
  final int chunkSize;

  /// Portable profile version (`fs_config.schema_version`, `0.4`).
  final String schemaVersion;

  /// Managed profile (`dense` until COW in Phase 9).
  final String profile;

  /// Durability mode this handle was opened with.
  final DurabilityMode durability;

  /// Whether this handle is read-only.
  final bool readOnly;

  @override
  String toString() =>
      'WorkspaceInfo($workspaceId@$epoch rev=$revision, chunk: $chunkSize, '
      'schema: $schemaVersion, profile: $profile)';
}

/// A precondition for `Workspace.commit`, evaluated inside the writer
/// transaction that applies the batch (plan §8).
sealed class BatchPrecondition {
  /// Base constructor for preconditions.
  const BatchPrecondition();
}

/// Asserts the workspace revision still equals [revision].
final class RevisionPrecondition extends BatchPrecondition {
  /// Creates a revision precondition.
  const RevisionPrecondition(this.revision);

  /// Required current workspace revision.
  final int revision;
}

/// Asserts a KV entry still carries [expectedVersion]
/// (null asserts absence). Prevents delete+recreate ABA.
final class KvVersionPrecondition extends BatchPrecondition {
  /// Creates a KV version precondition.
  const KvVersionPrecondition(
    this.key,
    this.expectedVersion, {
    this.namespace = 'default',
  });

  /// KV namespace name.
  final String namespace;

  /// Key within [namespace].
  final String key;

  /// Required current version, or null for "must be absent".
  final KvVersion? expectedVersion;
}

/// One typed mutation command inside a [WriteBatch] (plan §8).
///
/// Commands apply in list order in the batch transaction, after all
/// [BatchPrecondition]s pass. The vocabulary is FS + KV + audit:
/// filesystem and KV commands may carry a `callId` attributing their
/// change events (and `efs_audit_change` summaries) to an audit call
/// begun earlier (standalone or in the same batch); audit commands
/// drive the run/call lifecycle. Streaming/staged ops
/// (`replaceFileStream`) and handle operations are not batchable and
/// have no command here — they commit in their own transactions.
sealed class BatchCommand {
  /// Base constructor for batch commands.
  const BatchCommand();
}

/// Upserts one KV entry (see `KvNamespace.set` for value rules).
final class KvSetCommand extends BatchCommand {
  /// Creates a KV set command. [ttl] and [expiresAt] are mutually
  /// exclusive (both given is an [ArgumentError] at commit).
  const KvSetCommand(
    this.key,
    this.value, {
    this.namespace = defaultKvNamespace,
    this.ttl,
    this.expiresAt,
    this.callId,
  });

  /// KV namespace name (`default` = portable namespace).
  final String namespace;

  /// Key within [namespace].
  final String key;

  /// JSON value, or bytes in a named (binary) namespace.
  final Object? value;

  /// Relative TTL from the batch txn's sampled time.
  final Duration? ttl;

  /// Absolute expiry (UTC), alternative to [ttl].
  final DateTime? expiresAt;

  /// Audit call to attribute this change to, or null. The call must
  /// already exist when the command applies (begun standalone, or by
  /// an earlier [AuditBeginCallCommand] in this batch).
  final String? callId;
}

/// Deletes one KV entry. With [expectedVersion] the delete is
/// conditional: mismatch (or absence/expiry) fails the whole batch with
/// `conflict` instead of silently succeeding.
final class KvDeleteCommand extends BatchCommand {
  /// Creates a KV delete command.
  const KvDeleteCommand(
    this.key, {
    this.namespace = defaultKvNamespace,
    this.expectedVersion,
    this.callId,
  });

  /// KV namespace name.
  final String namespace;

  /// Key within [namespace].
  final String key;

  /// Required current version, or null for unconditional delete.
  final KvVersion? expectedVersion;

  /// Audit call to attribute this change to, or null (see [KvSetCommand.callId]).
  final String? callId;
}

/// Conditional KV write: applies only when the current version equals
/// [expectedVersion] (null asserts absent-or-expired). Unlike standalone
/// `compareAndSwap`, a mismatch inside a batch fails the whole batch
/// with `conflict` and rolls back every command.
final class KvCompareAndSwapCommand extends BatchCommand {
  /// Creates a KV CAS command. [ttl]/[expiresAt] as in [KvSetCommand].
  const KvCompareAndSwapCommand(
    this.key,
    this.expectedVersion,
    this.newValue, {
    this.namespace = defaultKvNamespace,
    this.ttl,
    this.expiresAt,
    this.callId,
  });

  /// KV namespace name.
  final String namespace;

  /// Key within [namespace].
  final String key;

  /// Required current version, or null for "must be absent".
  final KvVersion? expectedVersion;

  /// Value to write on success.
  final Object? newValue;

  /// Relative TTL from the batch txn's sampled time.
  final Duration? ttl;

  /// Absolute expiry (UTC), alternative to [ttl].
  final DateTime? expiresAt;

  /// Audit call to attribute this change to, or null (see [KvSetCommand.callId]).
  final String? callId;
}

/// Whole-file write inside a batch (see `VirtualFileSystem.writeFile`
/// for semantics; the bytes are held bounded by the caller).
final class FsWriteFileCommand extends BatchCommand {
  /// Creates an FS write-file command for [path] with [bytes].
  const FsWriteFileCommand(
    this.path,
    this.bytes, {
    this.options = const WriteFileOptions(),
    this.callId,
  });

  /// Virtual path to write.
  final String path;

  /// Whole-file content.
  final List<int> bytes;

  /// Creation options (parents/mode) as in `writeFile`.
  final WriteFileOptions options;

  /// Audit call to attribute this change to, or null.
  final String? callId;
}

/// Directory creation inside a batch (see `VirtualFileSystem.mkdir`).
final class FsMkdirCommand extends BatchCommand {
  /// Creates an FS mkdir command for [path].
  const FsMkdirCommand(
    this.path, {
    this.parents = false,
    this.mode = defaultDirectoryMode,
    this.callId,
  });

  /// Virtual path to create.
  final String path;

  /// Create missing ancestors atomically.
  final bool parents;

  /// Permission bits for created directories.
  final int mode;

  /// Audit call to attribute this change to, or null.
  final String? callId;
}

/// Removal inside a batch (see `VirtualFileSystem.remove`).
final class FsRemoveCommand extends BatchCommand {
  /// Creates an FS remove command for [path].
  const FsRemoveCommand(this.path, {this.recursive = false, this.callId});

  /// Virtual path to remove.
  final String path;

  /// Remove a tree within the atomic node limit.
  final bool recursive;

  /// Audit call to attribute this change to, or null.
  final String? callId;
}

/// Rename/move inside a batch (see `VirtualFileSystem.rename`).
final class FsRenameCommand extends BatchCommand {
  /// Creates an FS rename command from [source] to [destination].
  const FsRenameCommand(this.source, this.destination, {this.callId});

  /// Existing virtual path.
  final String source;

  /// Target virtual path.
  final String destination;

  /// Audit call to attribute this change to, or null.
  final String? callId;
}

/// Copy inside a batch (see `VirtualFileSystem.copy`).
final class FsCopyCommand extends BatchCommand {
  /// Creates an FS copy command from [source] to [destination].
  const FsCopyCommand(
    this.source,
    this.destination, {
    this.recursive = false,
    this.callId,
  });

  /// Source virtual path.
  final String source;

  /// Destination virtual path.
  final String destination;

  /// Copy a tree without recursing symlinks.
  final bool recursive;

  /// Audit call to attribute this change to, or null.
  final String? callId;
}

/// Hard-link creation inside a batch (see `VirtualFileSystem.link`).
final class FsLinkCommand extends BatchCommand {
  /// Creates an FS hard-link command from [source] to [destination].
  const FsLinkCommand(this.source, this.destination, {this.callId});

  /// Existing virtual path (final link not followed).
  final String source;

  /// New link virtual path.
  final String destination;

  /// Audit call to attribute this change to, or null.
  final String? callId;
}

/// Symlink creation inside a batch (see `VirtualFileSystem.symlink`).
final class FsSymlinkCommand extends BatchCommand {
  /// Creates an FS symlink command at [path] with virtual [target].
  const FsSymlinkCommand(this.target, this.path, {this.callId});

  /// Virtual target (may dangle).
  final String target;

  /// Link virtual path.
  final String path;

  /// Audit call to attribute this change to, or null.
  final String? callId;
}

/// Metadata update inside a batch (see `VirtualFileSystem.setMetadata`).
final class FsSetMetadataCommand extends BatchCommand {
  /// Creates an FS metadata command for [path].
  const FsSetMetadataCommand(this.path, this.update, {this.callId});

  /// Virtual path to update (final symlink followed, as in `setMetadata`).
  final String path;

  /// Partial metadata update; null fields unchanged.
  final MetadataUpdate update;

  /// Audit call to attribute this change to, or null.
  final String? callId;
}

/// Begins a run inside a batch. Supply [id] to reference the run from
/// later commands in the same batch ([AuditBeginCallCommand.runId]);
/// without one the generated id is unreferenceable within the batch
/// (use standalone `audit.beginRun` when the id must escape).
final class AuditBeginRunCommand extends BatchCommand {
  /// Creates an audit begin-run command.
  const AuditBeginRunCommand({
    required this.agentId,
    required this.sessionId,
    this.parentRunId,
    this.id,
  });

  /// Caller-chosen run id, or null to generate one.
  final String? id;

  /// Agent identifier label.
  final String agentId;

  /// Session identifier label.
  final String sessionId;

  /// Parent run id, or null.
  final String? parentRunId;
}

/// Begins a call inside a batch (see [AuditBeginRunCommand] for [id]).
final class AuditBeginCallCommand extends BatchCommand {
  /// Creates an audit begin-call command in [runId].
  const AuditBeginCallCommand(
    this.runId, {
    required this.name,
    this.parameters,
    this.parentCallId,
    this.id,
  });

  /// Caller-chosen call id, or null to generate one.
  final String? id;

  /// Run the call belongs to (may be begun earlier in this batch).
  final String runId;

  /// Tool name.
  final String name;

  /// Redacted (by trusted policy) before persistence when committed.
  final Object? parameters;

  /// Parent call in the same run, or null.
  final String? parentCallId;
}

/// Finishes a call exactly once inside a batch — the canonical
/// "local work + terminal audit in one transaction" command. The call
/// may have been begun standalone or earlier in this batch.
final class AuditFinishCallCommand extends BatchCommand {
  /// Creates an audit finish-call command for [callId].
  const AuditFinishCallCommand(
    this.callId, {
    required this.status,
    this.result,
    this.error,
    this.elapsed,
  });

  /// Call to terminate.
  final String callId;

  /// Terminal status (result/error rules as in `audit.finishCall`).
  final AuditStatus status;

  /// Successful result payload (redacted before persistence).
  final Object? result;

  /// Failure/cancellation error payload (redacted before persistence).
  final Object? error;

  /// Monotonic elapsed, or null when unknowable.
  final Duration? elapsed;
}

/// Ends a run exactly once inside a batch.
final class AuditEndRunCommand extends BatchCommand {
  /// Creates an audit end-run command for [runId].
  const AuditEndRunCommand(this.runId, {required this.status, this.error});

  /// Run to terminate.
  final String runId;

  /// Terminal status.
  final AuditStatus status;

  /// Error payload for non-succeeded runs (redacted before persistence).
  final Object? error;
}

/// How long an idempotent-commit receipt stays replayable
/// (`efs_request_receipt.expires_us`). After expiry the same request id
/// re-executes; retry resolution is bounded, never exactly-once (§5.2).
const Duration requestReceiptTtl = Duration(days: 7);

/// A typed, atomic FS+KV+audit mutation batch (plan §8).
///
/// Preconditions are evaluated first, inside the applying transaction,
/// then [commands] run in order — all-or-nothing: any failure (including
/// a CAS/command precondition mismatch) rolls back every command, the
/// revision bump, and all events. Batches run in the writer isolate —
/// no arbitrary callbacks, network, or leaked transaction handles. An
/// optional request id makes `commit` explicitly idempotent via
/// `efs_request_receipt`; reusing an id with a different fingerprint
/// fails with `conflict`.
final class WriteBatch {
  /// Creates a batch carrying [preconditions] and [commands].
  const WriteBatch({this.preconditions = const [], this.commands = const []});

  /// An empty batch (validates preconditions and commits nothing).
  static const WriteBatch empty = WriteBatch();

  /// Preconditions evaluated in the applying transaction.
  final List<BatchPrecondition> preconditions;

  /// Commands applied in order after preconditions pass.
  final List<BatchCommand> commands;
}

/// Outcome of a successful `Workspace.commit`.
final class CommitResult {
  /// Creates a commit result.
  const CommitResult({
    required this.txId,
    required this.revision,
    required this.lastEventSeq,
    this.replayed = false,
  });

  /// Transaction id assigned to the commit.
  final String txId;

  /// Workspace revision after the commit.
  final int revision;

  /// Last `efs_event.seq` written by the transaction (0 if none).
  final int lastEventSeq;

  /// True when this result was replayed from an idempotent receipt
  /// instead of re-executing the batch.
  final bool replayed;
}

/// One opened workspace generation.
abstract interface class Workspace {
  /// Virtual filesystem surface.
  VirtualFileSystem get fs;

  /// Default-namespace KV surface.
  KvNamespace get kv;

  /// Named KV namespace (Phase 5).
  KvNamespace namespace(String name);

  /// Tool-call audit surface.
  ToolAudit get audit;

  /// Snapshot surface (managed workspaces; Phase 8).
  Snapshots get snapshots;

  /// Stable workspace identifier.
  String get workspaceId;

  /// Current generation epoch (changes on restore).
  String get epoch;

  /// Current committed workspace revision.
  int get revision;

  /// Atomically applies [batch] in one writer transaction after
  /// evaluating its preconditions. [requestId] opts into idempotent
  /// replay; reusing an id with a different fingerprint fails.
  Future<CommitResult> commit(WriteBatch batch, {String? requestId});

  /// Commit-ordered change feed from [cursor]. Throws `resyncRequired`
  /// for foreign/stale cursors. Delivery is at-least-once across
  /// reconnects; dedupe by cursor.
  Stream<ChangeEvent> watch(EventCursor cursor, {ChangeFilter? filter});

  /// Runs read-only verification (plan §6 doctor): SQLite integrity
  /// tier plus semantic checks (tree, link counts, chunk density,
  /// accounting). Never writes; findings are reported, not repaired.
  /// Requires the read capability.
  Future<DoctorReport> doctor({DoctorMode mode = DoctorMode.deep});

  /// Stops admission, drains/cancels, releases handles and ownership.
  /// Idempotent.
  Future<void> close();
}
