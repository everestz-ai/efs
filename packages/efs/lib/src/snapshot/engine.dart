// Copyright 2026 the everestz

/// Bare-mode snapshot engine.
///
/// Capture: a dedicated read-only connection opens a read transaction
/// and pins the boundary (workspace revision + epoch + audit
/// high-water) *before* the online backup copies. Because the backup
/// reads through that pinned snapshot (verified against the bundled
/// SQLite: post-pin commits are excluded), writers keep committing
/// without leaking into the artifact. The copy is then sealed in a
/// private temp file — stage subtrees, handle-only (nlink-0) inodes,
/// and request receipts are removed — boundary-checked against the
/// pin, doctor-validated, journal-converted to a standalone file,
/// digested, and atomically renamed into place. Nothing here ever
/// overwrites an open or existing file.
///
/// Restore-to-file builds a new workspace file from an artifact:
/// snapshot FS/KV + this workspace's current audit history (copied
/// table-for-table), a fresh generation epoch, a reset event feed,
/// and one appended `workspace.restore` event. The managed catalog
/// surface still reports `unsupported` from this engine.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:efs/src/db/database.dart';
import 'package:efs/src/db/schema.dart';
import 'package:efs/src/db/system_database.dart';
import 'package:efs/src/db/txn.dart';
import 'package:efs/src/db/verify.dart';
import 'package:efs/src/errors.dart';
import 'package:efs/src/events.dart';
import 'package:efs/src/fs/chunks.dart';
import 'package:efs/src/fs/engine.dart';
import 'package:efs/src/fs/types.dart';
import 'package:efs/src/kv/engine.dart';
import 'package:efs/src/kv/kv.dart';
import 'package:efs/src/snapshot/repository.dart';
import 'package:efs/src/snapshot/snapshot.dart';
import 'package:efs/src/workspace/efs.dart';
import 'package:efs/src/workspace/workspace.dart';
import 'package:path/path.dart' as p;

String _randomHex(int byteCount) {
  final random = Random.secure();
  final buffer = StringBuffer();
  for (var i = 0; i < byteCount; i++) {
    buffer.write(random.nextInt(256).toRadixString(16).padLeft(2, '0'));
  }
  return buffer.toString();
}

/// Canonical host path for equality checks (absolute, normalized,
/// symlink-resolved when the path exists).
String _canonical(String path) {
  var absolute = p.absolute(path);
  try {
    if (FileSystemEntity.typeSync(absolute, followLinks: false) !=
        FileSystemEntityType.notFound) {
      absolute = File(absolute).resolveSymbolicLinksSync();
    }
  } on FileSystemException {
    // Fall back to the lexical form.
  }
  return p.normalize(absolute);
}

Future<({String digest, int byteSize})> _digestFile(String path) async {
  final digest = await sha256.bind(File(path).openRead()).first;
  return (digest: digest.toString(), byteSize: File(path).lengthSync());
}

Future<void> _fsyncFile(String path) async {
  final raf = await File(path).open(mode: FileMode.append);
  try {
    await raf.flush();
  } finally {
    await raf.close();
  }
}

void _deleteQuietly(String path) {
  for (final suffix in ['', '-wal', '-shm', '-journal']) {
    try {
      File('$path$suffix').deleteSync();
    } on FileSystemException {
      // Best effort: temp cleanup only.
    }
  }
}

/// Canonical KV value encoding for diff comparison (map keys sorted;
/// binary values tagged so they cannot collide with JSON arrays).
String _canonicalValue(Object? value) {
  if (value is Uint8List) return 'bin:${base64Encode(value)}';
  return _canonicalJson(value);
}

String _canonicalJson(Object? value) => switch (value) {
  null => 'null',
  bool() || int() || double() || String() => jsonEncode(value),
  List() => '[${value.map(_canonicalJson).join(',')}]',
  Map() => _canonicalMap(value),
  _ => jsonEncode('$value'),
};

String _canonicalMap<K, V>(Map<K, V> value) {
  final keys = [for (final key in value.keys) '$key']..sort();
  final entries = [
    for (final key in keys) '${jsonEncode(key)}:${_canonicalJson(value[key])}',
  ];
  return '{${entries.join(',')}}';
}

typedef _ScannedEntry = ({
  FileType type,
  int size,
  String? hash,
  String? linkTarget,
  int mode,
  int uid,
  int gid,
  DateTime modified,
});

typedef _ScannedKv = ({String encoded, DateTime? expiresAt});

/// Bounded whole-tree scan for diff: streams file contents through
/// SHA-256 in engine windows (never whole-file loads).
Future<Map<String, _ScannedEntry>> _scanTree(VirtualFileSystem fs) async {
  final result = <String, _ScannedEntry>{};
  var nodes = 0;
  Future<void> walk(String dirPath) async {
    String? cursor;
    while (true) {
      final page = await fs.list(dirPath, cursor: cursor, limit: 1000);
      for (final entry in page.entries) {
        if (++nodes > 100000) {
          throw const EfsException(
            EfsErrorCode.quotaExceeded,
            'diff exceeds the node budget',
          );
        }
        final path = dirPath == '/'
            ? '/${entry.name}'
            : '$dirPath/${entry.name}';
        final stat = await fs.lstat(path);
        String? hash;
        String? linkTarget;
        if (stat.type == FileType.regular) {
          hash = (await sha256.bind(fs.openRead(path)).first).toString();
        } else if (stat.type == FileType.symlink) {
          linkTarget = await fs.readLink(path);
        }
        result[path] = (
          type: stat.type,
          size: stat.size,
          hash: hash,
          linkTarget: linkTarget,
          mode: stat.mode,
          uid: stat.uid,
          gid: stat.gid,
          modified: stat.modified,
        );
        if (entry.type == FileType.directory) {
          await walk(path);
        }
      }
      cursor = page.nextCursor;
      if (cursor == null) return;
    }
  }

  await walk('/');
  return result;
}

int _auditHighWater(Database db) {
  final rows = db.select(
    'SELECT COALESCE(MAX(seq), 0) AS n FROM efs_audit_order',
  );
  return rows.first['n']! as int;
}

void _deleteWhereIn(Database db, String table, String column, Set<int> ids) {
  final list = ids.toList();
  for (var start = 0; start < list.length; start += 500) {
    final chunk = list.sublist(start, min(start + 500, list.length));
    final marks = List.filled(chunk.length, '?').join(',');
    db.execute('DELETE FROM $table WHERE $column IN ($marks)', chunk);
  }
}

/// Seal-time cleanup inside a copied database: remove stage
/// subtrees, then remaining nlink-0 inodes (handle-pinned at capture —
/// snapshot views exclude them), then request receipts. One
/// transaction; no revision bump, no events. Caller owns the
/// connection; the database must not be inside a transaction.
void _sealDatabase(Database db) {
  db.execute('BEGIN IMMEDIATE');
  try {
    // Collect stage subtrees (roots + everything reachable below).
    final stageRoots = <int>{
      for (final row in db.select('SELECT root_ino FROM efs_stage'))
        row['root_ino']! as int,
    };
    if (stageRoots.isNotEmpty) {
      final sub = <int>{};
      final collected = db
          .select(
            'WITH RECURSIVE sub(ino) AS ( '
            'SELECT root_ino FROM efs_stage '
            'UNION '
            'SELECT d.ino FROM fs_dentry d JOIN sub s '
            'ON d.parent_ino = s.ino '
            ') SELECT ino FROM sub',
          )
          .map((row) => row['ino']! as int)
          .toSet();
      sub.addAll(collected);
      // Stage rows reference their roots (FK): remove them before the
      // inodes they point at.
      db.execute('DELETE FROM efs_stage');
      _deleteWhereIn(db, 'fs_dentry', 'ino', sub);
      _deleteWhereIn(db, 'fs_dentry', 'parent_ino', sub);
      _deleteWhereIn(db, 'fs_data', 'ino', sub);
      _deleteWhereIn(db, 'fs_symlink', 'ino', sub);
      _deleteWhereIn(db, 'efs_inode_rev', 'ino', sub);
      _deleteWhereIn(db, 'fs_inode', 'ino', sub);
    }
    db.execute('DELETE FROM efs_stage');
    // Handle-only inodes (nlink 0 and unstaged) never appear in views.
    final orphaned = <int>{
      for (final row in db.select('SELECT ino FROM fs_inode WHERE nlink = 0'))
        row['ino']! as int,
    };
    if (orphaned.isNotEmpty) {
      _deleteWhereIn(db, 'fs_data', 'ino', orphaned);
      _deleteWhereIn(db, 'fs_symlink', 'ino', orphaned);
      _deleteWhereIn(db, 'efs_inode_rev', 'ino', orphaned);
      _deleteWhereIn(db, 'fs_inode', 'ino', orphaned);
    }
    db
      ..execute('DELETE FROM efs_request_receipt')
      ..execute('COMMIT');
  } on Object {
    try {
      db.execute('ROLLBACK');
    } on SqliteException {
      // Connection-level failure; original error propagates.
    }
    rethrow;
  }
}

