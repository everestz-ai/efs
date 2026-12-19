// Copyright 2026 the everestz

/// Managed-repository catalog.
///
/// Layout under the trusted host's repository directory:
///
/// ```text
/// <repo>/catalog.db efs_repo_* catalog (short txns only)
/// <repo>/snapshots/<id>.db sealed snapshot artifacts
/// <repo>/generations/<id>.db workspace generation databases
/// ```
///
/// The catalog is never enlisted in filesystem operation
/// transactions. Candidates (snapshot artifacts, generation files)
/// are sealed and renamed into place *before* the short catalog
/// transaction that publishes them; a crash between leaves an
/// unpublished candidate file that `gc` reclaims. Catalog workspace
/// ids equal the generation database's `efs_space.workspace_id`:
/// the initial generation is bootstrapped first and its id adopted,
/// and checkout patches a fresh id into the forked copy.
///
/// Catalog connections are opened per operation and closed promptly;
/// no catalog transaction is ever held across an engine operation.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:efs/src/db/schema.dart';
import 'package:efs/src/db/system_database.dart';
import 'package:efs/src/db/txn.dart' show ioErrorFrom;
import 'package:efs/src/errors.dart';
import 'package:path/path.dart' as p;

/// Current repository catalog schema version (`efs_repo_migration`).
const int catalogSchemaVersion = 1;

String _randomHex(int byteCount) {
  final random = Random.secure();
  final buffer = StringBuffer();
  for (var i = 0; i < byteCount; i++) {
    buffer.write(random.nextInt(256).toRadixString(16).padLeft(2, '0'));
  }
  return buffer.toString();
}

/// One `efs_repo_workspace` row.
typedef RepoWorkspace = ({String id, String name});

/// One `efs_repo_snapshot` row (state ready unless being deleted).
typedef RepoSnapshot = ({
  String id,
  String name,
  String fileName,
  String sourceEpoch,
  int sourceRev,
  int auditSeq,
  int capturedUs,
  int byteSize,
  String digest,
  String state,
});

/// One `efs_repo_generation` row.
typedef RepoGeneration = ({
  String id,
  String fileName,
  String? baseSnapshotId,
});

/// The managed repository rooted at a trusted host [directory].
final class ManagedRepository {
  /// Creates a repository handle (no I/O until an operation runs).
  new(this.directory);

  /// Repository directory as supplied by the trusted host.
  final String directory;

  /// Catalog database path.
  String get catalogPath => p.join(directory, 'catalog.db');

  /// Directory holding sealed snapshot artifacts.
  String get snapshotsDir => p.join(directory, 'snapshots');

  /// Directory holding workspace generation databases.
  String get generationsDir => p.join(directory, 'generations');

  /// Full path of a snapshot artifact by catalog file name.
  String snapshotPath(String fileName) => p.join(snapshotsDir, fileName);

  /// Full path of a generation database by catalog file name.
  String generationPath(String fileName) => p.join(generationsDir, fileName);

  /// Generates a fresh catalog file name (`<id>.db`).
  static String newFileName() => '${_randomHex(16)}.db';

  /// Ensures the layout exists. With [create], a missing catalog is
  /// bootstrapped (schema + migration row in one transaction);
  /// without it, a missing catalog is `notFound`.
  void ensureLayout({required bool create}) {
    final catalogExists = File(catalogPath).existsSync();
    if (!catalogExists && !create) {
      throw const EfsException(
        EfsErrorCode.notFound,
        'repository catalog does not exist',
      );
    }
    Directory(snapshotsDir).createSync(recursive: true);
    Directory(generationsDir).createSync(recursive: true);
    if (catalogExists) {
      final db = _openCatalog(readOnly: true);
      try {
        _verifyCatalog(db);
      } finally {
        db.close();
      }
      return;
    }
    final db = _openCatalog();
    try {
      final hash = sha256
          .convert(utf8.encode(catalogDdl.join('\n')))
          .toString();
      db.execute('BEGIN IMMEDIATE');
      try {
        catalogDdl.forEach(db.execute);
        db
          ..execute(
            'INSERT INTO efs_repo_migration(version, applied_us, '
            'migration_hash) VALUES (?, ?, ?)',
            [
              catalogSchemaVersion,
              DateTime.now().toUtc().microsecondsSinceEpoch,
              hash,
            ],
          )
          ..execute('COMMIT');
      } on Object {
        try {
          db.execute('ROLLBACK');
        } on SqliteException {
          // Best-effort rollback; the original error propagates.
        }
        rethrow;
      }
    } finally {
      db.close();
    }
  }

