// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

/// Managed-database bootstrap and detection (Phase 2, scaffold slice).
///
/// Scope of this scaffold slice — deliberately narrow, per plan §16:
///
/// * detect-before-write: an existing file is classified (managed /
///   portable-only / unknown / empty) *before* anything is written;
///   unknown revisions are refused, never silently downgraded (§5.4);
/// * fresh bare-mode bootstrap in ONE `BEGIN IMMEDIATE` transaction:
///   portable + managed DDL, `fs_config`, root inode 1, `efs_space`,
///   and the `efs_migration` row with a SHA-256 checksum of the DDL;
/// * WAL + durability pragmas (default `synchronous=FULL`).
///
/// Single-owner fencing (ADR-003): a writable file-backed open holds a
/// reserved transaction on a separate `<db>.owner` control file for the
/// handle's lifetime, so a second writer — same process or another,
/// including through a path alias — fails with `busy` instead of
/// silently corrupting pins/accounting. `:memory:` and read-only opens
/// are exempt (they hold no writable ownership). The reservation is
/// released by the OS/SQLite when the owner dies, abruptly or not; the
/// next owner then runs the bounded startup sweep that reaps dead-owner
/// stages and unpinned nlink-0 inodes before the handle is usable.
///
/// Not yet here (Phase 2 proper): the writer-isolate actor (ADR-002 —
/// this scaffold opens the connection on the caller's isolate).
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../diagnostics.dart';
import '../errors.dart';
import '../workspace/workspace.dart';
import 'schema.dart';
import 'system_database.dart';
import 'txn.dart';

/// Stage rows reaped per startup-sweep transaction (bounded sweep).
const int _sweepStageBatch = 64;

/// Inodes reaped per startup-sweep transaction (bounded sweep).
const int _sweepInodeBatch = 256;

/// Node ceiling for one startup-sweep transaction (mirrors the FS
/// recursive-operation atomic limit).
const int _sweepNodeLimit = 100000;

/// The owner-control lock: a reserved `BEGIN IMMEDIATE` transaction on
/// the separate `<db>.owner` SQLite file, held for the owner's lifetime
/// (ADR-003). The row written inside the transaction is never committed
/// — closing rolls it back, and an abrupt death leaves a hot journal
/// the next acquirer recovers, which is exactly the desired semantics:
/// the lock is the transaction, not the row.
final class _OwnerLock {
  _OwnerLock._(this._db, this.ownerId);

  final Database _db;

  /// Random identity of this owner handle; stamped on stages and audit
  /// runs so the next owner's sweep can tell dead-owner rows apart.
  final String ownerId;

  bool _released = false;

  /// Acquires ownership for the database at [canonicalDataPath], or
  /// throws `busy` when another owner holds it.
  static _OwnerLock acquire(String canonicalDataPath) {
    final ownerId = ManagedDatabase._randomHex(16);
    final Database db;
    try {
      db = Database.open(
        '$canonicalDataPath.owner',
        mode: OpenMode.readWriteCreate,
      );
    } on SqliteException catch (error) {
      throw _wrapOwnerError(error);
    }
    try {
      // Fail fast: a contended owner lock is a definitive `busy`, not a
      // reason to block open for the data busy-timeout.
      db.execute('PRAGMA busy_timeout = 0');
      db.execute(
        'CREATE TABLE IF NOT EXISTS efs_owner ('
        'singleton INTEGER PRIMARY KEY CHECK (singleton = 1), '
        'owner_id TEXT NOT NULL, acquired_us INTEGER NOT NULL, '
        'workspace_id TEXT) STRICT',
      );
      db.execute('BEGIN IMMEDIATE');
      db.execute(
        'INSERT INTO efs_owner (singleton, owner_id, acquired_us, workspace_id) '
        'VALUES (1, ?, ?, NULL) '
        'ON CONFLICT(singleton) DO UPDATE SET '
        'owner_id = excluded.owner_id, '
        'acquired_us = excluded.acquired_us, workspace_id = NULL',
        [ownerId, DateTime.now().toUtc().microsecondsSinceEpoch],
      );
      return _OwnerLock._(db, ownerId);
    } on SqliteException catch (error) {
      db.close();
      throw _wrapOwnerError(error);
    } on Object {
      db.close();
      rethrow;
    }
  }