/// Materializes a COW branch copy into a standalone dense database
///: copies every inherited chunk
/// missing locally from [baseDb] (clamped to each `inherit_bytes`),
/// then drops the branch descriptors.
void _materializeCow(Database destDb, Database baseDb, int chunkSize) {
  final refs = destDb.select(
    'SELECT ino, base_ino, inherit_bytes FROM efs_content_ref',
  );
  if (refs.isEmpty) return;
  destDb.execute('BEGIN IMMEDIATE');
  try {
    for (final row in refs) {
      final ino = row['ino']! as int;
      final baseIno = row['base_ino']! as int;
      final inherit = row['inherit_bytes']! as int;
      final chunkCount = inherit == 0
          ? 0
          : (inherit + chunkSize - 1) ~/ chunkSize;
      for (var idx = 0; idx < chunkCount; idx++) {
        final exists = destDb.select(
          'SELECT 1 FROM fs_data WHERE ino = ? AND chunk_index = ?',
          [ino, idx],
        );
        if (exists.isNotEmpty) continue;
        final baseChunk = readChunk(baseDb, baseIno, idx);
        if (baseChunk == null) continue;
        final remaining = inherit - idx * chunkSize;
        destDb.execute(
          'INSERT INTO fs_data(ino, chunk_index, data) VALUES (?, ?, ?)',
          [
            ino,
            idx,
            if (remaining < baseChunk.length)
              Uint8List.sublistView(baseChunk, 0, remaining)
            else
              baseChunk,
          ],
        );
      }
    }
    destDb
      ..execute('DELETE FROM efs_content_ref')
      ..execute('DELETE FROM efs_branch')
      ..execute(
        "UPDATE efs_space SET profile = 'dense' WHERE singleton = 1",
      )
      ..execute('COMMIT');
  } on Object {
    try {
      destDb.execute('ROLLBACK');
    } on SqliteException {
      // Best-effort rollback; the original error propagates.
    }
    rethrow;
  }
}

/// Snapshot engine over the managed connection: bare-mode capture/
/// restore plus managed-repository catalog operations
/// when a [ManagedRepository] is attached.
final class SnapshotEngine implements Snapshots {
  /// Creates a snapshot engine over one managed connection.
  new(
    this._database, {
    this._fsEngine,
    this._kvEngine,
    this._repository,
    this._onGenerationSwitched,
  });

  final ManagedDatabase _database;
  final FsEngine? _fsEngine;
  final KvEngine? _kvEngine;
  final ManagedRepository? _repository;
  final Future<void> Function(String generationPath)? _onGenerationSwitched;

  String get _workspaceId => _database.info.workspaceId;

  ManagedRepository get _repo {
    final repository = _repository;
    if (repository == null) {
      throw const EfsException.unsupported(
        'managed snapshots require a repository workspace '
        '(Efs.openWorkspace); bare-mode capture is createToFile',
      );
    }
    return repository;
  }

  /// Managed restore fencing: open handles, in-flight
  /// stages, or pending audit runs/calls make the workspace `busy`.
  void _assertSettled() {
    if (_fsEngine?.hasOpenHandles ?? false) {
      throw const EfsException(
        EfsErrorCode.busy,
        'workspace has open file handles',
      );
    }
    final db = _database.database;
    final staged = db.select('SELECT COUNT(*) AS n FROM efs_stage');
    if ((staged.first['n']! as int) > 0) {
      throw const EfsException(
        EfsErrorCode.busy,
        'workspace has in-flight staged writes',
      );
    }
    final pendingRuns = db.select(
      'SELECT COUNT(*) AS n FROM efs_run r WHERE NOT EXISTS '
      '(SELECT 1 FROM efs_run_end e WHERE e.run_id = r.id)',
    );
    final pendingCalls = db.select(
      'SELECT COUNT(*) AS n FROM efs_call c WHERE NOT EXISTS '
      '(SELECT 1 FROM efs_call_end e WHERE e.call_id = c.id)',
    );
    if ((pendingRuns.first['n']! as int) > 0 ||
        (pendingCalls.first['n']! as int) > 0) {
      throw const EfsException(
        EfsErrorCode.busy,
        'workspace has active audit runs or calls',
      );
    }
  }

  void _validateCatalogName(String name, String what) {
    if (name.isEmpty || name.contains('\u0000')) {
      throw ArgumentError.value(name, what, 'must be non-empty, no NUL');
    }
    if (utf8.encode(name).length > 512) {
      throw ArgumentError.value(name, what, 'exceeds 512 UTF-8 bytes');
    }
  }

  void _checkOpen() {
    if (_database.isClosed) {
      throw const EfsException(
        EfsErrorCode.cancelled,
        'operation on a closed workspace',
      );
    }
  }

  void _checkFileBacked() {
    if (_database.info.path == ':memory:') {
      throw const EfsException.unsupported(
        'bare snapshots require a file-backed workspace',
      );
    }
  }

  String _tempSiblingFor(String destPath) =>
      '$destPath.partial-${_randomHex(8)}';

  void _ensureParentDir(String destPath) {
    final parent = p.dirname(p.absolute(destPath));
    if (parent.isNotEmpty) {
      Directory(parent).createSync(recursive: true);
    }
  }

  /// Publishes [tempPath] (already sealed + closed) at [destPath]:
  /// fsync, recheck absence, rename. Deletes temp on any failure.
  Future<({String digest, int byteSize})> _publish(
    String tempPath,
    String destPath,
  ) async {
    try {
      await _fsyncFile(tempPath);
      final sealed = await _digestFile(tempPath);
      if (File(destPath).existsSync()) {
        throw const EfsException(
          EfsErrorCode.alreadyExists,
          'destination already exists',
        );
      }
      File(tempPath).renameSync(destPath);
      return sealed;
    } on Object {
      _deleteQuietly(tempPath);
      rethrow;
    }
  }

  @override
  Future<SnapshotArtifact> createToFile(String path) async {
    _checkOpen();
    _checkFileBacked();
    if (path.isEmpty) {
      throw ArgumentError.value(path, 'path', 'must not be empty');
    }
    final currentPath = _database.info.path;
    if (_canonical(path) == _canonical(currentPath)) {
      throw const EfsException(
        EfsErrorCode.invalidPath,
        'snapshot destination is the live workspace file',
      );
    }
    if (File(path).existsSync()) {
      throw const EfsException(
        EfsErrorCode.alreadyExists,
        'destination already exists',
      );
    }
    _ensureParentDir(path);
    return await _captureTo(path);
  }

  /// Capture core shared by bare and managed paths. [path] must not
  /// exist and its parent must exist.
  Future<SnapshotArtifact> _captureTo(String path) async {
    final currentPath = _database.info.path;
    const maxAttempts = 3;
    for (var attempt = 0; attempt < maxAttempts; attempt++) {
      final tempPath = _tempSiblingFor(path);
      Database? aux;
      Database? destDb;
      try {
        // Pin the boundary on a dedicated read connection.
        aux = Database.open(currentPath, mode: OpenMode.readOnly)
          ..execute('PRAGMA busy_timeout = 5000')
          ..execute('BEGIN');
        final pinnedSpace = readSpace(aux);
        final pinnedAudit = _auditHighWater(aux);
        final capturedAt = DateTime.fromMicrosecondsSinceEpoch(
          nowUs(),
          isUtc: true,
        );

        destDb = Database.open(tempPath)..execute('PRAGMA foreign_keys = ON');
        // Single-step copy through the pinned read snapshot.
        await aux.backupTo(destDb);
        try {
          aux.execute('ROLLBACK');
        } on SqliteException {
          // Already finished; closing releases the snapshot anyway.
        }
        aux.close();
        aux = null;

        // Boundary check: the backup must reflect the pin exactly.
        final copiedSpace = readSpace(destDb);
        if (copiedSpace.revision != pinnedSpace.revision ||
            copiedSpace.epoch != pinnedSpace.epoch ||
            _auditHighWater(destDb) != pinnedAudit) {
          destDb.close();
          destDb = null;
          _deleteQuietly(tempPath);
          continue; // boundary moved during backup; re-pin and retry
        }

        // COW branches flatten at capture: the artifact must be a
        // standalone dense database.
        final fsEngine = _fsEngine;
        if (fsEngine != null && fsEngine.isCow) {
          _materializeCow(
            destDb,
            fsEngine.baseDatabase!,
            _database.info.chunkSize,
          );
        }
        _sealDatabase(destDb);
        final report = runDoctor(destDb);
        if (!report.ok) {
          throw const EfsException(
            EfsErrorCode.corrupt,
            'sealed snapshot failed verification',
          );
        }
        destDb
          ..execute('PRAGMA journal_mode = DELETE')
          ..close();
        destDb = null;

        final sealed = await _publish(tempPath, path);
        return SnapshotArtifact(
          path: path,
          sourceEpoch: pinnedSpace.epoch,
          sourceRevision: pinnedSpace.revision,
          auditSeq: pinnedAudit,
          capturedAt: capturedAt,
          byteSize: sealed.byteSize,
          digest: sealed.digest,
        );
      } on SqliteException catch (error) {
        _deleteQuietly(tempPath);
        throw ioErrorFrom(error);
      } on Object {
        _deleteQuietly(tempPath);
        rethrow;
      } finally {
        aux?.close();
        destDb?.close();
      }
    }
    throw const EfsException(
      EfsErrorCode.busy,
      'snapshot boundary kept moving during capture; retry',
    );
  }