  void _verifyCatalog(Database db) {
    final rows = db.select(
      'SELECT version FROM efs_repo_migration ORDER BY version DESC LIMIT 1',
    );
    final latest = rows.isEmpty ? null : rows.first['version'];
    if (latest != catalogSchemaVersion) {
      throw EfsException(
        EfsErrorCode.unsupportedFormat,
        'unsupported repository catalog version '
        '(${latest ?? 'none'}); expected $catalogSchemaVersion',
      );
    }
  }

  Database _openCatalog({bool readOnly = false}) {
    try {
      final db =
          Database.open(
              catalogPath,
              mode: readOnly ? OpenMode.readOnly : OpenMode.readWriteCreate,
            )
            ..execute('PRAGMA foreign_keys = ON')
            ..execute('PRAGMA busy_timeout = 5000');
      return db;
    } on SqliteException catch (error) {
      throw ioErrorFrom(error);
    }
  }

  T _withCatalog<T>(T Function(Database db) body, {bool readOnly = false}) {
    final db = _openCatalog(readOnly: readOnly);
    try {
      return body(db);
    } on SqliteException catch (error) {
      throw _mapCatalogError(error);
    } finally {
      db.close();
    }
  }

  EfsException _mapCatalogError(SqliteException error) {
    if (error.extendedResultCode == 2067) {
      // SQLITE_CONSTRAINT_UNIQUE
      return EfsException(
        EfsErrorCode.alreadyExists,
        'name already in use in the repository catalog',
        cause: error,
      );
    }
    if (error.extendedResultCode == 787) {
      return EfsException(
        EfsErrorCode.corrupt,
        'repository catalog reference is inconsistent',
        cause: error,
      );
    }
    return ioErrorFrom(error);
  }

  // workspaces

  /// Resolves a workspace by id, falling back to name.
  RepoWorkspace? findWorkspace(String ref, {bool readOnly = false}) {
    return _withCatalog((db) {
      for (final key in ['id', 'name']) {
        final rows = db.select(
          'SELECT id, name FROM efs_repo_workspace WHERE $key = ?',
          [ref],
        );
        if (rows.isNotEmpty) {
          return (
            id: rows.first['id']! as String,
            name: rows.first['name']! as String,
          );
        }
      }
      return null;
    }, readOnly: readOnly);
  }

  /// Inserts a workspace + its first generation + head in one
  /// transaction. [workspaceId] must equal the generation DB's
  /// `efs_space.workspace_id`.
  void insertWorkspaceWithGeneration({
    required String workspaceId,
    required String name,
    required String generationId,
    required int createdUs,
    String? baseSnapshotId,
  }) {
    _withCatalog((db) {
      db.execute('BEGIN IMMEDIATE');
      try {
        db
          ..execute(
            'INSERT INTO efs_repo_workspace(id, name, created_us) '
            'VALUES (?, ?, ?)',
            [workspaceId, name, createdUs],
          )
          ..execute(
            'INSERT INTO efs_repo_generation '
            '(id, workspace_id, file_name, created_us, base_snapshot_id) '
            'VALUES (?, ?, ?, ?, ?)',
            [
              generationId,
              workspaceId,
              '$generationId.db',
              createdUs,
              baseSnapshotId,
            ],
          )
          ..execute(
            'INSERT INTO efs_repo_head(workspace_id, generation_id) '
            'VALUES (?, ?)',
            [workspaceId, generationId],
          )
          ..execute('COMMIT');
      } on Object {
        try {
          db.execute('ROLLBACK');
        } on SqliteException {
          // Original error propagates (mapped by caller wrapper).
        }
        rethrow;
      }
    });
  }