  static EfsException _wrapOwnerError(SqliteException error) {
    // SQLITE_BUSY (5) / SQLITE_BUSY_SNAPSHOT (517): another owner holds
    // the reserved transaction. Never leak the host/control path.
    if (error.resultCode == 5 || error.extendedResultCode == 517) {
      return const EfsException(
        EfsErrorCode.busy,
        'workspace is owned by another process',
      );
    }
    return EfsException(
      EfsErrorCode.ioError,
      'SQLite operation failed (extended code ${error.extendedResultCode})',
      cause: error,
    );
  }

  /// Records which workspace this owner locked (informational; the
  /// reservation itself is the fence). Still inside the transaction.
  void bindWorkspace(String workspaceId) {
    _db.execute('UPDATE efs_owner SET workspace_id = ? WHERE singleton = 1', [
      workspaceId,
    ]);
  }

  /// Rolls the reservation back and closes the control connection.
  /// Idempotent.
  void release() {
    if (_released) return;
    _released = true;
    try {
      _db.execute('ROLLBACK');
    } on SqliteException {
      // Connection-level failure; closing releases the lock either way.
    }
    _db.close();
  }
}

/// An opened managed database plus its immutable-at-open [info].
final class ManagedDatabase {
  ManagedDatabase._(
    this.database,
    this.info, {
    required this.ownerId,
    this._ownerLock,
  });

  /// The raw SQLite connection. Internal to the `efs` package: callers
  /// outside this package must go through the public `Workspace` API.
  final Database database;

  /// Workspace identity/configuration observed at open.
  final WorkspaceInfo info;

  /// Identity of this handle as workspace owner (stage/audit owner_id).
  /// Fresh per writable open; ephemeral for `:memory:`/read-only.
  final String ownerId;

  final _OwnerLock? _ownerLock;

  bool _closed = false;

  /// Whether [close] has been called.
  bool get isClosed => _closed;

  /// Opens (and, with `options.create`, bootstraps) the database at
  /// [path]. `:memory:` opens an ephemeral database (tests/tools).
  ///
  /// Throws [ArgumentError] for programmer errors in [options]
  /// (unsupported creation chunk size, negative timeout) and
  /// [EfsException] for all database-state failures. Host paths and SQL
  /// are never included in exception messages.
  static ManagedDatabase open(String path, OpenOptions options) {
    if (path.isEmpty) {
      throw ArgumentError.value(path, 'path', 'must not be empty');
    }
    if (options.chunkSize != defaultChunkSize) {
      throw ArgumentError.value(
        options.chunkSize,
        'options.chunkSize',
        'creation chunk size is fixed at $defaultChunkSize until alternate '
            'sizes are qualified (plan §5.1)',
      );
    }
    if (options.busyTimeout.isNegative) {
      throw ArgumentError.value(
        options.busyTimeout,
        'options.busyTimeout',
        'must not be negative',
      );
    }

    SystemSqlite.loaded.requireSupported();
    final isMemory = path == ':memory:';
    final exists = !isMemory && File(path).existsSync();
    final isEmptyFile = exists && File(path).lengthSync() == 0;

    if (!isMemory && !exists && (!options.create || options.readOnly)) {
      throw const EfsException(
        EfsErrorCode.notFound,
        'workspace database does not exist',
      );
    }
    if (isEmptyFile && !options.create) {
      throw const EfsException(
        EfsErrorCode.unsupportedFormat,
        'file is empty and is not an initialized Efs database; '
        'validated import arrives in Phase 8',
      );
    }
    if (!isMemory && options.create && !exists) {
      final parent = p.dirname(path);
      if (parent.isNotEmpty && parent != '.') {
        Directory(parent).createSync(recursive: true);
      }
    }

    // Fence writable file-backed opens before touching the data file:
    // ownership is proven first, so bootstrap/verify/sweep below run
    // under exclusive ownership. `:memory:` and read-only exempt.
    _OwnerLock? ownerLock;
    if (!isMemory && !options.readOnly) {
      ownerLock = _OwnerLock.acquire(_canonicalHostPath(path));
    }
    final ownerId = ownerLock?.ownerId ?? _randomHex(16);

    final mode = options.readOnly
        ? OpenMode.readOnly
        : exists
        ? OpenMode.readWrite
        : OpenMode.readWriteCreate;
    final Database database;
    try {
      database = isMemory
          ? Database.openInMemory()
          : Database.open(path, mode: mode);
    } on SqliteException catch (error) {
      ownerLock?.release();
      throw _wrap(error);
    }

    try {
      _configure(database, options, isMemory: isMemory);
      if (_tableExists(database, 'efs_space')) {
        _verifyPortableConfig(database);
        final latest = _latestMigrationVersion(database);
        if (latest != managedSchemaVersion) {
          if (latest == 1 && !options.readOnly && !isMemory) {
            // Small forward migration under exclusive ownership
            // (plan §5.4): v1 -> v2 adds the COW tables.
            _migrateToV2(database);
          } else {
            throw EfsException(
              EfsErrorCode.unsupportedFormat,
              'unsupported managed schema version '
              '(${latest ?? 'none'}); expected $managedSchemaVersion'
              '${latest == 1 ? '; open writable once to migrate' : ''}',
            );
          }
        }
      } else if (_tableExists(database, 'fs_config')) {
        // A spec-0.4-shaped file without managed extensions: never
        // write-open it directly; validated import is Phase 8 (§5.4).
        throw const EfsException(
          EfsErrorCode.unsupportedFormat,
          'database uses the portable spec-0.4 profile without Efs managed '
          'extensions; validated import arrives in Phase 8',
        );
      } else if (options.create && !options.readOnly) {
        _bootstrap(database);
      } else {
        throw const EfsException(
          EfsErrorCode.unsupportedFormat,
          'file does not contain an Efs database schema',
        );
      }
      final info = _readInfo(database, path, options);
      ownerLock?.bindWorkspace(info.workspaceId);
      if (ownerLock != null) {
        _sweepAfterOwnership(database, diagnostics: options.diagnostics);
      }
      return ManagedDatabase._(
        database,
        info,
        ownerId: ownerId,
        ownerLock: ownerLock,
      );
    } on SqliteException catch (error) {
      database.close();
      ownerLock?.release();
      throw _wrap(error);
    } on Object {
      database.close();
      ownerLock?.release();
      rethrow;
    }
  }