  @override
  Future<SnapshotArtifact> restoreToFile(
    String snapshotPath,
    String destinationPath,
  ) async {
    _checkOpen();
    _checkFileBacked();
    if (snapshotPath.isEmpty) {
      throw ArgumentError.value(
        snapshotPath,
        'snapshotPath',
        'must not be empty',
      );
    }
    if (destinationPath.isEmpty) {
      throw ArgumentError.value(
        destinationPath,
        'destinationPath',
        'must not be empty',
      );
    }
    if (_database.info.readOnly) {
      throw const EfsException(
        EfsErrorCode.readOnly,
        'restoreToFile requires a writable workspace handle',
      );
    }
    final currentPath = _database.info.path;
    final canonicalSnapshot = _canonical(snapshotPath);
    if (canonicalSnapshot == _canonical(currentPath)) {
      throw const EfsException(
        EfsErrorCode.invalidPath,
        'snapshot artifact is the live workspace file',
      );
    }
    if (canonicalSnapshot == _canonical(destinationPath)) {
      throw const EfsException(
        EfsErrorCode.invalidPath,
        'restore destination is the snapshot artifact',
      );
    }
    if (File(destinationPath).existsSync()) {
      throw const EfsException(
        EfsErrorCode.alreadyExists,
        'destination already exists',
      );
    }
    if (!File(snapshotPath).existsSync()) {
      throw const EfsException(
        EfsErrorCode.notFound,
        'snapshot artifact does not exist',
      );
    }
    _ensureParentDir(destinationPath);
    final built = await _buildRestoredFile(
      snapshotPath: snapshotPath,
      destinationPath: destinationPath,
      preserveCurrentAudit: true,
      targetWorkspaceId: _workspaceId,
      eventKind: 'workspace.restore',
    );
    return SnapshotArtifact(
      path: destinationPath,
      sourceEpoch: built.epoch,
      sourceRevision: built.revision,
      auditSeq: built.auditSeq,
      capturedAt: built.startedAt,
      byteSize: built.byteSize,
      digest: built.digest,
    );
  }

  /// Shared restore builder: verifies the artifact, builds the new
  /// file at [destinationPath] (temp sibling + publish) with a fresh
  /// epoch and `targetWorkspaceId`, resets the event feed, and
  /// appends one [eventKind] event. With [preserveCurrentAudit] the
  /// current workspace's audit history replaces the artifact's.
  Future<
    ({
      String epoch,
      int revision,
      int auditSeq,
      String digest,
      int byteSize,
      DateTime startedAt,
    })
  >
  _buildRestoredFile({
    required String snapshotPath,
    required String destinationPath,
    required bool preserveCurrentAudit,
    required String targetWorkspaceId,
    required String eventKind,
    ({String snapshotId, String digest})? cowBase,
  }) async {
    final currentPath = _database.info.path;
    final startedAt = DateTime.fromMicrosecondsSinceEpoch(nowUs(), isUtc: true);
    final snapshotSealed = await _digestFile(snapshotPath);

    // Verify the artifact before building anything from it.
    final artifact = ManagedDatabase.open(
      snapshotPath,
      const OpenOptions(readOnly: true),
    );
    Database? destDb;
    final tempPath = _tempSiblingFor(destinationPath);
    try {
      final artifactReport = runDoctor(
        artifact.database,
      );
      if (!artifactReport.ok) {
        throw const EfsException(
          EfsErrorCode.corrupt,
          'snapshot artifact failed verification',
        );
      }
      final artifactSpace = readSpace(artifact.database);
      if (artifactSpace.workspaceId != _database.info.workspaceId) {
        throw const EfsException(
          EfsErrorCode.unsupportedFormat,
          'snapshot artifact belongs to a different workspace',
        );
      }
      final artifactEventFloor = artifactSpace.eventFloor;
      final artifactMaxEvent = maxEventSeq(artifact.database);

      destDb = Database.open(tempPath)
        ..execute('PRAGMA busy_timeout = 5000')
        // FKs off during the cross-database audit copy (insert order
        // across parent/child tables is not topological); the deep
        // doctor pass below re-validates every reference.
        ..execute('PRAGMA foreign_keys = OFF');
      // The sealed artifact is immutable during the single-step copy.
      await artifact.database.backupTo(destDb);
      _sealDatabase(destDb);

      if (cowBase != null) {
        // COW fork: metadata/KV/audit stay eager copies;
        // content stays in the immutable base artifact. Strip local
        // chunks and VACUUM so branch disk is proportional to
        // metadata, not file bytes.
        destDb.execute('BEGIN IMMEDIATE');
        try {
          destDb
            ..execute(
              'INSERT INTO efs_branch(singleton, base_snapshot_id, '
              'base_digest) VALUES (1, ?, ?)',
              [cowBase.snapshotId, cowBase.digest],
            )
            ..execute(
              'INSERT INTO efs_content_ref(ino, base_ino, inherit_bytes) '
              'SELECT ino, ino, size FROM fs_inode '
              'WHERE (mode & 61440) = 32768',
            )
            ..execute(
              "UPDATE efs_space SET profile = 'cow' WHERE singleton = 1",
            )
            ..execute('DELETE FROM fs_data')
            ..execute('COMMIT');
        } on Object {
          try {
            destDb.execute('ROLLBACK');
          } on SqliteException {
            // Best-effort rollback; the original error propagates.
          }
          rethrow;
        }
        destDb.execute('VACUUM');
      }

      final newEpoch = _randomHex(16);
      var auditSeq = 0;
      final floor = artifactMaxEvent > artifactEventFloor
          ? artifactMaxEvent
          : artifactEventFloor;
      if (preserveCurrentAudit) {
        destDb.execute('ATTACH DATABASE ? AS src', [currentPath]);
        try {
          destDb.execute('BEGIN IMMEDIATE');
          try {
            // Read through src so the copy and the reported
            // high-water are the same committed boundary.
            final srcRows = destDb.select(
              'SELECT COALESCE(MAX(seq), 0) AS n FROM src.efs_audit_order',
            );
            auditSeq = srcRows.first['n']! as int;
            for (final table in [
              'efs_audit_change',
              'efs_call_end',
              'efs_call',
              'efs_run_end',
              'efs_run',
              'tool_calls',
              'efs_audit_order',
            ]) {
              destDb.execute('DELETE FROM $table');
            }
            destDb
              ..execute(
                'INSERT INTO efs_audit_order(seq) '
                'SELECT seq FROM src.efs_audit_order ORDER BY seq',
              )
              ..execute(
                'INSERT INTO tool_calls '
                '(id, name, parameters, result, error, started_at, '
                'completed_at, duration_ms) '
                'SELECT id, name, parameters, result, error, started_at, '
                'completed_at, duration_ms FROM src.tool_calls ORDER BY id',
              )
              ..execute(
                'INSERT INTO efs_run(id, owner_id, agent_id, session_id, '
                'parent_run_id, started_us, seq) '
                'SELECT id, owner_id, agent_id, session_id, parent_run_id, '
                'started_us, seq FROM src.efs_run',
              )
              ..execute(
                'INSERT INTO efs_run_end '
                '(run_id, status, ended_us, error_json, seq) '
                'SELECT run_id, status, ended_us, error_json, seq '
                'FROM src.efs_run_end',
              )
              ..execute(
                'INSERT INTO efs_call(id, run_id, parent_call_id, name, '
                'params_json, started_us, seq) '
                'SELECT id, run_id, parent_call_id, name, params_json, '
                'started_us, seq FROM src.efs_call',
              )
              ..execute(
                'INSERT INTO efs_call_end '
                '(call_id, status, ended_us, elapsed_us, result_json, '
                'error_json, usage_json, cost_minor_units, currency, '
                'portable_id, seq) '
                'SELECT call_id, status, ended_us, elapsed_us, result_json, '
                'error_json, usage_json, cost_minor_units, currency, '
                'portable_id, seq FROM src.efs_call_end',
              )
              ..execute(
                'INSERT INTO efs_audit_change '
                '(call_id, tx_id, ordinal, detail_json) '
                'SELECT call_id, tx_id, ordinal, detail_json '
                'FROM src.efs_audit_change',
              )
              // Fresh feed for the new generation: retain nothing from the
              // snapshot, advance the floor past everything it contained.
              ..execute('DELETE FROM efs_event')
              ..execute(
                'UPDATE efs_space SET epoch = ?, workspace_id = ?, '
                'event_floor = ? WHERE singleton = 1',
                [newEpoch, targetWorkspaceId, floor],
              )
              ..execute('COMMIT');
          } on Object {
            try {
              destDb.execute('ROLLBACK');
            } on SqliteException {
              // Best-effort rollback; the original error propagates.
            }
            rethrow;
          }
        } finally {
          destDb.execute('DETACH DATABASE src');
        }
      } else {
        // Exact checkout: the artifact's audit history stands; only
        // generation identity and the event feed are reset.
        destDb.execute('BEGIN IMMEDIATE');
        try {
          auditSeq = _auditHighWater(destDb);
          destDb
            ..execute('DELETE FROM efs_event')
            ..execute(
              'UPDATE efs_space SET epoch = ?, workspace_id = ?, '
              'event_floor = ? WHERE singleton = 1',
              [newEpoch, targetWorkspaceId, floor],
            )
            ..execute('COMMIT');
        } on Object {
          try {
            destDb.execute('ROLLBACK');
          } on SqliteException {
            // Best-effort rollback; the original error propagates.
          }
          rethrow;
        }
      }

      // One restore/checkout event in the new generation (bumps revision).
      final revision = runWriteTxn(destDb, (txn) {
        txn
          ..bumpRevision()
          ..insertEvent(
            domain: ChangeDomain.workspace,
            kind: eventKind,
            subject: 'sha256:${snapshotSealed.digest}',
          );
        return txn.revision;
      });

      final report = runDoctor(
        destDb,
        cow: cowBase != null,
      );
      if (!report.ok) {
        throw const EfsException(
          EfsErrorCode.corrupt,
          'restored workspace failed verification',
        );
      }
      destDb
        ..execute('PRAGMA journal_mode = DELETE')
        ..close();
      destDb = null;
      artifact.close();

      final sealed = await _publish(tempPath, destinationPath);
      return (
        epoch: newEpoch,
        revision: revision,
        auditSeq: auditSeq,
        digest: sealed.digest,
        byteSize: sealed.byteSize,
        startedAt: startedAt,
      );
    } on SqliteException catch (error) {
      _deleteQuietly(tempPath);
      throw ioErrorFrom(error);
    } on Object {
      _deleteQuietly(tempPath);
      rethrow;
    } finally {
      destDb?.close();
      artifact.close();
    }
  }

