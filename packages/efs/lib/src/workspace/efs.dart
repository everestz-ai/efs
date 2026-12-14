// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

/// The public `Efs` entry point and the workspace implementation.
///
/// `Efs.open` performs bare-mode open/bootstrap on the caller's isolate
/// (see `src/db/database.dart` for the Phase 2 actor scope; single-owner
/// fencing + startup sweep are implemented there).
/// KV/TTL/CAS, atomic batches, and watch (Phase 5) are implemented by
/// the engines in `src/kv/engine.dart`, `src/workspace/batch.dart`, and
/// `src/workspace/watch.dart`, sharing one connection and one watch
/// hub per opened database. The filesystem engine (Phases 3-4) in
/// `src/fs/engine.dart` and the audit engine (Phase 6) in
/// `src/audit/engine.dart` share the same connection and hub. The
/// snapshot surface implements bare-mode capture/restore-to-file and
/// managed catalog operations (`src/snapshot/engine.dart`,
/// `src/snapshot/repository.dart`), including copy-on-write checkout
/// forks.
library;

import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../audit/audit.dart';
import '../audit/engine.dart';
import '../db/database.dart';
import '../db/system_database.dart';
import '../db/txn.dart';
import '../db/verify.dart';
import '../errors.dart';
import '../events.dart';
import '../fs/engine.dart';
import '../fs/types.dart';
import '../kv/engine.dart';
import '../kv/kv.dart';
import '../snapshot/engine.dart';
import '../snapshot/repository.dart';
import '../snapshot/snapshot.dart';
import 'batch.dart';
import 'watch.dart';
import 'workspace.dart';

String _randomHex(int byteCount) {
  final random = Random.secure();
  final buffer = StringBuffer();
  for (var i = 0; i < byteCount; i++) {
    buffer.write(random.nextInt(256).toRadixString(16).padLeft(2, '0'));
  }
  return buffer.toString();
}

/// Entry point for opening Efs workspaces (plan §8).
final class Efs {
  Efs._(this._database, this._openOptions, {this._repository});

  ManagedDatabase _database;
  final OpenOptions _openOptions;
  final ManagedRepository? _repository;

  // Engine set for the current generation. Replaced wholesale by a
  // managed restore's generation switch; Workspace objects obtained
  // before the switch keep the (now closed) old engine set and fail
  // stale, which is exactly the restore fencing contract (§9).
  late FsEngine _fsEngine;
  late KvEngine _kvEngine;
  late EventFeed _feed;
  late BatchEngine _batchEngine;
  late AuditEngine _auditEngine;
  late SnapshotEngine _snapshotEngine;

  /// Repository context when this handle was opened via
  /// [openWorkspace]; null for bare-mode handles.
  ManagedRepository? get repository => _repository;

  /// Reads the COW branch descriptor (`efs_branch singleton`), or
  /// null for dense workspaces.
  static ({String snapshotId, String digest})? _readBranchInfo(
    Database db,
  ) {
    try {
      final rows = db.select(
        'SELECT base_snapshot_id, base_digest FROM efs_branch '
        'WHERE singleton = 1',
      );
      if (rows.isEmpty) return null;
      return (
        snapshotId: rows.first['base_snapshot_id'] as String,
        digest: rows.first['base_digest'] as String,
      );
    } on SqliteException {
      return null; // table absent (pre-v2 shape): treated dense
    }
  }