  /// Closes the connection, then releases ownership. Idempotent.
  /// Shutdown order (plan §6): connections first, ownership last.
  void close() {
    if (_closed) return;
    _closed = true;
    try {
      database.close();
    } finally {
      _ownerLock?.release();
    }
  }

  /// Path with `.`/`..`/symlinks resolved as far as the host allows, so
  /// aliases of one data file map to one `<db>.owner` control file.
  static String _canonicalHostPath(String path) {
    final absolute = p.absolute(path);
    try {
      return p.canonicalize(absolute);
    } on Object {
      return p.normalize(absolute);
    }
  }

  static void _diagnose(
    EfsDiagnosticsCallback? diagnostics,
    DiagnosticLevel level,
    String message,
  ) {
    if (diagnostics == null) return;
    try {
      diagnostics(level, message);
    } on Object {
      // Host callbacks must never break engine operation.
    }
  }

  /// Bounded startup sweep after ownership is acquired (plan §5.2/§6):
  /// reap dead-owner `efs_stage` trees, then unpinned nlink-0 inodes
  /// (handle-pinned at the dead owner's death). Every existing stage
  /// at this point belongs to a dead owner — fencing proved no live
  /// owner exists — so all of them are swept. Logical-byte accounting
  /// is untouched: detach already subtracted pinned inodes, and stage
  /// inodes were never counted. No revision bump, no events: recovery
  /// is invisible maintenance, not a user mutation.
  static void _sweepAfterOwnership(
    Database database, {
    EfsDiagnosticsCallback? diagnostics,
  }) {
    var stages = 0;
    while (true) {
      final batch = runWriteTxn(database, (txn) {
        final db = txn.db;
        final rows = db.select(
          'SELECT root_ino FROM efs_stage '
          'ORDER BY created_us, stage_id LIMIT ?',
          [_sweepStageBatch],
        );
        if (rows.isEmpty) return 0;
        var nodes = 0;
        for (final row in rows) {
          final root = row['root_ino'] as int;
          // Breadth-first collect of the staged subtree (bounded).
          final inos = <int>[];
          final queue = [root];
          final seen = {root};
          var head = 0;
          while (head < queue.length) {
            final ino = queue[head++];
            inos.add(ino);
            if (++nodes > _sweepNodeLimit) {
              throw const EfsException(
                EfsErrorCode.quotaExceeded,
                'startup sweep exceeded its bounded batch size',
              );
            }
            final children = db.select(
              'SELECT ino FROM fs_dentry WHERE parent_ino = ?',
              [ino],
            );
            for (final child in children) {
              final childIno = child['ino'] as int;
              if (seen.add(childIno)) queue.add(childIno);
            }
          }
          // Stage row first: it references the root inode (FK).
          db.execute('DELETE FROM efs_stage WHERE root_ino = ?', [root]);
          for (final ino in inos) {
            db.execute('DELETE FROM fs_dentry WHERE parent_ino = ?', [ino]);
          }
          for (final ino in inos) {
            db.execute('DELETE FROM fs_data WHERE ino = ?', [ino]);
            db.execute('DELETE FROM fs_symlink WHERE ino = ?', [ino]);
            db.execute('DELETE FROM efs_inode_rev WHERE ino = ?', [ino]);
            db.execute('DELETE FROM fs_inode WHERE ino = ?', [ino]);
          }
        }
        return rows.length;
      });
      stages += batch;
      if (batch < _sweepStageBatch) break;
    }
    if (stages > 0) {
      _diagnose(
        diagnostics,
        DiagnosticLevel.warning,
        'startup sweep reaped $stages dead-owner stage(s)',
      );
    }

    var inodes = 0;
    while (true) {
      final batch = runWriteTxn(database, (txn) {
        final db = txn.db;
        final rows = db.select(
          'SELECT ino FROM fs_inode WHERE nlink = 0 AND ino <> ? '
          'AND NOT EXISTS (SELECT 1 FROM fs_dentry d WHERE d.ino = fs_inode.ino) '
          'ORDER BY ino LIMIT ?',
          [rootIno, _sweepInodeBatch],
        );
        for (final row in rows) {
          final ino = row['ino'] as int;
          db.execute('DELETE FROM fs_data WHERE ino = ?', [ino]);
          db.execute('DELETE FROM fs_symlink WHERE ino = ?', [ino]);
          db.execute('DELETE FROM efs_inode_rev WHERE ino = ?', [ino]);
          db.execute('DELETE FROM fs_inode WHERE ino = ?', [ino]);
        }
        return rows.length;
      });
      inodes += batch;
      if (batch < _sweepInodeBatch) break;
    }
    if (inodes > 0) {
      _diagnose(
        diagnostics,
        DiagnosticLevel.warning,
        'startup sweep reaped $inodes unpinned zero-link inode(s)',
      );
    }
  }