  // Managed-repository surface

  RepoSnapshot _resolveSnapshot(String ref) {
    // Workspace-scoped by id-or-name first; fall back to a global
    // by-id lookup so a COW fork can reference its base snapshot
    // (owned by the source workspace) for diff/openView/checkout.
    final row =
        _repo.findSnapshot(_workspaceId, ref) ?? _repo.snapshotById(ref);
    if (row == null) {
      throw EfsException(
        EfsErrorCode.notFound,
        'snapshot not found in repository catalog',
        path: ref,
      );
    }
    return row;
  }

  /// Catalog row → verified artifact file path (digest-checked).
  Future<String> _verifiedSnapshotFile(RepoSnapshot row) async {
    final path = _repo.snapshotPath(row.fileName);
    if (!File(path).existsSync()) {
      throw const EfsException(
        EfsErrorCode.corrupt,
        'snapshot artifact file is missing from the repository',
      );
    }
    final sealed = await _digestFile(path);
    if (sealed.digest != row.digest || sealed.byteSize != row.byteSize) {
      throw const EfsException(
        EfsErrorCode.corrupt,
        'snapshot artifact digest does not match the catalog',
      );
    }
    return path;
  }

  SnapshotInfo _infoOf(RepoSnapshot row) => SnapshotInfo(
    id: row.id,
    name: row.name,
    sourceEpoch: row.sourceEpoch,
    sourceRevision: row.sourceRev,
    auditSeq: row.auditSeq,
    capturedAt: DateTime.fromMicrosecondsSinceEpoch(
      row.capturedUs,
      isUtc: true,
    ),
    byteSize: row.byteSize,
    digest: row.digest,
  );

  @override
  Future<SnapshotInfo> create(String name) async {
    _checkOpen();
    _checkFileBacked();
    final repository = _repo;
    _validateCatalogName(name, 'name');
    if (repository.findSnapshot(_workspaceId, name) != null) {
      throw EfsException(
        EfsErrorCode.alreadyExists,
        'snapshot name already exists in this workspace',
        path: name,
      );
    }
    final id = _randomHex(16);
    final fileName = '$id.db';
    final destPath = repository.snapshotPath(fileName);
    // Seal the candidate file before the catalog publishes it; a
    // crash in between leaves an unpublished candidate for gc.
    final artifact = await _captureTo(destPath);
    final row = (
      id: id,
      name: name,
      fileName: fileName,
      sourceEpoch: artifact.sourceEpoch,
      sourceRev: artifact.sourceRevision,
      auditSeq: artifact.auditSeq,
      capturedUs: artifact.capturedAt.microsecondsSinceEpoch,
      byteSize: artifact.byteSize,
      digest: artifact.digest,
      state: 'ready',
    );
    try {
      repository.insertSnapshot(workspaceId: _workspaceId, snapshot: row);
    } on Object {
      _deleteQuietly(destPath);
      rethrow;
    }
    return _infoOf(row);
  }

  @override
  Future<List<SnapshotInfo>> list() async {
    _checkOpen();
    return [for (final row in _repo.snapshotsOf(_workspaceId)) _infoOf(row)];
  }

  @override
  Future<Workspace> openView(String snapshotId) async {
    _checkOpen();
    final row = _resolveSnapshot(snapshotId);
    final path = await _verifiedSnapshotFile(row);
    final efs = await Efs.open(path, const OpenOptions(readOnly: true));
    return efs.workspace(
      WorkspaceGrant(
        workspaceId: efs.info.workspaceId,
        capabilities: {Capability.admin},
      ),
    );
  }

  @override
  Future<void> restore(String snapshotId) async {
    _checkOpen();
    final repository = _repo;
    final switched = _onGenerationSwitched;
    if (switched == null) {
      throw const EfsException.unsupported(
        'managed restore requires an Efs.openWorkspace handle',
      );
    }
    _assertSettled();
    final row = _resolveSnapshot(snapshotId);
    final snapshotFile = await _verifiedSnapshotFile(row);
    final generationId = _randomHex(16);
    final destPath = repository.generationPath('$generationId.db');
    await _buildRestoredFile(
      snapshotPath: snapshotFile,
      destinationPath: destPath,
      preserveCurrentAudit: true,
      targetWorkspaceId: _workspaceId,
      eventKind: 'workspace.restore',
    );
    try {
      // Re-fence at the flip: nothing may have settled into the old
      // generation while the candidate was building.
      _assertSettled();
      repository.publishGeneration(
        workspaceId: _workspaceId,
        generationId: generationId,
        createdUs: nowUs(),
        baseSnapshotId: row.id,
      );
    } on Object {
      _deleteQuietly(destPath);
      rethrow;
    }
    await switched(destPath);
  }

  @override
  Future<Workspace> checkout(
    String snapshotId, {
    required String workspaceName,
  }) async {
    _checkOpen();
    final repository = _repo;
    _validateCatalogName(workspaceName, 'workspaceName');
    if (repository.findWorkspace(workspaceName) != null) {
      throw EfsException(
        EfsErrorCode.alreadyExists,
        'workspace name already exists in the repository',
        path: workspaceName,
      );
    }
    final row = _resolveSnapshot(snapshotId);
    final snapshotFile = await _verifiedSnapshotFile(row);
    final newWorkspaceId = _randomHex(16);
    final generationId = _randomHex(16);
    final destPath = repository.generationPath('$generationId.db');
    final built = await _buildRestoredFile(
      snapshotPath: snapshotFile,
      destinationPath: destPath,
      preserveCurrentAudit: false,
      targetWorkspaceId: newWorkspaceId,
      eventKind: 'workspace.checkout',
      cowBase: (snapshotId: row.id, digest: row.digest),
    );
    try {
      repository.insertWorkspaceWithGeneration(
        workspaceId: newWorkspaceId,
        name: workspaceName,
        generationId: generationId,
        createdUs: built.startedAt.microsecondsSinceEpoch,
        baseSnapshotId: row.id,
      );
    } on Object {
      _deleteQuietly(destPath);
      rethrow;
    }
    // Writable open through the repository (base resolution +
    // audit recovery marks captured pending records interrupted).
    final efs = await Efs.openWorkspace(
      repository.directory,
      newWorkspaceId,
    );
    return efs.workspace(
      WorkspaceGrant(
        workspaceId: efs.info.workspaceId,
        capabilities: {Capability.admin},
      ),
    );
  }