  /// Builds (or rebuilds, after a generation switch) the engine set
  /// over [database], running dead-owner audit recovery when this
  /// handle acquired writable ownership. For COW generations this
  /// resolves and digest-verifies the immutable base artifact and
  /// opens it read-only for inherited-chunk resolution (Phase 9).
  Future<void> _attach(
    ManagedDatabase database, {
    ManagedRepository? repository,
  }) async {
    final kvEngine = KvEngine(database);
    final auditEngine = AuditEngine(
      database,
      policy: _openOptions.auditRedaction,
      ownerId: database.ownerId,
      diagnostics: _openOptions.diagnostics,
    );
    if (!database.info.readOnly && database.info.path != ':memory:') {
      // Fencing (in ManagedDatabase.open) proved the former owner is
      // gone; pending audit records of any other owner are interrupted.
      auditEngine.recoverInterruptedRuns();
    }
    // COW base resolution: a branch row means inherited content lives
    // in a sealed snapshot artifact that must exist and match the
    // recorded digest before any read resolves through it.
    ManagedDatabase? baseManaged;
    Database? baseDb;
    final branch = _readBranchInfo(database.database);
    if (branch != null) {
      final String basePath;
      if (repository != null) {
        final head = repository.headGeneration(database.info.workspaceId);
        if (head.baseSnapshotId != branch.snapshotId) {
          throw const EfsException(
            EfsErrorCode.corrupt,
            'COW branch does not match the catalog generation base',
          );
        }
        final row = repository.snapshotById(branch.snapshotId);
        if (row == null) {
          throw const EfsException(
            EfsErrorCode.corrupt,
            'COW base snapshot is not in the repository catalog',
          );
        }
        basePath = repository.snapshotPath(row.fileName);
      } else {
        basePath = p.normalize(
          p.join(
            p.dirname(database.info.path),
            '..',
            'snapshots',
            '${branch.snapshotId}.db',
          ),
        );
      }
      if (!File(basePath).existsSync()) {
        throw const EfsException(
          EfsErrorCode.corrupt,
          'COW base artifact is missing',
        );
      }
      final digest = (await sha256.bind(File(basePath).openRead()).first)
          .toString();
      if (digest != branch.digest) {
        throw const EfsException(
          EfsErrorCode.corrupt,
          'COW base artifact digest mismatch',
        );
      }
      baseManaged = ManagedDatabase.open(
        basePath,
        const OpenOptions(readOnly: true),
      );
      if (_readBranchInfo(baseManaged.database) != null) {
        baseManaged.close();
        throw const EfsException(
          EfsErrorCode.corrupt,
          'COW base is itself a branch (chained bases unsupported)',
        );
      }
      baseDb = baseManaged.database;
    }
    final fsEngine = FsEngine(
      db: database.database,
      info: database.info,
      onCommitted: kvEngine.hub.publish,
      ownerId: database.ownerId,
      baseDatabase: baseDb,
      onCloseBase: baseManaged?.close,
    );
    _database = database;
    _kvEngine = kvEngine;
    _auditEngine = auditEngine;
    _fsEngine = fsEngine;
    _feed = EventFeed(database, kvEngine.hub);
    _batchEngine = BatchEngine(database, kvEngine, fsEngine, auditEngine);
    _snapshotEngine = SnapshotEngine(
      database,
      fsEngine: fsEngine,
      kvEngine: kvEngine,
      repository: repository,
      onGenerationSwitched: repository == null ? null : _switchGeneration,
    );
  }

  /// Managed restore hook: closes the old generation (its handles go
  /// stale) and re-attaches this handle to the new generation file.
  Future<void> _switchGeneration(String newGenerationPath) async {
    final oldFs = _fsEngine;
    final oldDatabase = _database;
    final database = ManagedDatabase.open(newGenerationPath, _openOptions);
    oldFs.close();
    oldDatabase.close();
    await _attach(database, repository: _repository);
  }

  /// Opens (or, with `OpenOptions.create`, creates) the bare-mode
  /// database at host [path].
  ///
  /// Writable file-backed opens take single-owner fencing via the
  /// `<db>.owner` control file (Phase 2 slice, ADR-003): a second
  /// writer fails with `busy`. The connection still lives on the
  /// caller's isolate (writer actor is a later Phase 2 step).
  static Future<Efs> open(
    String path, [
    OpenOptions options = const OpenOptions(),
  ]) async {
    final database = ManagedDatabase.open(path, options);
    final efs = Efs._(database, options);
    try {
      await efs._attach(database);
    } on Object {
      database.close();
      rethrow;
    }
    return efs;
  }