  static EfsException _wrap(SqliteException error) => EfsException(
    EfsErrorCode.ioError,
    'SQLite operation failed (extended code ${error.extendedResultCode})',
    cause: error,
  );

  static void _configure(
    Database database,
    OpenOptions options, {
    required bool isMemory,
  }) {
    database.execute('PRAGMA foreign_keys = ON');
    database.execute(
      'PRAGMA busy_timeout = ${options.busyTimeout.inMilliseconds}',
    );
    if (isMemory || options.readOnly) return;
    final journal = database.select('PRAGMA journal_mode = WAL');
    final mode = journal.isEmpty ? '' : '${journal.first['journal_mode']}';
    if (mode != 'wal') {
      throw EfsException(
        EfsErrorCode.ioError,
        'could not enable WAL journal mode (got: ${mode.isEmpty ? 'none' : mode})',
      );
    }
    database.execute(
      options.durability == DurabilityMode.full
          ? 'PRAGMA synchronous = FULL'
          : 'PRAGMA synchronous = NORMAL',
    );
  }

  static bool _tableExists(Database database, String name) {
    final rows = database.select(
      "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?",
      [name],
    );
    return rows.isNotEmpty;
  }

  static String? _configValue(Database database, String key) {
    final rows = database.select('SELECT value FROM fs_config WHERE key = ?', [
      key,
    ]);
    if (rows.isEmpty) return null;
    final value = rows.first['value'];
    return value is String ? value : null;
  }

  static void _verifyPortableConfig(Database database) {
    final version = _configValue(database, 'schema_version');
    if (version != portableSchemaVersion) {
      throw EfsException(
        EfsErrorCode.unsupportedFormat,
        'unsupported portable schema_version '
        '(${version ?? 'missing'}); expected $portableSchemaVersion',
      );
    }
    final chunkText = _configValue(database, 'chunk_size');
    final chunkSize = chunkText == null ? null : int.tryParse(chunkText);
    if (chunkSize == null) {
      throw const EfsException(
        EfsErrorCode.corrupt,
        'fs_config.chunk_size is missing or not decimal text',
      );
    }
    if (chunkSize != defaultChunkSize) {
      throw EfsException(
        EfsErrorCode.unsupportedFormat,
        'stored chunk_size $chunkSize is not supported by this build '
        '(only $defaultChunkSize is qualified)',
      );
    }
  }

  static int? _latestMigrationVersion(Database database) {
    final migrations = database.select(
      'SELECT version FROM efs_migration ORDER BY version DESC LIMIT 1',
    );
    if (migrations.isEmpty) return null;
    final latest = migrations.first['version'];
    return latest is int ? latest : null;
  }