  /// The current head generation of [workspaceId].
  RepoGeneration headGeneration(String workspaceId) {
    return _withCatalog((db) {
      final rows = db.select(
        'SELECT g.id AS id, g.file_name AS file_name, '
        'g.base_snapshot_id AS base '
        'FROM efs_repo_head h JOIN efs_repo_generation g '
        'ON g.id = h.generation_id AND g.workspace_id = h.workspace_id '
        'WHERE h.workspace_id = ?',
        [workspaceId],
      );
      if (rows.isEmpty) {
        throw const EfsException(
          EfsErrorCode.corrupt,
          'workspace has no head generation in the catalog',
        );
      }
      return (
        id: rows.first['id']! as String,
        fileName: rows.first['file_name']! as String,
        baseSnapshotId: rows.first['base'] as String?,
      );
    }, readOnly: true);
  }

  /// All generations of [workspaceId] (insertion order).
  List<RepoGeneration> generationsOf(String workspaceId) {
    return _withCatalog((db) {
      return [
        for (final row in db.select(
          'SELECT id, file_name, base_snapshot_id FROM efs_repo_generation '
          'WHERE workspace_id = ? ORDER BY created_us, id',
          [workspaceId],
        ))
          (
            id: row['id']! as String,
            fileName: row['file_name']! as String,
            baseSnapshotId: row['base_snapshot_id'] as String?,
          ),
      ];
    }, readOnly: true);
  }

  /// Publishes a new generation and flips the head in one transaction.
  void publishGeneration({
    required String workspaceId,
    required String generationId,
    required int createdUs,
    required String? baseSnapshotId,
  }) {
    _withCatalog((db) {
      db.execute('BEGIN IMMEDIATE');
      try {
        db
          ..execute(
            'INSERT INTO efs_repo_generation '
            '(id, workspace_id, file_name, created_us, base_snapshot_id) '
            'VALUES (?, ?, ?, ?, ?)',
            [
              generationId,
              workspaceId,
              '$generationId.db',
              createdUs,
              baseSnapshotId,
            ],
          )
          ..execute(
            'UPDATE efs_repo_head SET generation_id = ? '
            'WHERE workspace_id = ?',
            [generationId, workspaceId],
          )
          ..execute('COMMIT');
      } on Object {
        try {
          db.execute('ROLLBACK');
        } on SqliteException {
          // Best-effort rollback; the original error propagates.
        }
        rethrow;
      }
    });
  }

  /// Deletes a generation row (caller deletes the file; never the head).
  void deleteGeneration(String workspaceId, String generationId) {
    _withCatalog((db) {
      db.execute(
        'DELETE FROM efs_repo_generation WHERE workspace_id = ? AND id = ?',
        [workspaceId, generationId],
      );
    });
  }

  // snapshots

  RepoSnapshot _snapshotFromRow(Row row) => (
    id: row['id']! as String,
    name: row['name']! as String,
    fileName: row['file_name']! as String,
    sourceEpoch: row['source_epoch']! as String,
    sourceRev: row['source_rev']! as int,
    auditSeq: row['audit_seq']! as int,
    capturedUs: row['captured_us']! as int,
    byteSize: row['byte_size']! as int,
    digest: row['digest']! as String,
    state: row['state']! as String,
  );

  static const _snapshotColumns =
      'id, name, file_name, source_epoch, source_rev, audit_seq, '
      'captured_us, byte_size, digest, state';

  /// All ready snapshots of [workspaceId], oldest first.
  List<RepoSnapshot> snapshotsOf(String workspaceId) {
    return _withCatalog((db) {
      return [
        for (final row in db.select(
          'SELECT $_snapshotColumns FROM efs_repo_snapshot '
          "WHERE workspace_id = ? AND state = 'ready' "
          'ORDER BY captured_us, id',
          [workspaceId],
        ))
          _snapshotFromRow(row),
      ];
    }, readOnly: true);
  }