  /// Opens a workspace from a managed repository directory
  /// (Phase 8b). [workspaceId] resolves by catalog id or by name.
  ///
  /// With `OpenOptions.create`, a missing workspace is created: its
  /// first generation is bootstrapped and the catalog adopts that
  /// database's `efs_space.workspace_id` as the catalog id, with
  /// [workspaceId] stored as the workspace name. Reopening resolves
  /// the catalog head generation and fencing applies to it as usual.
  static Future<Efs> openWorkspace(
    String repositoryPath,
    String workspaceId, [
    OpenOptions options = const OpenOptions(),
  ]) async {
    if (repositoryPath.isEmpty) {
      throw ArgumentError.value(
        repositoryPath,
        'repository',
        'must not be empty',
      );
    }
    if (workspaceId.isEmpty) {
      throw ArgumentError.value(
        workspaceId,
        'workspaceId',
        'must not be empty',
      );
    }
    SystemSqlite.loaded.requireSupported();
    final repository = ManagedRepository(repositoryPath);
    repository.ensureLayout(create: options.create);

    var row = repository.findWorkspace(
      workspaceId,
      readOnly: options.readOnly,
    );
    if (row == null) {
      if (!options.create || options.readOnly) {
        throw const EfsException(
          EfsErrorCode.notFound,
          'workspace not found in repository',
        );
      }
      final generationId = _randomHex(16);
      final generationPath = repository.generationPath('$generationId.db');
      final bootstrapped = ManagedDatabase.open(
        generationPath,
        OpenOptions(
          create: true,
          durability: options.durability,
          diagnostics: options.diagnostics,
        ),
      );
      final catalogId = bootstrapped.info.workspaceId;
      bootstrapped.close();
      repository.insertWorkspaceWithGeneration(
        workspaceId: catalogId,
        name: workspaceId,
        generationId: generationId,
        createdUs: DateTime.now().toUtc().microsecondsSinceEpoch,
      );
      row = (id: catalogId, name: workspaceId);
    }

    final head = repository.headGeneration(row.id);
    final generationPath = repository.generationPath(head.fileName);
    final database = ManagedDatabase.open(generationPath, options);
    if (database.info.workspaceId != row.id) {
      database.close();
      throw const EfsException(
        EfsErrorCode.corrupt,
        'generation workspace_id does not match the catalog',
      );
    }
    final efs = Efs._(database, options, repository: repository);
    try {
      await efs._attach(database, repository: repository);
    } on Object {
      database.close();
      rethrow;
    }
    return efs;
  }

  /// Returns the workspace bound to [grant].
  ///
  /// Throws `permissionDenied` when the grant was issued for another
  /// workspace. Capability enforcement per-operation lands with the
  /// Phase 2 owner.
  Workspace workspace(WorkspaceGrant grant) {
    if (grant.workspaceId != _database.info.workspaceId) {
      throw const EfsException(
        EfsErrorCode.permissionDenied,
        'grant was issued for a different workspace',
      );
    }
    return _WorkspaceImpl(
      _database,
      _fsEngine,
      _kvEngine,
      _feed,
      _batchEngine,
      _auditEngine,
      _snapshotEngine,
      grant,
    );
  }

  /// Validated-reconstruction import (Phase 8c): builds a fresh
  /// managed workspace at [destinationPath] from the portable
  /// `spec-0.4` database at [sourcePath] and opens it. Source DDL is
  /// never executed; unknown/overlay/encrypted sources are refused
  /// with actionable errors. See [ImportReport] for dispositions
  /// (sparse holes materialized, SDK-dialect pending rows skipped).
  static Future<({Efs efs, ImportReport report})> importDatabase(
    String sourcePath,
    String destinationPath,
  ) async {
    final report = await importPortableInto(sourcePath, destinationPath);
    final efs = await Efs.open(destinationPath);
    return (efs: efs, report: report);
  }