  Map<String, _ScannedKv> _scanKvCurrent() {
    final kv = _kvEngine;
    if (kv == null) {
      throw const EfsException.unsupported(
        'diff requires an attached KV engine',
      );
    }
    final result = <String, _ScannedKv>{};
    String? cursor;
    while (true) {
      final page = kv.list(
        defaultKvNamespace,
        cursor: cursor,
        limit: 1000,
      );
      for (final entry in page.entries) {
        result[entry.key] = (
          encoded: _canonicalValue(entry.value),
          expiresAt: entry.expiresAt,
        );
      }
      cursor = page.nextCursor;
      if (cursor == null) return result;
    }
  }

  Future<Map<String, _ScannedKv>> _scanKvView(KvNamespace kv) async {
    final result = <String, _ScannedKv>{};
    String? cursor;
    while (true) {
      final page = await kv.list(cursor: cursor, limit: 1000);
      for (final entry in page.entries) {
        result[entry.key] = (
          encoded: _canonicalValue(entry.value),
          expiresAt: entry.expiresAt,
        );
      }
      cursor = page.nextCursor;
      if (cursor == null) return result;
    }
  }

  @override
  Future<WorkspaceDiff> diff(String snapshotId) async {
    _checkOpen();
    _repo; // managed-only surface (bare diff is unsupported)
    final fsEngine = _fsEngine;
    if (fsEngine == null) {
      throw const EfsException.unsupported(
        'diff requires an attached FS engine',
      );
    }
    final row = _resolveSnapshot(snapshotId);
    final snapshotFile = await _verifiedSnapshotFile(row);
    final viewEfs = await Efs.open(
      snapshotFile,
      const OpenOptions(readOnly: true),
    );
    final Map<String, _ScannedEntry> fromFs;
    final Map<String, _ScannedKv> fromKv;
    final DiffEndpoint from;
    try {
      final viewWs = viewEfs.workspace(
        WorkspaceGrant(
          workspaceId: viewEfs.info.workspaceId,
          capabilities: {Capability.admin},
        ),
      );
      fromFs = await _scanTree(viewWs.fs);
      fromKv = await _scanKvView(viewWs.kv);
      from = DiffEndpoint(
        kind: 'snapshot',
        reference: row.id,
        epoch: viewWs.epoch,
        revision: viewWs.revision,
      );
    } finally {
      await viewEfs.close();
    }
    final toFs = await _scanTree(fsEngine);
    final toKv = _scanKvCurrent();
    final currentSpace = readSpace(_database.database);

    final entries = <DiffEntry>[];
    final paths = {...fromFs.keys, ...toFs.keys}.toList()..sort();
    for (final path in paths) {
      final before = fromFs[path];
      final after = toFs[path];
      if (before == null) {
        entries.add(
          DiffEntry(
            path: path,
            change: DiffChange.added,
            contentChanged: true,
            metadataChanged: true,
            toType: after!.type,
            toSize: after.size,
          ),
        );
      } else if (after == null) {
        entries.add(
          DiffEntry(
            path: path,
            change: DiffChange.removed,
            contentChanged: true,
            metadataChanged: true,
            fromType: before.type,
            fromSize: before.size,
          ),
        );
      } else {
        final content =
            before.type != after.type ||
            before.hash != after.hash ||
            before.linkTarget != after.linkTarget;
        final metadata =
            (before.mode & 0x0FFF) != (after.mode & 0x0FFF) ||
            before.uid != after.uid ||
            before.gid != after.gid ||
            before.modified != after.modified;
        if (content || metadata) {
          entries.add(
            DiffEntry(
              path: path,
              change: DiffChange.modified,
              contentChanged: content,
              metadataChanged: metadata,
              fromType: before.type,
              toType: after.type,
              fromSize: before.size,
              toSize: after.size,
            ),
          );
        }
      }
    }
    final kvKeys = {...fromKv.keys, ...toKv.keys}.toList()..sort();
    for (final key in kvKeys) {
      final before = fromKv[key];
      final after = toKv[key];
      if (before == null) {
        entries.add(
          DiffEntry(
            path: 'kv:$key',
            change: DiffChange.added,
            contentChanged: true,
            metadataChanged: true,
          ),
        );
      } else if (after == null) {
        entries.add(
          DiffEntry(
            path: 'kv:$key',
            change: DiffChange.removed,
            contentChanged: true,
            metadataChanged: true,
          ),
        );
      } else {
        final content = before.encoded != after.encoded;
        final metadata = before.expiresAt != after.expiresAt;
        if (content || metadata) {
          entries.add(
            DiffEntry(
              path: 'kv:$key',
              change: DiffChange.modified,
              contentChanged: content,
              metadataChanged: metadata,
            ),
          );
        }
      }
    }
    entries.sort((a, b) => a.path.compareTo(b.path));
    return WorkspaceDiff(
      from: from,
      to: DiffEndpoint(
        kind: 'current',
        reference: _workspaceId,
        epoch: currentSpace.epoch,
        revision: currentSpace.revision,
      ),
      entries: entries,
    );
  }

  @override
  Future<GcReport> gc({bool dryRun = false}) async {
    _checkOpen();
    final repository = _repo;
    final pinned = repository.pinnedSnapshotIds();
    final head = repository.headGeneration(_workspaceId);
    final retired = [
      for (final generation in repository.generationsOf(_workspaceId))
        if (generation.id != head.id) generation,
    ];
    final deleting = [
      for (final row in repository.deletingSnapshots())
        if (!pinned.contains(row.id)) row,
    ];
    final publishedSnapshots = repository.publishedSnapshotFiles();
    final publishedGenerations = repository.publishedGenerationFiles();
    final candidates = <String>[];
    for (final (dir, published) in [
      (repository.snapshotsDir, publishedSnapshots),
      (repository.generationsDir, publishedGenerations),
    ]) {
      if (!Directory(dir).existsSync()) continue;
      for (final entity in Directory(dir).listSync()) {
        if (entity is! File) continue;
        final name = p.basename(entity.path);
        // Only artifact-shaped names are candidates. Fencing/WAL
        // sidecars (.owner, -wal, -shm) belong to live generations
        // and are never collected here; a retired generation's
        // .owner is removed with the generation below.
        final isArtifact = name.endsWith('.db') || name.contains('.partial-');
        if (isArtifact && !published.contains(name)) {
          candidates.add(entity.path);
        }
      }
    }

    int lengthOf(String path) {
      final file = File(path);
      return file.existsSync() ? file.lengthSync() : 0;
    }

    var bytes = 0;
    for (final generation in retired) {
      final path = repository.generationPath(generation.fileName);
      bytes += lengthOf(path);
      bytes += lengthOf('$path.owner');
    }
    for (final path in candidates) {
      bytes += lengthOf(path);
    }
    for (final row in deleting) {
      bytes += lengthOf(repository.snapshotPath(row.fileName));
    }
    final pinnedKept = repository
        .snapshotsOf(_workspaceId)
        .where((row) => pinned.contains(row.id))
        .length;

    if (!dryRun) {
      for (final row in deleting) {
        _deleteQuietly(repository.snapshotPath(row.fileName));
        repository.deleteSnapshot(row.id);
      }
      candidates.forEach(_deleteQuietly);
      for (final generation in retired) {
        final path = repository.generationPath(generation.fileName);
        _deleteQuietly(path);
        try {
          File('$path.owner').deleteSync();
        } on FileSystemException {
          // No control file was ever created for this generation.
        }
        repository.deleteGeneration(_workspaceId, generation.id);
      }
    }
    return GcReport(
      dryRun: dryRun,
      generationsRetired: retired.length,
      snapshotFilesDeleted: deleting.length,
      candidateFilesDeleted: candidates.length,
      bytesReclaimed: bytes,
      pinnedSnapshotsKept: pinnedKept,
    );
  }