  /// Applies migration v1 -> v2 (COW tables) transactionally.
  /// Caller holds exclusive ownership (writable file-backed open).
  static void _migrateToV2(Database database) {
    final nowUs = DateTime.now().toUtc().microsecondsSinceEpoch;
    final hash = sha256
        .convert(utf8.encode(migration2Ddl.join('\n')))
        .toString();
    database.execute('BEGIN IMMEDIATE');
    try {
      for (final statement in migration2Ddl) {
        database.execute(statement);
      }
      database.execute(
        'INSERT INTO efs_migration(version, applied_us, migration_hash) '
        'VALUES (?, ?, ?)',
        [managedSchemaVersion, nowUs, hash],
      );
      database.execute('COMMIT');
    } on Object {
      try {
        database.execute('ROLLBACK');
      } on SqliteException {
        // Connection-level failure; original error propagates.
      }
      rethrow;
    }
  }

  static void _bootstrap(Database database) {
    final nowUs = DateTime.now().toUtc().microsecondsSinceEpoch;
    final nowSec = nowUs ~/ 1000000;
    final nowNsec = (nowUs % 1000000) * 1000;
    final workspaceId = _randomHex(16);
    final epoch = _randomHex(16);
    final migrationHash = sha256
        .convert(utf8.encode([...portableDdl, ...managedDdl].join('\n')))
        .toString();

    database.execute('BEGIN IMMEDIATE');
    try {
      for (final statement in [...portableDdl, ...managedDdl]) {
        database.execute(statement);
      }
      database.execute(
        'INSERT INTO fs_config(key, value) VALUES (?, ?), (?, ?)',
        [
          'schema_version',
          portableSchemaVersion,
          'chunk_size',
          '$defaultChunkSize',
        ],
      );
      database.execute(
        '''INSERT INTO fs_inode
             (ino, mode, nlink, uid, gid, size,
              atime, mtime, ctime, rdev,
              atime_nsec, mtime_nsec, ctime_nsec)
           VALUES (?, ?, 1, 0, 0, 0, ?, ?, ?, 0, ?, ?, ?)''',
        [rootIno, rootMode, nowSec, nowSec, nowSec, nowNsec, nowNsec, nowNsec],
      );
      database.execute('INSERT INTO efs_inode_rev(ino, rev) VALUES (?, 1)', [
        rootIno,
      ]);
      database.execute(
        '''INSERT INTO efs_space
             (singleton, workspace_id, epoch, profile, revision,
              event_floor, logical_bytes)
           VALUES (1, ?, ?, ?, 0, 0, 0)''',
        [workspaceId, epoch, profileDense],
      );
      database.execute(
        'INSERT INTO efs_migration(version, applied_us, migration_hash) '
        'VALUES (?, ?, ?)',
        [managedSchemaVersion, nowUs, migrationHash],
      );
      database.execute('COMMIT');
    } on Object {
      try {
        database.execute('ROLLBACK');
      } on SqliteException {
        // Connection-level failure; the original error propagates.
      }
      rethrow;
    }
  }

  static WorkspaceInfo _readInfo(
    Database database,
    String path,
    OpenOptions options,
  ) {
    final rows = database.select(
      'SELECT workspace_id, epoch, profile, revision FROM efs_space '
      'WHERE singleton = 1',
    );
    if (rows.isEmpty) {
      throw const EfsException(
        EfsErrorCode.corrupt,
        'efs_space row is missing',
      );
    }
    final row = rows.first;
    final workspaceId = row['workspace_id'];
    final epoch = row['epoch'];
    final profile = row['profile'];
    final revision = row['revision'];
    if (workspaceId is! String ||
        epoch is! String ||
        profile is! String ||
        revision is! int) {
      throw const EfsException(
        EfsErrorCode.corrupt,
        'efs_space row has unexpected column types',
      );
    }
    return WorkspaceInfo(
      path: path,
      workspaceId: workspaceId,
      epoch: epoch,
      revision: revision,
      chunkSize: defaultChunkSize,
      schemaVersion: portableSchemaVersion,
      profile: profile,
      durability: options.durability,
      readOnly: options.readOnly,
    );
  }

  static String _randomHex(int byteCount) {
    final random = Random.secure();
    final buffer = StringBuffer();
    for (var i = 0; i < byteCount; i++) {
      buffer.write(random.nextInt(256).toRadixString(16).padLeft(2, '0'));
    }
    return buffer.toString();
  }
}