  /// Identity/configuration observed at open. See [WorkspaceInfo].
  WorkspaceInfo get info => _database.info;

  /// Closes the underlying database. Idempotent. The [Workspace]
  /// returned by [workspace] becomes unusable for operations.
  Future<void> close() async {
    _fsEngine.close();
    _database.close();
  }
}

/// Bare-mode workspace bound to one grant: FS/KV/audit/batches/watch
/// are real (Phases 3-6 engines, capability-checked per operation);
/// snapshots implement bare-mode capture/restore (Phase 8a) with the
/// managed catalog surface still phase-gated.
final class _WorkspaceImpl implements Workspace {
  _WorkspaceImpl(
    this._database,
    this._fsEngine,
    this._kvEngine,
    this._feed,
    this._batchEngine,
    this._auditEngine,
    this._snapshotEngine,
    this._grant,
  );

  final ManagedDatabase _database;
  final FsEngine _fsEngine;
  final KvEngine _kvEngine;
  final EventFeed _feed;
  final BatchEngine _batchEngine;
  final AuditEngine _auditEngine;
  final SnapshotEngine _snapshotEngine;
  final WorkspaceGrant _grant;

  void _require(Capability capability) {
    if (!_grant.can(capability)) {
      throw const EfsException(
        EfsErrorCode.permissionDenied,
        'grant does not permit this operation',
      );
    }
  }

  @override
  VirtualFileSystem get fs => CapabilityFileSystem(_fsEngine, _require);

  @override
  KvNamespace get kv =>
      KvNamespaceImpl(_kvEngine, _feed, defaultKvNamespace, _require);

  @override
  KvNamespace namespace(String name) =>
      KvNamespaceImpl(_kvEngine, _feed, name, _require);

  @override
  ToolAudit get audit => CapabilityToolAudit(_auditEngine, _require);

  @override
  Snapshots get snapshots => CapabilitySnapshots(_snapshotEngine, _require);

  @override
  String get workspaceId => _database.info.workspaceId;

  @override
  String get epoch => _database.isClosed
      ? _database.info.epoch
      : readSpace(_database.database).epoch;

  @override
  int get revision => _database.isClosed
      ? _database.info.revision
      : readSpace(_database.database).revision;

  @override
  Future<CommitResult> commit(WriteBatch batch, {String? requestId}) async {
    // Capability follows command kinds: FS/KV commands need mutate,
    // audit lifecycle commands need audit; an empty (precondition-only)
    // commit is a read of committed state.
    if (batch.commands.isEmpty) {
      _require(Capability.read);
    } else {
      var needsMutate = false;
      var needsAudit = false;
      for (final command in batch.commands) {
        switch (command) {
          case AuditBeginRunCommand() ||
              AuditBeginCallCommand() ||
              AuditFinishCallCommand() ||
              AuditEndRunCommand():
            needsAudit = true;
          default:
            needsMutate = true;
        }
      }
      if (needsMutate) _require(Capability.mutate);
      if (needsAudit) _require(Capability.audit);
    }
    return _batchEngine.commit(batch, requestId: requestId);
  }

  @override
  Stream<ChangeEvent> watch(EventCursor cursor, {ChangeFilter? filter}) {
    _require(Capability.read);
    return _feed.watch(cursor, filter: filter);
  }

  @override
  Future<DoctorReport> doctor({DoctorMode mode = DoctorMode.deep}) async {
    _require(Capability.read);
    if (_database.isClosed) {
      throw const EfsException(
        EfsErrorCode.cancelled,
        'operation on a closed workspace',
      );
    }
    return runReadTxn(
      _database.database,
      () => runDoctor(
        _database.database,
        mode: mode,
        cow: _fsEngine.isCow,
      ),
    );
  }

  @override
  Future<void> close() async {
    _fsEngine.close();
    _database.close();
  }
}