  @override
  Future<ExportReport> exportToFile(
    String path, {
    ExportProfile profile = ExportProfile.spec04,
    bool lossy = false,
  }) async {
    _checkOpen();
    if (profile != ExportProfile.spec04) {
      throw const EfsException.unsupported(
        'upstream-sdk-0.4 export is not fixture-qualified yet '
        '(Phase 8c interop gate)',
      );
    }
    if (path.isEmpty) {
      throw ArgumentError.value(path, 'path', 'must not be empty');
    }
    final currentPath = _database.info.path;
    if (currentPath != ':memory:' &&
        _canonical(path) == _canonical(currentPath)) {
      throw const EfsException(
        EfsErrorCode.invalidPath,
        'export destination is the live workspace file',
      );
    }
    if (File(path).existsSync()) {
      throw const EfsException(
        EfsErrorCode.alreadyExists,
        'destination already exists',
      );
    }
    final db = _database.database;
    int countOf(String sql) => db.select(sql).first['n']! as int;
    final omitted = <String, int>{};
    final namedKv = countOf('SELECT COUNT(*) AS n FROM efs_kv_extra');
    if (namedKv > 0) omitted['named-kv-entries'] = namedKv;
    final binaryKv = countOf(
      "SELECT COUNT(*) AS n FROM efs_kv_extra WHERE encoding = 'binary'",
    );
    if (binaryKv > 0) omitted['binary-kv-entries'] = binaryKv;
    final ttlKv = countOf(
      'SELECT COUNT(*) AS n FROM efs_kv_meta WHERE expires_us IS NOT NULL',
    );
    if (ttlKv > 0) omitted['kv-ttl-entries'] = ttlKv;
    final pendingCalls = countOf(
      'SELECT COUNT(*) AS n FROM efs_call c WHERE NOT EXISTS '
      '(SELECT 1 FROM efs_call_end e WHERE e.call_id = c.id)',
    );
    if (pendingCalls > 0) omitted['pending-calls'] = pendingCalls;
    final pendingRuns = countOf(
      'SELECT COUNT(*) AS n FROM efs_run r WHERE NOT EXISTS '
      '(SELECT 1 FROM efs_run_end e WHERE e.run_id = r.id)',
    );
    if (pendingRuns > 0) omitted['pending-runs'] = pendingRuns;
    final nonProjected = countOf(
      'SELECT COUNT(*) AS n FROM efs_call_end '
      "WHERE status IN ('cancelled', 'interrupted')",
    );
    if (nonProjected > 0) omitted['non-projected-terminals'] = nonProjected;
    if (omitted.isNotEmpty && !lossy) {
      throw EfsException(
        EfsErrorCode.unsupportedFormat,
        'export would lose managed-only data '
        '(${omitted.keys.join(', ')}); pass lossy: true to proceed',
      );
    }

    _ensureParentDir(path);
    final tempPath = _tempSiblingFor(path);
    Database? destDb;
    try {
      destDb = Database.open(tempPath)..execute('BEGIN IMMEDIATE');
      try {
        portableDdl.forEach(destDb.execute);
        destDb.execute(
          'INSERT INTO fs_config(key, value) VALUES (?, ?), (?, ?)',
          [
            'schema_version',
            portableSchemaVersion,
            'chunk_size',
            '${_database.info.chunkSize}',
          ],
        );
        runReadTxn(db, () {
          // Excluded: stage subtrees + handle-only (nlink-0) inodes.
          final excluded = <int>{
            for (final row in db.select(
              'WITH RECURSIVE sub(ino) AS ( '
              'SELECT root_ino FROM efs_stage '
              'UNION '
              'SELECT d.ino FROM fs_dentry d JOIN sub s '
              'ON d.parent_ino = s.ino '
              ') SELECT ino FROM sub',
            ))
              row['ino']! as int,
            for (final row in db.select(
              'SELECT ino FROM fs_inode WHERE nlink = 0',
            ))
              row['ino']! as int,
          };
          const inodeCols =
              'ino, mode, nlink, uid, gid, size, atime, mtime, ctime, '
              'rdev, atime_nsec, mtime_nsec, ctime_nsec';
          final regularInos = <int>[];
          final regularSizes = <int, int>{};
          for (final row in db.select(
            'SELECT $inodeCols FROM fs_inode ORDER BY ino',
          )) {
            final ino = row['ino']! as int;
            if (excluded.contains(ino)) continue;
            destDb!.execute(
              'INSERT INTO fs_inode($inodeCols) '
              'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
              [
                ino,
                row['mode'],
                row['nlink'],
                row['uid'],
                row['gid'],
                row['size'],
                row['atime'],
                row['mtime'],
                row['ctime'],
                row['rdev'],
                row['atime_nsec'],
                row['mtime_nsec'],
                row['ctime_nsec'],
              ],
            );
            if (((row['mode']! as int) & 0xF000) == 0x8000) {
              regularInos.add(ino);
              regularSizes[ino] = row['size']! as int;
            }
          }
          for (final row in db.select(
            'SELECT name, parent_ino, ino FROM fs_dentry '
            'ORDER BY parent_ino, name',
          )) {
            if (excluded.contains(row['ino']! as int) ||
                excluded.contains(row['parent_ino']! as int)) {
              continue;
            }
            destDb!.execute(
              'INSERT INTO fs_dentry(name, parent_ino, ino) VALUES (?, ?, ?)',
              [row['name'], row['parent_ino'], row['ino']],
            );
          }
          for (final row in db.select('SELECT ino, target FROM fs_symlink')) {
            if (excluded.contains(row['ino']! as int)) continue;
            destDb!.execute(
              'INSERT INTO fs_symlink(ino, target) VALUES (?, ?)',
              [row['ino'], row['target']],
            );
          }
          final exportFs = _fsEngine;
          for (final ino in regularInos) {
            if (exportFs != null && exportFs.isCow) {
              // COW: emit the resolved logical view (local layers
              // over inherited base ranges), chunk by chunk.
              final size = regularSizes[ino]!;
              final cs = _database.info.chunkSize;
              final chunkCount = size == 0 ? 0 : (size + cs - 1) ~/ cs;
              for (var idx = 0; idx < chunkCount; idx++) {
                final chunk = exportFs.readResolvedChunk(ino, idx);
                if (chunk == null) continue;
                destDb!.execute(
                  'INSERT INTO fs_data(ino, chunk_index, data) '
                  'VALUES (?, ?, ?)',
                  [ino, idx, chunk],
                );
              }
              continue;
            }
            var after = -1;
            while (true) {
              final rows = db.select(
                'SELECT chunk_index, data FROM fs_data '
                'WHERE ino = ? AND chunk_index > ? '
                'ORDER BY chunk_index LIMIT 256',
                [ino, after],
              );
              if (rows.isEmpty) break;
              for (final row in rows) {
                destDb!.execute(
                  'INSERT INTO fs_data(ino, chunk_index, data) '
                  'VALUES (?, ?, ?)',
                  [
                    ino,
                    row['chunk_index'],
                    Uint8List.fromList(row['data']! as List<int>),
                  ],
                );
              }
              after = rows.last['chunk_index']! as int;
              if (rows.length < 256) break;
            }
          }
          var kvAfter = '';
          while (true) {
            final rows = db.select(
              'SELECT key, value, created_at, updated_at FROM kv_store '
              'WHERE key > ? ORDER BY key LIMIT 500',
              [kvAfter],
            );
            if (rows.isEmpty) break;
            for (final row in rows) {
              destDb!.execute(
                'INSERT INTO kv_store(key, value, created_at, updated_at) '
                'VALUES (?, ?, ?, ?)',
                [
                  row['key'],
                  row['value'],
                  row['created_at'],
                  row['updated_at'],
                ],
              );
            }
            kvAfter = rows.last['key']! as String;
            if (rows.length < 500) break;
          }
          var auditAfter = 0;
          while (true) {
            final rows = db.select(
              'SELECT id, name, parameters, result, error, started_at, '
              'completed_at, duration_ms FROM tool_calls '
              'WHERE id > ? ORDER BY id LIMIT 500',
              [auditAfter],
            );
            if (rows.isEmpty) break;
            for (final row in rows) {
              destDb!.execute(
                'INSERT INTO tool_calls(id, name, parameters, result, error, '
                'started_at, completed_at, duration_ms) '
                'VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
                [
                  row['id'],
                  row['name'],
                  row['parameters'],
                  row['result'],
                  row['error'],
                  row['started_at'],
                  row['completed_at'],
                  row['duration_ms'],
                ],
              );
            }
            auditAfter = rows.last['id']! as int;
            if (rows.length < 500) break;
          }
        });
        destDb.execute('COMMIT');
      } on Object {
        try {
          destDb.execute('ROLLBACK');
        } on SqliteException {
          // Best-effort rollback; the original error propagates.
        }
        rethrow;
      }
      final report = runDoctor(destDb, managed: false);
      if (!report.ok) {
        throw const EfsException(
          EfsErrorCode.corrupt,
          'exported projection failed verification',
        );
      }
      destDb
        ..execute('PRAGMA journal_mode = DELETE')
        ..close();
      destDb = null;
      final sealed = await _publish(tempPath, path);
      return ExportReport(
        path: path,
        profile: profile,
        digest: sealed.digest,
        byteSize: sealed.byteSize,
        omitted: omitted,
      );
    } on SqliteException catch (error) {
      _deleteQuietly(tempPath);
      throw ioErrorFrom(error);
    } on Object {
      _deleteQuietly(tempPath);
      rethrow;
    } finally {
      destDb?.close();
    }
  }
}