  /// Resolves a snapshot by id, falling back to name, within one
  /// workspace. Null when absent (or in `deleting` state).
  RepoSnapshot? findSnapshot(String workspaceId, String ref) {
    return _withCatalog((db) {
      for (final key in ['id', 'name']) {
        final rows = db.select(
          'SELECT $_snapshotColumns FROM efs_repo_snapshot '
          'WHERE workspace_id = ? AND $key = ?',
          [workspaceId, ref],
        );
        if (rows.isNotEmpty) {
          final snapshot = _snapshotFromRow(rows.first);
          return snapshot.state == 'ready' ? snapshot : null;
        }
      }
      return null;
    }, readOnly: true);
  }

  /// Looks up a snapshot by id across all workspaces (COW base
  /// resolution: a fork's base snapshot is owned by its source
  /// workspace's catalog namespace).
  RepoSnapshot? snapshotById(String snapshotId) {
    return _withCatalog((db) {
      final rows = db.select(
        'SELECT $_snapshotColumns FROM efs_repo_snapshot WHERE id = ?',
        [snapshotId],
      );
      if (rows.isEmpty) return null;
      final snapshot = _snapshotFromRow(rows.first);
      return snapshot.state == 'ready' ? snapshot : null;
    }, readOnly: true);
  }

  /// Publishes a sealed snapshot artifact candidate.
  void insertSnapshot({
    required String workspaceId,
    required RepoSnapshot snapshot,
  }) {
    _withCatalog((db) {
      db.execute(
        'INSERT INTO efs_repo_snapshot '
        '(id, workspace_id, name, file_name, source_epoch, source_rev, '
        'audit_seq, captured_us, byte_size, digest, state) '
        'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
        [
          snapshot.id,
          workspaceId,
          snapshot.name,
          snapshot.fileName,
          snapshot.sourceEpoch,
          snapshot.sourceRev,
          snapshot.auditSeq,
          snapshot.capturedUs,
          snapshot.byteSize,
          snapshot.digest,
          snapshot.state,
        ],
      );
    });
  }

  /// Marks a snapshot `deleting` (prevents new generation refs).
  void markSnapshotDeleting(String snapshotId) {
    _withCatalog((db) {
      db.execute(
        "UPDATE efs_repo_snapshot SET state = 'deleting' WHERE id = ?",
        [snapshotId],
      );
    });
  }

  /// Deletes a snapshot row (caller deletes the file first).
  void deleteSnapshot(String snapshotId) {
    _withCatalog((db) {
      db.execute('DELETE FROM efs_repo_snapshot WHERE id = ?', [snapshotId]);
    });
  }

  /// Snapshot ids still referenced as a generation base (pinned).
  Set<String> pinnedSnapshotIds() {
    return _withCatalog((db) {
      return {
        for (final row in db.select(
          'SELECT DISTINCT base_snapshot_id AS b FROM efs_repo_generation '
          'WHERE base_snapshot_id IS NOT NULL',
        ))
          row['b']! as String,
      };
    }, readOnly: true);
  }

  /// Snapshots stuck in `deleting` state (interrupted GC resumes here).
  List<RepoSnapshot> deletingSnapshots() {
    return _withCatalog((db) {
      return [
        for (final row in db.select(
          'SELECT $_snapshotColumns FROM efs_repo_snapshot '
          "WHERE state = 'deleting'",
        ))
          _snapshotFromRow(row),
      ];
    }, readOnly: true);
  }

  /// Catalog file names of every published snapshot artifact.
  Set<String> publishedSnapshotFiles() {
    return _withCatalog((db) {
      return {
        for (final row in db.select(
          'SELECT file_name FROM efs_repo_snapshot',
        ))
          row['file_name']! as String,
      };
    }, readOnly: true);
  }

  /// Catalog file names of every published generation database.
  Set<String> publishedGenerationFiles() {
    return _withCatalog((db) {
      return {
        for (final row in db.select(
          'SELECT file_name FROM efs_repo_generation',
        ))
          row['file_name']! as String,
      };
    }, readOnly: true);
  }
}