/// Validates a portable source for import. Returns the declared
/// chunk size and whether the SDK `status` dialect column is present.
/// Source DDL is never executed: schema shape is inspected via
/// `sqlite_master`/`table_info` and every value is bound, never
/// interpolated.
({int chunkSize, bool sdkDialect}) _validatePortableSource(Database src) {
  final tables = <String>{
    for (final row in src.select(
      "SELECT name FROM sqlite_master WHERE type = 'table'",
    ))
      row['name']! as String,
  };
  const requiredTables = {
    'fs_config',
    'fs_inode',
    'fs_dentry',
    'fs_data',
    'fs_symlink',
    'kv_store',
    'tool_calls',
  };
  final missing = requiredTables.difference(tables);
  if (missing.isNotEmpty) {
    throw EfsException(
      EfsErrorCode.unsupportedFormat,
      'import source is not a spec-0.4 database '
      '(missing tables: ${missing.join(', ')})',
    );
  }
  final unknown = tables.difference({
    ...requiredTables,
    'fs_whiteout',
    'fs_origin',
    'sqlite_sequence',
  });
  if (unknown.isNotEmpty) {
    throw EfsException(
      EfsErrorCode.unsupportedFormat,
      'import source has ${unknown.length} unknown table(s); '
      'unknown overlays are not imported',
    );
  }
  const requiredColumns = <String, Set<String>>{
    'fs_config': {'key', 'value'},
    'fs_inode': {
      'ino',
      'mode',
      'nlink',
      'uid',
      'gid',
      'size',
      'atime',
      'mtime',
      'ctime',
      'rdev',
      'atime_nsec',
      'mtime_nsec',
      'ctime_nsec',
    },
    'fs_dentry': {'id', 'name', 'parent_ino', 'ino'},
    'fs_data': {'ino', 'chunk_index', 'data'},
    'fs_symlink': {'ino', 'target'},
    'kv_store': {'key', 'value', 'created_at', 'updated_at'},
    'tool_calls': {
      'id',
      'name',
      'parameters',
      'result',
      'error',
      'started_at',
      'completed_at',
      'duration_ms',
    },
  };
  var sdkDialect = false;
  for (final entry in requiredColumns.entries) {
    final columns = <String>{
      for (final row in src.select('PRAGMA table_info(${entry.key})'))
        row['name']! as String,
    };
    if (entry.key == 'tool_calls' && columns.contains('status')) {
      sdkDialect = true;
    }
    if (!columns.containsAll(entry.value)) {
      throw EfsException(
        EfsErrorCode.unsupportedFormat,
        'import source table ${entry.key} does not match the '
        'spec-0.4 shape',
      );
    }
  }
  for (final overlay in ['fs_whiteout', 'fs_origin']) {
    if (tables.contains(overlay)) {
      final n =
          src.select('SELECT COUNT(*) AS n FROM $overlay').first['n']! as int;
      if (n > 0) {
        throw const EfsException(
          EfsErrorCode.unsupportedFormat,
          'overlay databases require the actual base file; '
          'flattening is not qualified',
        );
      }
    }
  }
  final config = <String, String>{
    for (final row in src.select('SELECT key, value FROM fs_config'))
      '${row['key']}': '${row['value']}',
  };
  if (config['schema_version'] != portableSchemaVersion) {
    throw EfsException(
      EfsErrorCode.unsupportedFormat,
      'unsupported portable schema_version '
      '(${config['schema_version'] ?? 'missing'}); expected '
      '$portableSchemaVersion',
    );
  }
  final chunkSize = int.tryParse(config['chunk_size'] ?? '');
  if (chunkSize == null || chunkSize < 512 || chunkSize > 1048576) {
    throw const EfsException(
      EfsErrorCode.unsupportedFormat,
      'import source chunk_size is missing or out of range',
    );
  }
  final report = runDoctor(
    src,
    managed: false,
    allowSparseChunks: true,
  );
  if (!report.ok) {
    final first = report.findings.firstWhere(
      (f) => f.severity == DoctorSeverity.error,
    );
    throw EfsException(
      EfsErrorCode.corrupt,
      'import source failed validation (${first.code})',
    );
  }
  return (chunkSize: chunkSize, sdkDialect: sdkDialect);
}

/// Validated reconstruction import: builds a fresh managed
/// workspace at [destinationPath] from a portable source
/// at [sourcePath]. Internal workhorse behind `Efs.importDatabase`.
Future<ImportReport> importPortableInto(
  String sourcePath,
  String destinationPath,
) async {
  if (sourcePath.isEmpty) {
    throw ArgumentError.value(sourcePath, 'sourcePath', 'must not be empty');
  }
  if (destinationPath.isEmpty) {
    throw ArgumentError.value(
      destinationPath,
      'destinationPath',
      'must not be empty',
    );
  }
  if (!File(sourcePath).existsSync()) {
    throw const EfsException(
      EfsErrorCode.notFound,
      'import source does not exist',
    );
  }
  if (File(destinationPath).existsSync()) {
    throw const EfsException(
      EfsErrorCode.alreadyExists,
      'destination already exists',
    );
  }
  final parent = p.dirname(p.absolute(destinationPath));
  if (parent.isNotEmpty) {
    Directory(parent).createSync(recursive: true);
  }

  final Database src;
  try {
    src = Database.open(sourcePath, mode: OpenMode.readOnly);
  } on SqliteException catch (error) {
    throw EfsException(
      EfsErrorCode.unsupportedFormat,
      'import source is not a readable SQLite database',
      cause: error,
    );
  }
  var destCreated = false;
  Database? dest;
  try {
    final ({int chunkSize, bool sdkDialect}) meta;
    try {
      meta = _validatePortableSource(src);
    } on SqliteException catch (error) {
      throw EfsException(
        EfsErrorCode.unsupportedFormat,
        'import source is not a readable spec-0.4 database',
        cause: error,
      );
    }
    final srcCs = meta.chunkSize;

    final bootstrapped = ManagedDatabase.open(
      destinationPath,
      const OpenOptions(create: true),
    );
    destCreated = true;
    bootstrapped.close();

    dest = Database.open(destinationPath, mode: OpenMode.readWrite)
      ..execute('PRAGMA foreign_keys = ON')
      ..execute('PRAGMA busy_timeout = 5000');

    var inodesImported = 0;
    var dentriesImported = 0;
    var chunksWritten = 0;
    var sparseHolesFilled = 0;
    var kvImported = 0;
    var auditImported = 0;
    var auditSkipped = 0;

    dest.execute('BEGIN IMMEDIATE');
    try {
      // The bootstrap root is replaced by the source root (same ino 1
      // by spec, but source metadata wins); workspace identity rows
      // (efs_space) stay the destination's own.
      dest
        ..execute('DELETE FROM efs_inode_rev WHERE ino = 1')
        ..execute('DELETE FROM fs_inode WHERE ino = 1');
      const inodeCols =
          'ino, mode, nlink, uid, gid, size, atime, mtime, ctime, '
          'rdev, atime_nsec, mtime_nsec, ctime_nsec';
      var inodeAfter = 0;
      while (true) {
        final rows = src.select(
          'SELECT $inodeCols FROM fs_inode WHERE ino > ? '
          'ORDER BY ino LIMIT 500',
          [inodeAfter],
        );
        if (rows.isEmpty) break;
        for (final row in rows) {
          final type = (row['mode']! as int) & 0xF000;
          if (type != 0x8000 && type != 0x4000 && type != 0xA000) {
            throw const EfsException(
              EfsErrorCode.unsupportedFormat,
              'import source contains a special-file inode',
            );
          }
          dest.execute(
            'INSERT INTO fs_inode($inodeCols) '
            'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
            [
              row['ino'],
              row['mode'],
              row['nlink'],
              row['uid'],
              row['gid'],
              row['size'],
              row['atime'],
              row['mtime'],
              row['ctime'],
              row['rdev'],
              row['atime_nsec'],
              row['mtime_nsec'],
              row['ctime_nsec'],
            ],
          );
          inodesImported++;
        }
        inodeAfter = rows.last['ino']! as int;
        if (rows.length < 500) break;
      }
      var dentryAfter = 0;
      while (true) {
        final rows = src.select(
          'SELECT id, name, parent_ino, ino FROM fs_dentry '
          'WHERE id > ? ORDER BY id LIMIT 500',
          [dentryAfter],
        );
        if (rows.isEmpty) break;
        for (final row in rows) {
          dest.execute(
            'INSERT INTO fs_dentry(name, parent_ino, ino) VALUES (?, ?, ?)',
            [row['name'], row['parent_ino'], row['ino']],
          );
          dentriesImported++;
        }
        dentryAfter = rows.last['id']! as int;
        if (rows.length < 500) break;
      }
      for (final row in src.select('SELECT ino, target FROM fs_symlink')) {
        dest.execute(
          'INSERT INTO fs_symlink(ino, target) VALUES (?, ?)',
          [row['ino'], row['target']],
        );
      }
      dest.execute(
        'INSERT INTO efs_inode_rev(ino, rev) SELECT ino, 1 FROM fs_inode',
      );

      // Rechunk regular-file content into destination 4096-byte
      // chunks, materializing sparse holes as zeros (normalized).
      var regAfter = 0;
      while (true) {
        final regs = src.select(
          'SELECT ino, size FROM fs_inode '
          'WHERE (mode & 61440) = 32768 AND ino > ? ORDER BY ino LIMIT 200',
          [regAfter],
        );
        if (regs.isEmpty) break;
        for (final reg in regs) {
          final ino = reg['ino']! as int;
          final size = reg['size']! as int;
          final buffer = <int>[];
          var destIdx = 0;
          void feed(List<int> bytes) {
            buffer.addAll(bytes);
            while (buffer.length >= defaultChunkSize) {
              dest!.execute(
                'INSERT INTO fs_data(ino, chunk_index, data) VALUES (?, ?, ?)',
                [
                  ino,
                  destIdx++,
                  Uint8List.fromList(buffer.sublist(0, defaultChunkSize)),
                ],
              );
              buffer.removeRange(0, defaultChunkSize);
              chunksWritten++;
            }
          }

          var nextSrc = 0;
          var after = -1;
          var done = false;
          while (!done) {
            final rows = src.select(
              'SELECT chunk_index, data FROM fs_data '
              'WHERE ino = ? AND chunk_index > ? ORDER BY chunk_index '
              'LIMIT 128',
              [ino, after],
            );
            if (rows.isEmpty) break;
            for (final row in rows) {
              final idx = row['chunk_index']! as int;
              if (idx > nextSrc) {
                final gap = idx - nextSrc;
                sparseHolesFilled += gap;
                feed(Uint8List(gap * srcCs));
              }
              feed(row['data']! as List<int>);
              nextSrc = idx + 1;
            }
            after = rows.last['chunk_index']! as int;
            if (rows.length < 128) done = true;
          }
          final expectedChunks = size == 0 ? 0 : (size + srcCs - 1) ~/ srcCs;
          if (nextSrc < expectedChunks) {
            final gap = expectedChunks - nextSrc;
            sparseHolesFilled += gap;
            feed(Uint8List(gap * srcCs));
          }
          if (buffer.isNotEmpty) {
            dest.execute(
              'INSERT INTO fs_data(ino, chunk_index, data) VALUES (?, ?, ?)',
              [ino, destIdx, Uint8List.fromList(buffer)],
            );
            chunksWritten++;
          }
        }
        regAfter = regs.last['ino']! as int;
        if (regs.length < 200) break;
      }

      var kvAfter = '';
      while (true) {
        final rows = src.select(
          'SELECT key, value, created_at, updated_at FROM kv_store '
          'WHERE key > ? ORDER BY key LIMIT 500',
          [kvAfter],
        );
        if (rows.isEmpty) break;
        for (final row in rows) {
          dest.execute(
            'INSERT INTO kv_store(key, value, created_at, updated_at) '
            'VALUES (?, ?, ?, ?)',
            [row['key'], row['value'], row['created_at'], row['updated_at']],
          );
          kvImported++;
        }
        kvAfter = rows.last['key']! as String;
        if (rows.length < 500) break;
      }

      var auditAfter = 0;
      while (true) {
        final rows = src.select(
          'SELECT id, name, parameters, result, error, started_at, '
          'completed_at, duration_ms FROM tool_calls '
          'WHERE id > ? ORDER BY id LIMIT 500',
          [auditAfter],
        );
        if (rows.isEmpty) break;
        for (final row in rows) {
          // SDK-dialect pending rows carry neither outcome; they are
          // reported as skipped, never invented into completions.
          if (meta.sdkDialect &&
              row['result'] == null &&
              row['error'] == null) {
            auditSkipped++;
            continue;
          }
          dest.execute(
            'INSERT INTO tool_calls(id, name, parameters, result, error, '
            'started_at, completed_at, duration_ms) '
            'VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
            [
              row['id'],
              row['name'],
              row['parameters'],
              row['result'],
              row['error'],
              row['started_at'],
              row['completed_at'],
              row['duration_ms'],
            ],
          );
          auditImported++;
        }
        auditAfter = rows.last['id']! as int;
        if (rows.length < 500) break;
      }

      dest
        ..execute(
          'UPDATE efs_space SET logical_bytes = '
          '(SELECT COALESCE(SUM(size), 0) FROM fs_inode '
          'WHERE (mode & 61440) = 32768 AND nlink > 0) '
          'WHERE singleton = 1',
        )
        ..execute('COMMIT');
    } on Object {
      try {
        dest.execute('ROLLBACK');
      } on SqliteException {
        // Best-effort rollback; the original error propagates.
      }
      rethrow;
    }

    final report = runDoctor(dest);
    if (!report.ok) {
      throw const EfsException(
        EfsErrorCode.corrupt,
        'imported workspace failed verification',
      );
    }
    dest.close();
    dest = null;
    src.close();
    return ImportReport(
      sourcePath: sourcePath,
      destinationPath: destinationPath,
      sourceChunkSize: srcCs,
      inodesImported: inodesImported,
      dentriesImported: dentriesImported,
      chunksWritten: chunksWritten,
      sparseHolesFilled: sparseHolesFilled,
      kvEntriesImported: kvImported,
      auditRowsImported: auditImported,
      auditRowsSkippedPending: auditSkipped,
    );
  } on SqliteException catch (error) {
    if (destCreated) _deleteQuietly(destinationPath);
    throw ioErrorFrom(error);
  } on Object {
    if (destCreated) _deleteQuietly(destinationPath);
    rethrow;
  } finally {
    dest?.close();
    src.close();
  }
}

/// Capability-checking wrapper over [SnapshotEngine]: every snapshot
/// operation (bare or managed) requires the snapshot capability
/// (mirrors the FS/KV/audit wrappers).
final class CapabilitySnapshots implements Snapshots {
  /// Creates the wrapper; [_require] throws `permissionDenied` when the
  /// bound grant lacks the snapshot capability.
  new(this._inner, this._require);

  final SnapshotEngine _inner;
  final void Function(Capability capability) _require;

  void _snapshot() => _require(Capability.snapshot);

  @override
  Future<SnapshotArtifact> createToFile(String path) async {
    _snapshot();
    return await _inner.createToFile(path);
  }

  @override
  Future<SnapshotArtifact> restoreToFile(
    String snapshotPath,
    String destinationPath,
  ) async {
    _snapshot();
    return await _inner.restoreToFile(snapshotPath, destinationPath);
  }

  @override
  Future<SnapshotInfo> create(String name) async {
    _snapshot();
    return await _inner.create(name);
  }

  @override
  Future<List<SnapshotInfo>> list() async {
    _snapshot();
    return await _inner.list();
  }

  @override
  Future<Workspace> openView(String snapshotId) async {
    _snapshot();
    return await _inner.openView(snapshotId);
  }

  @override
  Future<void> restore(String snapshotId) async {
    _snapshot();
    return await _inner.restore(snapshotId);
  }

  @override
  Future<Workspace> checkout(
    String snapshotId, {
    required String workspaceName,
  }) async {
    _snapshot();
    return await _inner.checkout(snapshotId, workspaceName: workspaceName);
  }

  @override
  Future<WorkspaceDiff> diff(String snapshotId) async {
    _snapshot();
    return await _inner.diff(snapshotId);
  }

  @override
  Future<GcReport> gc({bool dryRun = false}) async {
    _snapshot();
    return await _inner.gc(dryRun: dryRun);
  }

  @override
  Future<ExportReport> exportToFile(
    String path, {
    ExportProfile profile = ExportProfile.spec04,
    bool lossy = false,
  }) async {
    _snapshot();
    return await _inner.exportToFile(path, profile: profile, lossy: lossy);
  }
}
