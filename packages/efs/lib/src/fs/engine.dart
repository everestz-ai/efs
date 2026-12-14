// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

/// The canonical Dart FS engine (plan §4, Phases 3-4 slice).
///
/// Runs directly on the workspace connection (the Phase 2 writer-isolate
/// actor will wrap this same synchronous core; see `src/db/database.dart`).
/// Every mutation is one `BEGIN IMMEDIATE` transaction including its
/// `efs_event` rows, inode/workspace revision bumps, and `efs_space`
/// logical-byte accounting. Transaction bodies never `await`, so no
/// other operation can interleave on this isolate mid-transaction.
///
/// Handles pin inodes through an in-memory refcount owned here: an
/// nlink-0 inode survives until its last handle closes (or a staged
/// publish adopts it). `openRead(consistency: snapshot)` pins through a
/// dedicated read-only connection holding a read transaction (file-backed
/// databases); on `:memory:` it falls back to revision-checked windows
/// until reader isolates land — still never a mixed read.
library;

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import '../db/schema.dart';
import '../db/system_database.dart';
import '../db/txn.dart';
import '../errors.dart';
import '../events.dart';
import '../workspace/workspace.dart';
import 'chunks.dart';
import 'path.dart';
import 'resolver.dart';
import 'types.dart';

/// Maximum payload of one streaming/handle window (plan §4 bounded).
const int maxWindowBytes = 1024 * 1024;

/// Node cap for one recursive remove/copy atomic transaction.
const int recursiveNodeLimit = 100000;

/// Depth cap for recursive copy/remove walks.
const int maxTreeDepth = 512;

/// Per-transaction byte window while staging a streamed replacement.
const int stageWindowBytes = 256 * 1024;

/// Sanity ceiling on a single file's logical size (quota arithmetic and
/// dense zero-fill remain bounded by this; no workspace quota limit is
/// configured in this slice, so logical bytes are tracked, not capped).
const int maxFileSizeBytes = 1 << 48;

String _randomHex(int byteCount) {
  final random = Random.secure();
  final buffer = StringBuffer();
  for (var i = 0; i < byteCount; i++) {
    buffer.write(random.nextInt(256).toRadixString(16).padLeft(2, '0'));
  }
  return buffer.toString();
}

final class _Stamp {
  const _Stamp(this.us);
  final int us;
  int get sec => us ~/ 1000000;
  int get nsec => (us % 1000000) * 1000;
}

_Stamp _now() => _Stamp(DateTime.now().toUtc().microsecondsSinceEpoch);

/// Per-write-transaction context over the shared [WriteTxn] primitives
/// (`db/txn.dart`): one sampled time for the whole op, lazy one-time
/// workspace revision bump before the first event, and logical-byte
/// adjustment.
final class _WriteCtx {
  _WriteCtx(this._engine, this._txn);

  final FsEngine _engine;
  final WriteTxn _txn;

  int get stampUs => _txn.timeUs;

  void event(
    String kind, {
    String? subject,
    String? destination,
    int? ino,
    String? callId,
  }) {
    _txn.bumpRevision();
    if (callId != null) assertAuditCallExists(_txn.db, callId);
    _txn.insertEvent(
      domain: ChangeDomain.fs,
      kind: kind,
      subject: subject,
      destination: destination,
      ino: ino,
      callId: callId,
    );
    if (callId != null) {
      _txn.recordAuditChangeDetail(callId, _txn.lastEventOrdinal, {
        'domain': 'fs',
        'kind': kind,
        'subject': subject,
        'destination': destination,
        'ino': ino,
      });
    }
  }

  void adjustLogical(int delta) => _engine._adjustLogical(delta);
}

/// Canonical filesystem engine over one managed connection.
final class FsEngine implements VirtualFileSystem {
  FsEngine({
    required this._db,
    required WorkspaceInfo info,
    this._onCommitted,
    String? ownerId,
    Database? baseDatabase,
    this._onCloseBase,
  }) : _info = info,
       _epochCache = info.epoch,
       _revisionCache = info.revision,
       _ownerId = ownerId ?? _randomHex(16),
       _baseDb = baseDatabase;

  final Database _db;
  final WorkspaceInfo _info;
  final String _ownerId;

  /// COW base snapshot connection (read-only), or null for dense
  /// workspaces. Owned by the caller via [onCloseBase] (Phase 9).
  final Database? _baseDb;
  final void Function()? _onCloseBase;

  /// Per-inode inherited-range cache (`efs_content_ref` rows are
  /// immutable except truncate-clipping, which updates the cache).
  final Map<int, ({int baseIno, int inheritBytes})?> _refs = {};

  /// Whether this engine resolves inherited COW content.
  bool get isCow => _baseDb != null;

  /// The COW base connection (internal; snapshot materialization).
  Database? get baseDatabase => _baseDb;

  /// Post-commit wake (the shared watch hub's publish) invoked after
  /// every mutating transaction commits.
  final void Function()? _onCommitted;

  String _epochCache;
  int _revisionCache;
  bool _closed = false;
  final Map<int, int> _pins = {};

  /// Whether [close] has been called.
  bool get isClosed => _closed;

  /// Whether any file handle currently pins an inode (managed
  /// restore fences on this: plan §9 restore settles handles first).
  bool get hasOpenHandles => _pins.values.any((count) => count > 0);

  /// Current generation epoch (cached once closed, including when the
  /// underlying database was closed through another handle).
  String get epoch {
    _refreshSpaceCache();
    return _epochCache;
  }

  /// Current committed workspace revision (cached once closed).
  int get revision {
    _refreshSpaceCache();
    return _revisionCache;
  }

  void _refreshSpaceCache() {
    if (_closed) return;
    try {
      final space = readSpace(_db);
      _epochCache = space.epoch;
      _revisionCache = space.revision;
    } on SqliteException {
      _closed = true;
    }
  }

  /// Stops admission and drops handle pins. Idempotent. Unlinked
  /// handle-pinned inodes become orphans for the Phase 2 startup sweep.
  /// Closes the COW base connection (owned via the attach callback).
  void close() {
    if (_closed) return;
    _closed = true;
    _pins.clear();
    _refs.clear();
    _onCloseBase?.call();
  }

  /// Inherited-range descriptor for [ino] on [db] (branch database),
  /// or null when the inode has no `efs_content_ref` row. Cached;
  /// truncate updates the cached range in lockstep with the row.
  ({int baseIno, int inheritBytes})? _refFor(Database db, int ino) {
    if (_baseDb == null) return null;
    if (_refs.containsKey(ino)) return _refs[ino];
    final rows = db.select(
      'SELECT base_ino, inherit_bytes FROM efs_content_ref WHERE ino = ?',
      [ino],
    );
    final ref = rows.isEmpty
        ? null
        : (
            baseIno: rows.first['base_ino'] as int,
            inheritBytes: rows.first['inherit_bytes'] as int,
          );
    _refs[ino] = ref;
    return ref;
  }

  /// Chunk bytes as seen by this workspace: local row first, then the
  /// inherited base range `[0, inherit_bytes)`, then absent (zeros).
  /// Used for reads and for splice read-modify-write ( materializing
  /// touched chunks locally as a side effect of writing).
  Uint8List? _readResolvedChunk(Database db, int ino, int chunkIndex) {
    final local = readChunk(db, ino, chunkIndex);
    if (local != null) return local;
    final base = _baseDb;
    if (base == null) return null;
    final ref = _refFor(db, ino);
    if (ref == null) return null;
    final cs = _info.chunkSize;
    final start = chunkIndex * cs;
    if (start >= ref.inheritBytes) return null;
    final baseChunk = readChunk(base, ref.baseIno, chunkIndex);
    if (baseChunk == null) return null;
    final remaining = ref.inheritBytes - start;
    return remaining < baseChunk.length
        ? Uint8List.sublistView(baseChunk, 0, remaining)
        : baseChunk;
  }

  /// Resolved chunk read on the branch connection (internal: COW
  /// export/materialization in the snapshot engine).
  Uint8List? readResolvedChunk(int ino, int chunkIndex) =>
      _readResolvedChunk(_db, ino, chunkIndex);

  // ---------------------------------------------------------------- tools

  void _checkOpen() {
    if (_closed) {
      throw const EfsException(
        EfsErrorCode.staleHandle,
        'workspace is closed',
      );
    }
  }

  void _checkWritable() {
    _checkOpen();
    if (_info.readOnly) {
      throw const EfsException(
        EfsErrorCode.readOnly,
        'workspace was opened read-only',
      );
    }
  }

  static EfsException _mapSqlite(SqliteException error) {
    final code = switch (error.extendedResultCode) {
      2067 => EfsErrorCode.alreadyExists, // SQLITE_CONSTRAINT_UNIQUE
      787 => EfsErrorCode.corrupt, // SQLITE_CONSTRAINT_FOREIGNKEY
      _ =>
        error.resultCode ==
                5 // SQLITE_BUSY
            ? EfsErrorCode.busy
            : EfsErrorCode.ioError,
    };
    return EfsException(
      code,
      'SQLite operation failed (extended code ${error.extendedResultCode})',
      cause: error,
    );
  }

  T _read<T>(T Function(Database db) body) {
    _checkOpen();
    return runReadTxn(_db, () => body(_db));
  }

  T _write<T>(T Function(Database db, _WriteCtx ctx) body) {
    _checkWritable();
    late WriteTxn txn;
    final result = runWriteTxn(_db, (t) {
      txn = t;
      return body(t.db, _WriteCtx(this, t));
    });
    if (txn.mutated) _onCommitted?.call();
    return result;
  }

  /// Runs [body] in its own write transaction and wakes watchers after
  /// commit — the standalone-ops counterpart of the txn-scoped `apply*`
  /// methods below (which `WriteBatch` calls inside the batch txn).
  T _writeTxn<T>(T Function(WriteTxn txn) body) {
    _checkWritable();
    late WriteTxn txn;
    final result = runWriteTxn(_db, (t) {
      txn = t;
      return body(t);
    });
    if (txn.mutated) _onCommitted?.call();
    return result;
  }

  String _epochOf(Database db) => readSpace(db).epoch;

  FsResolver _resolver(Database db) => FsResolver(db, generation: _epochOf(db));

  void _adjustLogical(int delta) {
    if (delta == 0) return;
    _db.execute(
      'UPDATE efs_space SET logical_bytes = logical_bytes + ? '
      'WHERE singleton = 1',
      [delta],
    );
  }

  void _bumpInodeRev(Database db, int ino) {
    db.execute('UPDATE efs_inode_rev SET rev = rev + 1 WHERE ino = ?', [ino]);
    if (db.updatedRows == 0) {
      db.execute('INSERT INTO efs_inode_rev (ino, rev) VALUES (?, 1)', [ino]);
    }
  }

  /// Updates selected inode columns; ctime/revision bump unless disabled.
  void _updateInode(
    Database db,
    int ino, {
    int? size,
    int? mode,
    int? nlink,
    int? uid,
    int? gid,
    int? atimeUs,
    int? mtimeUs,
    required int ctimeUs,
    bool bumpRev = true,
  }) {
    final sets = <String>[];
    final params = <Object?>[];
    void setPair(String column, int us) {
      sets.add('$column = ?');
      params.add(us ~/ 1000000);
      sets.add('${column}_nsec = ?');
      params.add((us % 1000000) * 1000);
    }

    if (size != null) {
      sets.add('size = ?');
      params.add(size);
    }
    if (mode != null) {
      sets.add('mode = ?');
      params.add(mode);
    }
    if (nlink != null) {
      sets.add('nlink = ?');
      params.add(nlink);
    }
    if (uid != null) {
      sets.add('uid = ?');
      params.add(uid);
    }
    if (gid != null) {
      sets.add('gid = ?');
      params.add(gid);
    }
    if (atimeUs != null) setPair('atime', atimeUs);
    if (mtimeUs != null) setPair('mtime', mtimeUs);
    setPair('ctime', ctimeUs);
    params.add(ino);
    db.execute('UPDATE fs_inode SET ${sets.join(', ')} WHERE ino = ?', params);
    if (bumpRev) _bumpInodeRev(db, ino);
  }

  int _insertInode(
    Database db, {
    required int mode,
    required int nlink,
    int size = 0,
    required _Stamp stamp,
    String? symlinkTarget,
  }) {
    db.execute(
      'INSERT INTO fs_inode (mode, nlink, uid, gid, size, '
      'atime, mtime, ctime, rdev, atime_nsec, mtime_nsec, ctime_nsec) '
      'VALUES (?, ?, 0, 0, ?, ?, ?, ?, 0, ?, ?, ?)',
      [
        mode,
        nlink,
        size,
        stamp.sec,
        stamp.sec,
        stamp.sec,
        stamp.nsec,
        stamp.nsec,
        stamp.nsec,
      ],
    );
    final ino = db.lastInsertRowId;
    db.execute('INSERT INTO efs_inode_rev (ino, rev) VALUES (?, 1)', [ino]);
    if (symlinkTarget != null) {
      db.execute('INSERT INTO fs_symlink (ino, target) VALUES (?, ?)', [
        ino,
        symlinkTarget,
      ]);
    }
    return ino;
  }

  int _insertDentry(Database db, int parentIno, String name, int ino) {
    db.execute(
      'INSERT INTO fs_dentry (name, parent_ino, ino) VALUES (?, ?, ?)',
      [name, parentIno, ino],
    );
    return db.lastInsertRowId;
  }

  void _touchDir(Database db, int parentIno, _Stamp stamp) {
    _updateInode(db, parentIno, ctimeUs: stamp.us);
  }

  bool _isStaged(Database db, int ino) {
    final rows = db.select('SELECT 1 FROM efs_stage WHERE root_ino = ?', [ino]);
    return rows.isNotEmpty;
  }

  int _pinCount(int ino) => _pins[ino] ?? 0;

  void _pin(int ino) => _pins[ino] = _pinCount(ino) + 1;

  void _unpin(int ino) {
    final count = _pinCount(ino);
    if (count <= 1) {
      _pins.remove(ino);
    } else {
      _pins[ino] = count - 1;
    }
  }

  void _reapInode(Database db, int ino) {
    _refs.remove(ino);
    db.execute('DELETE FROM fs_data WHERE ino = ?', [ino]);
    db.execute('DELETE FROM fs_symlink WHERE ino = ?', [ino]);
    db.execute('DELETE FROM efs_inode_rev WHERE ino = ?', [ino]);
    db.execute('DELETE FROM fs_inode WHERE ino = ?', [ino]);
  }

  /// Removes an entry's dentry with link-count/logical accounting; reaps
  /// the inode when it reaches zero links unpinned and unstaged.
  void _detachEntry(
    Database db,
    _WriteCtx ctx,
    ResolvedEntry entry, {
    bool touchParent = true,
  }) {
    final stat = entry.stat;
    final ino = entry.ino;
    final dentryId = entry.dentryId;
    if (stat == null || ino == null || dentryId == null) {
      throw const EfsException(
        EfsErrorCode.corrupt,
        'detach requires a resolved entry with a dentry',
      );
    }
    db.execute('DELETE FROM fs_dentry WHERE id = ?', [dentryId]);
    if (stat.linkCount <= 1) {
      if (stat.type == FileType.regular) ctx.adjustLogical(-stat.size);
      if (_pinCount(ino) == 0 && !_isStaged(db, ino)) {
        _reapInode(db, ino);
      } else {
        // Pinned by an open handle: the inode lives on with nlink 0
        // until the last handle closes (then _reapIfUnpinned reaps it).
        _updateInode(db, ino, nlink: 0, ctimeUs: ctx.stampUs);
      }
    } else {
      _updateInode(
        db,
        ino,
        nlink: stat.linkCount - 1,
        ctimeUs: ctx.stampUs,
      );
    }
    if (touchParent) _touchDir(db, entry.parentIno, _Stamp(ctx.stampUs));
  }

  /// Splices [bytes] at [offset] (dense zero fill for gaps); returns the
  /// new logical size. Metadata/accounting is the caller's job.
  int _spliceWrite(
    Database db,
    int ino,
    int oldSize,
    int offset,
    Uint8List bytes,
  ) {
    if (bytes.isEmpty) return oldSize;
    final cs = _info.chunkSize;
    final end = offset + bytes.length;
    if (end > maxFileSizeBytes) {
      throw const EfsException(
        EfsErrorCode.quotaExceeded,
        'file size limit exceeded',
      );
    }
    final newSize = max(oldSize, end);
    if (offset > oldSize) fillZeroRange(db, cs, ino, oldSize, offset);
    final first = offset ~/ cs;
    final last = (end - 1) ~/ cs;
    for (var index = first; index <= last; index++) {
      final desired = min(cs, newSize - index * cs);
      final buffer = Uint8List(cs);
      final stored = _readResolvedChunk(db, ino, index);
      if (stored != null) {
        buffer.setRange(0, min(cs, stored.length), stored);
      }
      final chunkStart = index * cs;
      final spliceLo = max(offset, chunkStart);
      final spliceHi = min(end, chunkStart + cs);
      buffer.setRange(
        spliceLo - chunkStart,
        spliceHi - chunkStart,
        bytes,
        spliceLo - offset,
      );
      writeChunk(db, ino, index, Uint8List.sublistView(buffer, 0, desired));
    }
    return newSize;
  }

  void _applySizeChange(
    Database db,
    _WriteCtx ctx,
    int ino,
    FileStat stat,
    int newSize,
  ) {
    _updateInode(
      db,
      ino,
      size: newSize,
      mtimeUs: ctx.stampUs,
      ctimeUs: ctx.stampUs,
    );
    if (stat.linkCount > 0 && stat.type == FileType.regular) {
      ctx.adjustLogical(newSize - stat.size);
    }
  }

  void _truncateInode(
    Database db,
    _WriteCtx ctx,
    int ino,
    FileStat stat,
    int newLength,
  ) {
    if (newLength == stat.size) return;
    if (newLength > maxFileSizeBytes) {
      throw const EfsException(
        EfsErrorCode.quotaExceeded,
        'file size limit exceeded',
      );
    }
    final cs = _info.chunkSize;
    if (newLength < stat.size) {
      // COW: clip the inherited range in the same transaction so a
      // later re-expansion reads zeros, never resurrected base bytes.
      if (isCow) {
        db.execute(
          'UPDATE efs_content_ref SET inherit_bytes = '
          'MIN(inherit_bytes, ?) WHERE ino = ?',
          [newLength, ino],
        );
        final cached = _refs[ino];
        if (cached != null) {
          _refs[ino] = (
            baseIno: cached.baseIno,
            inheritBytes: min(cached.inheritBytes, newLength),
          );
        }
      }
      final keep = newLength == 0 ? 0 : (newLength + cs - 1) ~/ cs;
      deleteChunksFrom(db, ino, keep);
      final remainder = newLength % cs;
      if (remainder != 0) {
        final stored = _readResolvedChunk(db, ino, keep - 1);
        // >= (not >): on COW the resolved chunk may already be
        // clamped to the remainder by inherit_bytes, but it still
        // must be materialized locally to satisfy dense layout.
        if (stored != null && stored.length >= remainder) {
          writeChunk(
            db,
            ino,
            keep - 1,
            Uint8List.sublistView(stored, 0, remainder),
          );
        }
      }
    } else {
      fillZeroRange(db, cs, ino, stat.size, newLength);
    }
    _applySizeChange(db, ctx, ino, stat, newLength);
  }

  void _writeWhole(Database db, int ino, Uint8List bytes) {
    final cs = _info.chunkSize;
    deleteChunksFrom(db, ino, 0);
    var pos = 0;
    while (pos < bytes.length) {
      final end = min(bytes.length, pos + cs);
      writeChunk(db, ino, pos ~/ cs, Uint8List.sublistView(bytes, pos, end));
      pos = end;
    }
  }

  void _copyChunks(Database db, int srcIno, int dstIno, int size) {
    final cs = _info.chunkSize;
    var pos = 0;
    while (pos < size) {
      final index = pos ~/ cs;
      final want = min(cs, size - pos);
      final out = Uint8List(want);
      final stored = _readResolvedChunk(db, srcIno, index);
      if (stored != null) {
        out.setRange(0, min(want, stored.length), stored);
      }
      writeChunk(db, dstIno, index, out);
      pos += want;
    }
  }

  int _createRegular(
    Database db,
    _WriteCtx ctx,
    int parentIno,
    String name,
    int perm,
  ) {
    final stamp = _Stamp(ctx.stampUs);
    final ino = _insertInode(
      db,
      mode: fileTypeRegular | (perm & permissionMask),
      nlink: 1,
      stamp: stamp,
    );
    _insertDentry(db, parentIno, name, ino);
    _touchDir(db, parentIno, stamp);
    return ino;
  }

  int _createDir(
    Database db,
    _WriteCtx ctx,
    int parentIno,
    String name,
    int perm,
  ) {
    final stamp = _Stamp(ctx.stampUs);
    final ino = _insertInode(
      db,
      mode: fileTypeDirectory | (perm & permissionMask),
      nlink: 1,
      stamp: stamp,
    );
    _insertDentry(db, parentIno, name, ino);
    _touchDir(db, parentIno, stamp);
    return ino;
  }

  /// Creates every missing directory along [path] (including the final
  /// component) inside the caller's transaction. Intermediate modes use
  /// [defaultDirectoryMode]; the final component uses [finalMode].
  ({int ino, bool created}) _ensureDirs(
    Database db,
    _WriteCtx ctx,
    VirtualPath path, {
    int finalMode = defaultDirectoryMode,
  }) {
    final resolver = _resolver(db);
    var created = false;
    var ino = rootIno;
    for (var i = 1; i <= path.components.length; i++) {
      final prefix = VirtualPath.parse(
        '/${path.components.take(i).join('/')}',
      );
      FileStat stat;
      try {
        final resolved = resolver.resolve(prefix);
        stat = resolved.stat!;
        ino = resolved.ino!;
      } on EfsException catch (e) {
        if (e.code != EfsErrorCode.notFound) rethrow;
        final entry = resolver.resolveEntry(prefix);
        if (entry.found) {
          stat = entry.stat!;
          ino = entry.ino!;
        } else {
          ino = _createDir(
            db,
            ctx,
            entry.parentIno,
            entry.name!,
            i == path.components.length ? finalMode : defaultDirectoryMode,
          );
          created = true;
          continue;
        }
      }
      if (stat.type != FileType.directory) {
        throw EfsException(
          EfsErrorCode.notDirectory,
          'path component is not a directory',
          path: prefix.value,
        );
      }
    }
    return (ino: ino, created: created);
  }

  VirtualPath _parse(String path) => VirtualPath.parse(path);

  void _requireRegular(FileStat stat, String pathValue) {
    if (stat.type == FileType.directory) {
      throw EfsException(
        EfsErrorCode.isDirectory,
        'path is a directory',
        path: pathValue,
      );
    }
    if (stat.type != FileType.regular) {
      throw EfsException(
        EfsErrorCode.unsupported,
        'special file types are not supported for I/O',
        path: pathValue,
      );
    }
  }

  // ------------------------------------------------------------- metadata

  @override
  Future<FileStat> stat(String path) async {
    final parsed = _parse(path);
    return _read((db) => _resolver(db).resolve(parsed).stat!);
  }

  @override
  Future<FileStat> lstat(String path) async {
    final parsed = _parse(path);
    return _read(
      (db) => _resolver(db).resolve(parsed, followFinal: false).stat!,
    );
  }

  @override
  Future<bool> exists(String path) async {
    final parsed = _parse(path);
    try {
      _read((db) => _resolver(db).resolve(parsed));
      return true;
    } on EfsException catch (e) {
      if (e.code == EfsErrorCode.notFound) return false;
      rethrow;
    }
  }

  String _encodeCursor(int ino, int revision, String afterName) {
    final encoded = base64Url.encode(utf8.encode(afterName));
    return 'v1.$ino.$revision.$encoded';
  }

  ({int ino, int revision, String after}) _decodeCursor(String cursor) {
    EfsException invalid() => const EfsException(
      EfsErrorCode.invalidPath,
      'malformed directory cursor',
    );
    final parts = cursor.split('.');
    if (parts.length != 4 || parts[0] != 'v1') throw invalid();
    final ino = int.tryParse(parts[1]);
    final revision = int.tryParse(parts[2]);
    if (ino == null || revision == null) throw invalid();
    String after;
    try {
      after = utf8.decode(base64Url.decode(parts[3]));
    } on FormatException {
      throw invalid();
    }
    return (ino: ino, revision: revision, after: after);
  }

  @override
  Future<DirectoryPage> list(
    String path, {
    String? cursor,
    int limit = 100,
  }) async {
    if (limit <= 0) {
      throw ArgumentError.value(limit, 'limit', 'must be positive');
    }
    final effectiveLimit = min(limit, 10000);
    final parsed = _parse(path);
    return _read((db) {
      final resolver = _resolver(db);
      final resolved = resolver.resolve(parsed);
      final stat = resolved.stat!;
      if (stat.type != FileType.directory) {
        throw EfsException(
          EfsErrorCode.notDirectory,
          'path is not a directory',
          path: path,
        );
      }
      String? after;
      if (cursor != null) {
        final decoded = _decodeCursor(cursor);
        if (decoded.ino != stat.ino) {
          throw const EfsException(
            EfsErrorCode.invalidPath,
            'directory cursor belongs to another directory',
          );
        }
        if (decoded.revision != stat.revision) {
          throw const EfsException(
            EfsErrorCode.staleRead,
            'directory changed since the cursor was issued',
          );
        }
        after = decoded.after;
      }
      const columns = 'd.name AS name, d.ino AS ino, i.mode AS mode';
      final rows = after == null
          ? db.select(
              'SELECT $columns FROM fs_dentry d '
              'JOIN fs_inode i ON i.ino = d.ino '
              'WHERE d.parent_ino = ? ORDER BY d.name LIMIT ?',
              [stat.ino, effectiveLimit + 1],
            )
          : db.select(
              'SELECT $columns FROM fs_dentry d '
              'JOIN fs_inode i ON i.ino = d.ino '
              'WHERE d.parent_ino = ? AND d.name > ? ORDER BY d.name LIMIT ?',
              [stat.ino, after, effectiveLimit + 1],
            );
      final hasMore = rows.length > effectiveLimit;
      final pageRows = hasMore ? rows.take(effectiveLimit) : rows;
      final entries = [
        for (final row in pageRows)
          DirectoryEntry(
            name: row['name'] as String,
            ino: row['ino'] as int,
            type: fileTypeOfMode(row['mode'] as int),
          ),
      ];
      return DirectoryPage(
        entries: entries,
        nextCursor: hasMore
            ? _encodeCursor(stat.ino, stat.revision, entries.last.name)
            : null,
        revision: stat.revision,
      );
    });
  }

  // ---------------------------------------------------------------- reads

  @override
  Future<Uint8List> readFile(
    String path, {
    int maxBytes = maxReadFileBytes,
  }) async {
    if (maxBytes < 0) {
      throw ArgumentError.value(maxBytes, 'maxBytes', 'must not be negative');
    }
    final parsed = _parse(path);
    return _read((db) {
      final stat = _resolver(db).resolve(parsed).stat!;
      _requireRegular(stat, path);
      if (stat.size > maxBytes) {
        throw EfsException(
          EfsErrorCode.quotaExceeded,
          'file exceeds the readFile size cap; use openRead',
          path: path,
        );
      }
      return readChunkRange(
        db,
        _info.chunkSize,
        stat.ino,
        stat.size,
        0,
        stat.size,
        resolveChunk: (ino, idx) => _readResolvedChunk(db, ino, idx),
      );
    });
  }

  @override
  Stream<Uint8List> openRead(
    String path, {
    ByteRange? range,
    ReadConsistency consistency = ReadConsistency.snapshot,
  }) => _openRead(path, range, consistency);

  Stream<Uint8List> _openRead(
    String path,
    ByteRange? range,
    ReadConsistency consistency,
  ) async* {
    final parsed = _parse(path);
    // COW workspaces skip the aux pinned connection: its snapshot of
    // the branch DB cannot see ref clips mid-stream coherently with
    // the ref cache; the revision-checked latest path resolves
    // inherited chunks and detects changes instead.
    final usePinned =
        consistency == ReadConsistency.snapshot &&
        _info.path != ':memory:' &&
        !isCow;

    if (usePinned) {
      Database? aux;
      try {
        try {
          aux = Database.open(_info.path, mode: OpenMode.readOnly);
          aux.execute('PRAGMA busy_timeout = 5000');
          aux.execute('BEGIN');
        } on SqliteException catch (error) {
          throw _mapSqlite(error);
        }
        final conn = aux;
        final stat = FsResolver(
          conn,
          generation: _epochOf(conn),
        ).resolve(parsed).stat!;
        _requireRegular(stat, path);
        final start = min(range?.start ?? 0, stat.size);
        final end = min(range?.end ?? stat.size, stat.size);
        var offset = start;
        while (offset < end) {
          final length = min(maxWindowBytes, end - offset);
          yield readChunkRange(
            conn,
            _info.chunkSize,
            stat.ino,
            stat.size,
            offset,
            length,
          );
          offset += length;
        }
        return;
      } on SqliteException catch (error) {
        throw _mapSqlite(error);
      } finally {
        final conn = aux;
        if (conn != null) {
          try {
            conn.execute('ROLLBACK');
          } on SqliteException {
            // Already finished; closing releases the snapshot either way.
          }
          conn.close();
        }
      }
    }

    // Latest (and snapshot on :memory: until reader isolates land):
    // revision verified before every window — never a mixed read.
    final captured = _read((db) {
      final stat = _resolver(db).resolve(parsed).stat!;
      _requireRegular(stat, path);
      return (ino: stat.ino, revision: stat.revision, size: stat.size);
    });
    final start = min(range?.start ?? 0, captured.size);
    final end = min(range?.end ?? captured.size, captured.size);
    var offset = start;
    while (offset < end) {
      final length = min(maxWindowBytes, end - offset);
      final windowOffset = offset;
      final bytes = _read((db) {
        final generation = _epochOf(db);
        FileStat now;
        try {
          now = loadInodeStat(db, generation, captured.ino);
        } on EfsException catch (e) {
          if (e.code == EfsErrorCode.notFound) {
            throw const EfsException(
              EfsErrorCode.staleRead,
              'inode disappeared during streaming read',
            );
          }
          rethrow;
        }
        if (now.revision != captured.revision) {
          throw const EfsException(
            EfsErrorCode.staleRead,
            'file changed during streaming read',
          );
        }
        return readChunkRange(
          db,
          _info.chunkSize,
          captured.ino,
          captured.size,
          windowOffset,
          length,
          resolveChunk: (ino, idx) => _readResolvedChunk(db, ino, idx),
        );
      });
      yield bytes;
      offset += length;
    }
  }

  // --------------------------------------------------------------- writes

  @override
  Future<void> writeFile(
    String path,
    Uint8List bytes, {
    WriteFileOptions options = const WriteFileOptions(),
  }) async {
    _checkWritable();
    if (bytes.length > maxFileSizeBytes) {
      throw const EfsException(
        EfsErrorCode.quotaExceeded,
        'file size limit exceeded',
      );
    }
    final parsed = _parse(path);
    _writeTxn(
      (txn) => applyWriteFile(txn, parsed, path, bytes, options: options),
    );
  }

  /// Applies a whole-file write inside [txn] (standalone ops wrap this
  /// in their own transaction; `WriteBatch` calls it in the batch txn).
  /// With [callId], the event is attributed to that audit call.
  void applyWriteFile(
    WriteTxn txn,
    VirtualPath parsed,
    String path,
    Uint8List bytes, {
    WriteFileOptions options = const WriteFileOptions(),
    String? callId,
  }) {
    final db = txn.db;
    final ctx = _WriteCtx(this, txn);
    {
      final resolver = _resolver(db);
      if (options.createParents && parsed.components.length > 1) {
        final parentComponents =
            parsed.components.last == '.' || parsed.components.last == '..'
            ? parsed.components
            : parsed.components.take(parsed.components.length - 1);
        _ensureDirs(
          db,
          ctx,
          VirtualPath.parse('/${parentComponents.join('/')}'),
        );
      }
      final resolved = resolver.resolve(
        parsed,
        missingFinalOk: true,
      );
      if (parsed.trailingSlash && !resolved.found) {
        throw EfsException(
          EfsErrorCode.notDirectory,
          'trailing slash requires a directory',
          path: path,
        );
      }
      final stamp = _Stamp(ctx.stampUs);
      if (resolved.found) {
        final stat = resolved.stat!;
        _requireRegular(stat, path);
        _writeWhole(db, stat.ino, bytes);
        _applySizeChange(db, ctx, stat.ino, stat, bytes.length);
        ctx.event(
          'fs.write',
          callId: callId,
          subject: resolved.canonicalPath,
          ino: stat.ino,
        );
      } else {
        final ino = _createRegular(
          db,
          ctx,
          resolved.parentIno,
          resolved.name!,
          options.mode,
        );
        _writeWhole(db, ino, bytes);
        _updateInode(
          db,
          ino,
          size: bytes.length,
          mtimeUs: stamp.us,
          ctimeUs: stamp.us,
          bumpRev: false,
        );
        ctx.adjustLogical(bytes.length);
        ctx.event(
          'fs.write',
          callId: callId,
          subject: resolved.canonicalPath,
          ino: ino,
        );
      }
    }
  }

  @override
  Future<void> replaceFileStream(
    String path,
    Stream<Uint8List> bytes, {
    WriteFileOptions options = const WriteFileOptions(),
  }) async {
    _checkWritable();
    final parsed = _parse(path);
    _read((db) {
      // Missing intermediates surface as notFound here; the publish
      // transaction re-resolves (creating parents when requested) and
      // reports notFound itself if they are still absent.
      ResolvedEntry entry;
      try {
        entry = _resolver(db).resolveEntry(parsed);
      } on EfsException catch (e) {
        if (e.code == EfsErrorCode.notFound) return;
        rethrow;
      }
      if (entry.found) {
        final type = entry.stat!.type;
        if (type == FileType.directory) {
          throw EfsException(
            EfsErrorCode.isDirectory,
            'path is a directory',
            path: path,
          );
        }
        if (type == FileType.other) {
          throw EfsException(
            EfsErrorCode.unsupported,
            'special file types cannot be replaced',
            path: path,
          );
        }
      }
    });

    final stageStamp = _now();
    final stageId = _randomHex(16);
    final stageIno = _write((db, ctx) {
      final ino = _insertInode(
        db,
        mode: fileTypeRegular | (options.mode & permissionMask),
        nlink: 0,
        stamp: stageStamp,
      );
      db.execute(
        'INSERT INTO efs_stage (stage_id, root_ino, owner_id, created_us, kind) '
        'VALUES (?, ?, ?, ?, ?)',
        [stageId, ino, _ownerId, stageStamp.us, 'file'],
      );
      return ino;
    });

    var offset = 0;
    try {
      await for (final chunk in bytes) {
        var pos = 0;
        while (pos < chunk.length) {
          final pieceEnd = min(chunk.length, pos + stageWindowBytes);
          final piece = Uint8List.sublistView(chunk, pos, pieceEnd);
          final pieceOffset = offset;
          _write((db, ctx) {
            final newSize = _spliceWrite(
              db,
              stageIno,
              pieceOffset,
              pieceOffset,
              piece,
            );
            _updateInode(
              db,
              stageIno,
              size: newSize,
              ctimeUs: _now().us,
              bumpRev: false,
            );
            return newSize;
          });
          offset += piece.length;
          pos = pieceEnd;
        }
      }
    } on Object catch (error) {
      _deleteStage(stageIno);
      if (error is EfsException) rethrow;
      throw EfsException(
        EfsErrorCode.ioError,
        'source stream failed',
        cause: error,
      );
    }

    try {
      _write((db, ctx) {
        final resolver = _resolver(db);
        if (options.createParents && parsed.components.length > 1) {
          final parentComponents =
              parsed.components.last == '.' || parsed.components.last == '..'
              ? parsed.components
              : parsed.components.take(parsed.components.length - 1);
          _ensureDirs(
            db,
            ctx,
            VirtualPath.parse('/${parentComponents.join('/')}'),
          );
        }
        if (!_isStaged(db, stageIno)) {
          throw const EfsException(
            EfsErrorCode.staleHandle,
            'stage no longer exists',
          );
        }
        final entry = resolver.resolveEntry(parsed);
        if (entry.name == null) {
          throw EfsException(
            EfsErrorCode.isDirectory,
            'path is a directory',
            path: path,
          );
        }
        if (parsed.trailingSlash && !entry.found) {
          throw EfsException(
            EfsErrorCode.notDirectory,
            'trailing slash requires a directory',
            path: path,
          );
        }
        if (entry.found) {
          final type = entry.stat!.type;
          if (type == FileType.directory) {
            throw EfsException(
              EfsErrorCode.isDirectory,
              'path is a directory',
              path: path,
            );
          }
          if (type == FileType.other) {
            throw const EfsException(
              EfsErrorCode.unsupported,
              'special file types cannot be replaced',
            );
          }
          _detachEntry(db, ctx, entry, touchParent: false);
        }
        db.execute('DELETE FROM efs_stage WHERE root_ino = ?', [stageIno]);
        final staged = loadInodeStat(db, _epochOf(db), stageIno);
        _updateInode(
          db,
          stageIno,
          nlink: 1,
          mtimeUs: ctx.stampUs,
          ctimeUs: ctx.stampUs,
        );
        _insertDentry(db, entry.parentIno, entry.name!, stageIno);
        ctx.adjustLogical(staged.size);
        _touchDir(db, entry.parentIno, _Stamp(ctx.stampUs));
        ctx.event(
          'fs.replace',
          subject: entry.canonicalPath,
          ino: stageIno,
        );
      });
    } on Object {
      _deleteStage(stageIno);
      rethrow;
    }
  }

  void _deleteStage(int ino) {
    if (_closed) return;
    try {
      _write((db, ctx) {
        if (!_isStaged(db, ino)) return;
        db.execute('DELETE FROM efs_stage WHERE root_ino = ?', [ino]);
        _reapInode(db, ino);
      });
    } on Object {
      // Best-effort cleanup; orphaned stages are swept by the next
      // owner's startup sweep (see `src/db/database.dart`).
    }
  }

  // --------------------------------------------------------------- handles

  @override
  Future<FileHandle> openFile(
    String path, [
    OpenFileOptions options = const OpenFileOptions(),
  ]) async {
    final parsed = _parse(path);
    final mutating = options.create || options.truncate;
    late ({int ino, String generation}) opened;

    if (mutating) {
      opened = _write((db, ctx) {
        final resolver = _resolver(db);
        final entry = resolver.resolveEntry(parsed);
        final generation = _epochOf(db);
        if (entry.found) {
          if (options.create && options.exclusive) {
            throw EfsException(
              EfsErrorCode.alreadyExists,
              'path already exists',
              path: path,
            );
          }
          final FileStat target;
          if (entry.stat!.type == FileType.symlink && !options.noFollow) {
            final followed = resolver.resolve(
              parsed,
              missingFinalOk: true,
            );
            if (!followed.found) {
              if (!options.create) {
                throw EfsException(
                  EfsErrorCode.notFound,
                  'no such virtual path',
                  path: path,
                );
              }
              final ino = _createRegular(
                db,
                ctx,
                followed.parentIno,
                followed.name!,
                options.mode,
              );
              ctx.event('fs.create', subject: followed.canonicalPath, ino: ino);
              return (ino: ino, generation: generation);
            }
            target = followed.stat!;
          } else {
            target = entry.stat!;
          }
          if (target.type == FileType.symlink && options.truncate) {
            throw EfsException(
              EfsErrorCode.invalidPath,
              'cannot truncate a symlink opened with noFollow',
              path: path,
            );
          }
          if (target.type == FileType.directory) {
            throw EfsException(
              EfsErrorCode.isDirectory,
              'path is a directory',
              path: path,
            );
          }
          if (target.type == FileType.other) {
            throw EfsException(
              EfsErrorCode.unsupported,
              'special file types cannot be opened',
              path: path,
            );
          }
          if (options.truncate &&
              target.type == FileType.regular &&
              target.size > 0) {
            _truncateInode(db, ctx, target.ino, target, 0);
            ctx.event('fs.truncate', subject: path, ino: target.ino);
          }
          return (ino: target.ino, generation: generation);
        }
        if (!options.create) {
          throw EfsException(
            EfsErrorCode.notFound,
            'no such virtual path',
            path: path,
          );
        }
        if (parsed.trailingSlash) {
          throw EfsException(
            EfsErrorCode.notDirectory,
            'trailing slash requires a directory',
            path: path,
          );
        }
        final ino = _createRegular(
          db,
          ctx,
          entry.parentIno,
          entry.name!,
          options.mode,
        );
        ctx.event('fs.create', subject: entry.canonicalPath, ino: ino);
        return (ino: ino, generation: generation);
      });
    } else {
      opened = _read((db) {
        final resolved = _resolver(db).resolve(
          parsed,
          followFinal: !options.noFollow,
        );
        final stat = resolved.stat!;
        if (stat.type == FileType.directory) {
          throw EfsException(
            EfsErrorCode.isDirectory,
            'path is a directory',
            path: path,
          );
        }
        if (stat.type == FileType.other) {
          throw EfsException(
            EfsErrorCode.unsupported,
            'special file types cannot be opened',
            path: path,
          );
        }
        return (ino: stat.ino, generation: _epochOf(db));
      });
    }

    _checkOpen();
    _pin(opened.ino);
    return _FileHandleImpl(this, opened.ino, opened.generation, options.append);
  }

  FileStat _loadForHandle(Database db, int ino) {
    try {
      return loadInodeStat(db, _epochOf(db), ino);
    } on EfsException catch (e) {
      if (e.code == EfsErrorCode.notFound) {
        throw const EfsException(
          EfsErrorCode.staleHandle,
          'handle inode no longer exists',
        );
      }
      rethrow;
    }
  }

  void _checkHandleIo(FileStat stat) {
    if (stat.type == FileType.symlink) {
      throw const EfsException(
        EfsErrorCode.invalidPath,
        'handle refers to a symlink (opened with noFollow)',
      );
    }
    if (stat.type == FileType.directory) {
      throw const EfsException(
        EfsErrorCode.isDirectory,
        'handle refers to a directory',
      );
    }
    if (stat.type != FileType.regular) {
      throw const EfsException(
        EfsErrorCode.unsupported,
        'handle refers to a special file',
      );
    }
  }

  void _checkHandleGeneration(String generation) {
    _checkOpen();
    final current = epoch; // may flip _closed if the DB was closed elsewhere
    _checkOpen();
    if (generation != current) {
      throw const EfsException(
        EfsErrorCode.staleHandle,
        'workspace generation changed since the handle was opened',
      );
    }
  }

  Uint8List _handleReadAt(int ino, int offset, int length) {
    return _read((db) {
      final stat = _loadForHandle(db, ino);
      _checkHandleIo(stat);
      if (offset >= stat.size) return Uint8List(0);
      return readChunkRange(
        db,
        _info.chunkSize,
        ino,
        stat.size,
        offset,
        length,
        resolveChunk: (i, idx) => _readResolvedChunk(db, i, idx),
      );
    });
  }

  void _handleWriteAt(int ino, int offset, Uint8List bytes, String kind) {
    _write((db, ctx) {
      final stat = _loadForHandle(db, ino);
      _checkHandleIo(stat);
      final newSize = _spliceWrite(db, ino, stat.size, offset, bytes);
      _applySizeChange(db, ctx, ino, stat, newSize);
      ctx.event(kind, ino: ino);
    });
  }

  int _handleAppend(int ino, Uint8List bytes) {
    return _write((db, ctx) {
      final stat = _loadForHandle(db, ino);
      _checkHandleIo(stat);
      if (bytes.isEmpty) return stat.size;
      final newSize = _spliceWrite(db, ino, stat.size, stat.size, bytes);
      _applySizeChange(db, ctx, ino, stat, newSize);
      ctx.event('fs.append', ino: ino);
      return stat.size;
    });
  }

  void _handleTruncate(int ino, int length) {
    _write((db, ctx) {
      final stat = _loadForHandle(db, ino);
      _checkHandleIo(stat);
      if (length == stat.size) return;
      _truncateInode(db, ctx, ino, stat, length);
      ctx.event('fs.truncate', ino: ino);
    });
  }

  FileStat _handleStat(int ino) => _read((db) => _loadForHandle(db, ino));

  void _reapIfUnpinned(int ino) {
    if (_closed || _pinCount(ino) > 0) return;
    _write((db, ctx) {
      FileStat stat;
      try {
        stat = loadInodeStat(db, _epochOf(db), ino);
      } on EfsException catch (e) {
        if (e.code == EfsErrorCode.notFound) return;
        rethrow;
      }
      if (stat.linkCount == 0 && !_isStaged(db, ino)) _reapInode(db, ino);
    });
  }

  void _releasePin(int ino) {
    _unpin(ino);
    _reapIfUnpinned(ino);
  }

  // ------------------------------------------------------------ structure

  @override
  Future<void> mkdir(
    String path, {
    bool parents = false,
    int mode = defaultDirectoryMode,
  }) async {
    _checkWritable();
    final parsed = _parse(path);
    _writeTxn(
      (txn) => applyMkdir(txn, parsed, path, parents: parents, mode: mode),
    );
  }

  /// Applies a directory creation inside [txn] (see [applyWriteFile]).
  void applyMkdir(
    WriteTxn txn,
    VirtualPath parsed,
    String path, {
    bool parents = false,
    int mode = defaultDirectoryMode,
    String? callId,
  }) {
    final db = txn.db;
    final ctx = _WriteCtx(this, txn);
    {
      if (parsed.isRoot) {
        if (parents) return;
        throw EfsException(
          EfsErrorCode.alreadyExists,
          'path already exists',
          path: path,
        );
      }
      if (parents) {
        final ensured = _ensureDirs(db, ctx, parsed, finalMode: mode);
        if (ensured.created) {
          ctx.event(
            'fs.mkdir',
            callId: callId,
            subject: path,
            ino: ensured.ino,
          );
        }
        return;
      }
      final resolver = _resolver(db);
      final entry = resolver.resolveEntry(parsed);
      if (entry.found) {
        throw EfsException(
          EfsErrorCode.alreadyExists,
          'path already exists',
          path: path,
        );
      }
      final ino = _createDir(
        db,
        ctx,
        entry.parentIno,
        entry.name!,
        mode,
      );
      ctx.event(
        'fs.mkdir',
        callId: callId,
        subject: entry.canonicalPath,
        ino: ino,
      );
    }
  }

  @override
  Future<void> remove(String path, {bool recursive = false}) async {
    _checkWritable();
    final parsed = _parse(path);
    if (!parsed.isRoot &&
        (parsed.components.last == '.' || parsed.components.last == '..')) {
      throw EfsException(
        EfsErrorCode.invalidPath,
        'cannot remove "." or ".."',
        path: path,
      );
    }
    _writeTxn(
      (txn) => applyRemove(txn, parsed, path, recursive: recursive),
    );
  }

  /// Applies a removal inside [txn] (see [applyWriteFile]).
  void applyRemove(
    WriteTxn txn,
    VirtualPath parsed,
    String path, {
    bool recursive = false,
    String? callId,
  }) {
    final db = txn.db;
    final ctx = _WriteCtx(this, txn);
    {
      final resolver = _resolver(db);
      final entry = resolver.resolveEntry(parsed);
      if (!entry.found) {
        throw EfsException(
          EfsErrorCode.notFound,
          'no such virtual path',
          path: path,
        );
      }
      if (entry.name == null) {
        throw EfsException(
          EfsErrorCode.invalidPath,
          'cannot remove the virtual root',
          path: path,
        );
      }
      final stat = entry.stat!;
      if (stat.type != FileType.directory || !recursive) {
        if (stat.type == FileType.directory) {
          final children = db.select(
            'SELECT 1 FROM fs_dentry WHERE parent_ino = ? LIMIT 1',
            [stat.ino],
          );
          if (children.isNotEmpty) {
            throw EfsException(
              EfsErrorCode.notEmpty,
              'directory is not empty',
              path: path,
            );
          }
        }
        _detachEntry(db, ctx, entry);
      } else {
        // Post-order collection: children detach before their parents.
        final order = <ResolvedEntry>[];
        final stack = <(ResolvedEntry, bool)>[(entry, false)];
        final generation = _epochOf(db);
        while (stack.isNotEmpty) {
          final (current, expanded) = stack.removeLast();
          final currentStat = current.stat!;
          if (currentStat.type != FileType.directory || expanded) {
            order.add(current);
            if (order.length > recursiveNodeLimit) {
              throw const EfsException(
                EfsErrorCode.quotaExceeded,
                'recursive remove exceeds the atomic node limit',
              );
            }
            continue;
          }
          stack.add((current, true));
          final children = db.select(
            'SELECT id, name, ino FROM fs_dentry WHERE parent_ino = ? '
            'ORDER BY name',
            [currentStat.ino],
          );
          for (final row in children) {
            final childIno = row['ino'] as int;
            final childStat = loadInodeStat(db, generation, childIno);
            stack.add((
              ResolvedEntry(
                found: true,
                ino: childIno,
                stat: childStat,
                parentIno: currentStat.ino,
                name: row['name'] as String,
                dentryId: row['id'] as int,
                canonicalPath: path,
              ),
              false,
            ));
          }
        }
        for (final item in order) {
          _detachEntry(db, ctx, item, touchParent: false);
        }
        _touchDir(db, entry.parentIno, _Stamp(ctx.stampUs));
      }
      ctx.event(
        'fs.remove',
        callId: callId,
        subject: entry.canonicalPath,
        ino: stat.ino,
      );
    }
  }

  @override
  Future<void> rename(String source, String destination) async {
    _checkWritable();
    final srcPath = _parse(source);
    final dstPath = _parse(destination);
    for (final (p, raw) in [(srcPath, source), (dstPath, destination)]) {
      if (!p.isRoot &&
          (p.components.last == '.' || p.components.last == '..')) {
        throw EfsException(
          EfsErrorCode.invalidPath,
          'cannot rename "." or ".."',
          path: raw,
        );
      }
    }
    _writeTxn((txn) => applyRename(txn, srcPath, dstPath, source, destination));
  }

  /// Applies a rename inside [txn] (see [applyWriteFile]).
  void applyRename(
    WriteTxn txn,
    VirtualPath srcPath,
    VirtualPath dstPath,
    String source,
    String destination, {
    String? callId,
  }) {
    final db = txn.db;
    final ctx = _WriteCtx(this, txn);
    {
      final resolver = _resolver(db);
      final src = resolver.resolveEntry(srcPath);
      if (!src.found) {
        throw EfsException(
          EfsErrorCode.notFound,
          'no such virtual path',
          path: source,
        );
      }
      if (src.name == null) {
        throw EfsException(
          EfsErrorCode.invalidPath,
          'cannot rename the virtual root',
          path: source,
        );
      }
      final dst = resolver.resolveEntry(dstPath);
      if (dst.name == null) {
        throw EfsException(
          EfsErrorCode.invalidPath,
          'cannot rename onto the virtual root',
          path: destination,
        );
      }
      if (src.parentIno == dst.parentIno && src.name == dst.name) return;
      if (dst.found && dst.ino == src.ino) return; // same inode: no-op

      final srcStat = src.stat!;
      if (srcStat.type == FileType.directory &&
          ancestorsOf(db, dst.parentIno).contains(srcStat.ino)) {
        throw EfsException(
          EfsErrorCode.invalidPath,
          'cannot move a directory into itself',
          path: destination,
        );
      }

      if (dst.found) {
        final dstStat = dst.stat!;
        final srcIsDir = srcStat.type == FileType.directory;
        final dstIsDir = dstStat.type == FileType.directory;
        if (srcIsDir && !dstIsDir) {
          throw EfsException(
            EfsErrorCode.notDirectory,
            'cannot rename a directory onto a non-directory',
            path: destination,
          );
        }
        if (!srcIsDir && dstIsDir) {
          throw EfsException(
            EfsErrorCode.isDirectory,
            'cannot rename a non-directory onto a directory',
            path: destination,
          );
        }
        if (dstIsDir) {
          final children = db.select(
            'SELECT 1 FROM fs_dentry WHERE parent_ino = ? LIMIT 1',
            [dstStat.ino],
          );
          if (children.isNotEmpty) {
            throw EfsException(
              EfsErrorCode.notEmpty,
              'target directory is not empty',
              path: destination,
            );
          }
        }
        _detachEntry(db, ctx, dst, touchParent: false);
      }

      db.execute(
        'UPDATE fs_dentry SET parent_ino = ?, name = ? WHERE id = ?',
        [dst.parentIno, dst.name, src.dentryId],
      );
      _updateInode(db, srcStat.ino, ctimeUs: ctx.stampUs);
      final stamp = _Stamp(ctx.stampUs);
      _touchDir(db, src.parentIno, stamp);
      if (dst.parentIno != src.parentIno) {
        _touchDir(db, dst.parentIno, stamp);
      }
      ctx.event(
        'fs.rename',
        callId: callId,
        subject: src.canonicalPath,
        destination: dst.canonicalPath,
        ino: srcStat.ino,
      );
    }
  }

  @override
  Future<void> link(String source, String destination) async {
    _checkWritable();
    final srcPath = _parse(source);
    final dstPath = _parse(destination);
    _writeTxn((txn) => applyLink(txn, srcPath, dstPath, source, destination));
  }

  /// Applies a hard-link creation inside [txn] (see [applyWriteFile]).
  void applyLink(
    WriteTxn txn,
    VirtualPath srcPath,
    VirtualPath dstPath,
    String source,
    String destination, {
    String? callId,
  }) {
    final db = txn.db;
    final ctx = _WriteCtx(this, txn);
    {
      final resolver = _resolver(db);
      final src = resolver.resolveEntry(srcPath);
      if (!src.found) {
        throw EfsException(
          EfsErrorCode.notFound,
          'no such virtual path',
          path: source,
        );
      }
      final srcStat = src.stat!;
      if (srcStat.type == FileType.directory) {
        throw EfsException(
          EfsErrorCode.isDirectory,
          'directories cannot be hard-linked',
          path: source,
        );
      }
      if (srcStat.type == FileType.other) {
        throw EfsException(
          EfsErrorCode.unsupported,
          'special files cannot be hard-linked',
          path: source,
        );
      }
      final dst = resolver.resolveEntry(dstPath);
      if (dst.found) {
        throw EfsException(
          EfsErrorCode.alreadyExists,
          'destination already exists',
          path: destination,
        );
      }
      if (dst.name == null) {
        throw EfsException(
          EfsErrorCode.invalidPath,
          'invalid destination',
          path: destination,
        );
      }
      _insertDentry(db, dst.parentIno, dst.name!, srcStat.ino);
      _updateInode(
        db,
        srcStat.ino,
        nlink: srcStat.linkCount + 1,
        ctimeUs: ctx.stampUs,
      );
      if (srcStat.linkCount == 0 && srcStat.type == FileType.regular) {
        ctx.adjustLogical(srcStat.size);
      }
      _touchDir(db, dst.parentIno, _Stamp(ctx.stampUs));
      ctx.event(
        'fs.link',
        callId: callId,
        subject: src.canonicalPath,
        destination: dst.canonicalPath,
        ino: srcStat.ino,
      );
    }
  }

  @override
  Future<void> symlink(String target, String path) async {
    _checkWritable();
    validateSymlinkTarget(target);
    final parsed = _parse(path);
    _writeTxn((txn) => applySymlink(txn, parsed, path, target));
  }

  /// Applies a symlink creation inside [txn] (see [applyWriteFile]).
  void applySymlink(
    WriteTxn txn,
    VirtualPath parsed,
    String path,
    String target, {
    String? callId,
  }) {
    final db = txn.db;
    final ctx = _WriteCtx(this, txn);
    {
      final entry = _resolver(db).resolveEntry(parsed);
      if (entry.found) {
        throw EfsException(
          EfsErrorCode.alreadyExists,
          'path already exists',
          path: path,
        );
      }
      if (entry.name == null) {
        throw EfsException(
          EfsErrorCode.invalidPath,
          'invalid symlink path',
          path: path,
        );
      }
      final stamp = _Stamp(ctx.stampUs);
      final ino = _insertInode(
        db,
        mode: fileTypeSymlink | 511, // 0o777
        nlink: 1,
        size: utf8.encode(target).length,
        stamp: stamp,
        symlinkTarget: target,
      );
      _insertDentry(db, entry.parentIno, entry.name!, ino);
      _touchDir(db, entry.parentIno, stamp);
      ctx.event(
        'fs.symlink',
        callId: callId,
        subject: entry.canonicalPath,
        ino: ino,
      );
    }
  }

  @override
  Future<String> readLink(String path) async {
    final parsed = _parse(path);
    return _read((db) {
      final entry = _resolver(db).resolveEntry(parsed);
      if (!entry.found) {
        throw EfsException(
          EfsErrorCode.notFound,
          'no such virtual path',
          path: path,
        );
      }
      if (entry.stat!.type != FileType.symlink) {
        throw EfsException(
          EfsErrorCode.invalidPath,
          'path is not a symbolic link',
          path: path,
        );
      }
      return symlinkTargetOf(db, entry.ino!);
    });
  }

  @override
  Future<void> setMetadata(String path, MetadataUpdate update) async {
    _checkWritable();
    if ((update.mode != null && update.mode! < 0) ||
        (update.uid != null && update.uid! < 0) ||
        (update.gid != null && update.gid! < 0)) {
      throw ArgumentError('mode/uid/gid must not be negative');
    }
    final parsed = _parse(path);
    _writeTxn((txn) => applySetMetadata(txn, parsed, path, update));
  }

  /// Applies a metadata update inside [txn] (see [applyWriteFile]).
  void applySetMetadata(
    WriteTxn txn,
    VirtualPath parsed,
    String path,
    MetadataUpdate update, {
    String? callId,
  }) {
    final db = txn.db;
    final ctx = _WriteCtx(this, txn);
    {
      final stat = _resolver(db).resolve(parsed).stat!;
      if (update.mode == null &&
          update.uid == null &&
          update.gid == null &&
          update.accessed == null &&
          update.modified == null) {
        return;
      }
      _updateInode(
        db,
        stat.ino,
        mode: update.mode == null
            ? null
            : (stat.mode & fileTypeMask) | (update.mode! & permissionMask),
        uid: update.uid,
        gid: update.gid,
        atimeUs: update.accessed?.toUtc().microsecondsSinceEpoch,
        mtimeUs: update.modified?.toUtc().microsecondsSinceEpoch,
        // ctime must strictly advance on every metadata change; coarse
        // clock ticks can sample the same stamp for successive txns.
        ctimeUs: ctx.stampUs > stat.changed.microsecondsSinceEpoch
            ? ctx.stampUs
            : stat.changed.microsecondsSinceEpoch + 1,
      );
      ctx.event(
        'fs.metadata',
        callId: callId,
        subject: path,
        ino: stat.ino,
      );
    }
  }

  // ----------------------------------------------------------------- copy

  @override
  Future<void> copy(
    String source,
    String destination, {
    bool recursive = false,
  }) async {
    _checkWritable();
    final srcPath = _parse(source);
    final dstPath = _parse(destination);
    _writeTxn(
      (txn) => applyCopy(
        txn,
        srcPath,
        dstPath,
        source,
        destination,
        recursive: recursive,
      ),
    );
  }

  /// Applies a copy inside [txn] (see [applyWriteFile]).
  void applyCopy(
    WriteTxn txn,
    VirtualPath srcPath,
    VirtualPath dstPath,
    String source,
    String destination, {
    bool recursive = false,
    String? callId,
  }) {
    final db = txn.db;
    final ctx = _WriteCtx(this, txn);
    {
      final resolver = _resolver(db);
      final generation = _epochOf(db);
      final stamp = _Stamp(ctx.stampUs);

      void copyIntoExisting(
        int dstIno,
        FileStat dstStat,
        int srcIno,
        int size,
      ) {
        _copyChunks(db, srcIno, dstIno, size);
        _updateInode(
          db,
          dstIno,
          size: size,
          mtimeUs: ctx.stampUs,
          ctimeUs: ctx.stampUs,
        );
        if (dstStat.linkCount > 0 && dstStat.type == FileType.regular) {
          ctx.adjustLogical(size - dstStat.size);
        }
      }

      int createFileCopy(
        int parentIno,
        String name,
        FileStat srcStat,
      ) {
        final ino = _insertInode(
          db,
          mode: srcStat.mode,
          nlink: 1,
          size: srcStat.size,
          stamp: stamp,
        );
        _insertDentry(db, parentIno, name, ino);
        _copyChunks(db, srcStat.ino, ino, srcStat.size);
        ctx.adjustLogical(srcStat.size);
        _touchDir(db, parentIno, stamp);
        return ino;
      }

      int createSymlinkCopy(
        int parentIno,
        String name,
        FileStat srcStat,
      ) {
        final target = symlinkTargetOf(db, srcStat.ino);
        final ino = _insertInode(
          db,
          mode: srcStat.mode,
          nlink: 1,
          size: srcStat.size,
          stamp: stamp,
          symlinkTarget: target,
        );
        _insertDentry(db, parentIno, name, ino);
        _touchDir(db, parentIno, stamp);
        return ino;
      }

      if (recursive) {
        final srcEntry = resolver.resolveEntry(srcPath);
        if (!srcEntry.found) {
          throw EfsException(
            EfsErrorCode.notFound,
            'no such virtual path',
            path: source,
          );
        }
        final srcStat = srcEntry.stat!;
        final dstEntry = resolver.resolveEntry(dstPath);
        if (srcStat.type != FileType.directory) {
          // Recursive flag on a leaf copies the entry itself (a source
          // symlink is copied as a symlink, not followed).
          if (dstEntry.found) {
            throw EfsException(
              EfsErrorCode.alreadyExists,
              'destination already exists',
              path: destination,
            );
          }
          if (dstEntry.name == null) {
            throw EfsException(
              EfsErrorCode.invalidPath,
              'invalid destination',
              path: destination,
            );
          }
          if (srcStat.type == FileType.symlink) {
            createSymlinkCopy(dstEntry.parentIno, dstEntry.name!, srcStat);
          } else if (srcStat.type == FileType.regular) {
            createFileCopy(dstEntry.parentIno, dstEntry.name!, srcStat);
          } else {
            throw EfsException(
              EfsErrorCode.unsupported,
              'special files cannot be copied',
              path: source,
            );
          }
          ctx.event(
            'fs.copy',
            callId: callId,
            subject: srcEntry.canonicalPath,
            destination: dstEntry.canonicalPath,
            ino: srcStat.ino,
          );
          return;
        }
        if (dstEntry.found) {
          throw EfsException(
            EfsErrorCode.alreadyExists,
            'destination already exists',
            path: destination,
          );
        }
        if (dstEntry.name == null) {
          throw EfsException(
            EfsErrorCode.invalidPath,
            'invalid destination',
            path: destination,
          );
        }
        final dstRoot = _insertInode(
          db,
          mode: srcStat.mode,
          nlink: 1,
          stamp: stamp,
        );
        _insertDentry(db, dstEntry.parentIno, dstEntry.name!, dstRoot);
        _touchDir(db, dstEntry.parentIno, stamp);
        ctx.adjustLogical(0);
        final hardlinks = <int, int>{srcStat.ino: dstRoot};
        var nodes = 1;
        final queue = ListQueue<({int srcDir, int dstDir, int depth})>()
          ..add((srcDir: srcStat.ino, dstDir: dstRoot, depth: 0));
        while (queue.isNotEmpty) {
          final (srcDir: srcDir, dstDir: dstDir, depth: dirDepth) = queue
              .removeFirst();
          if (dirDepth > maxTreeDepth) {
            throw const EfsException(
              EfsErrorCode.quotaExceeded,
              'copy exceeds the maximum tree depth',
            );
          }
          final children = db.select(
            'SELECT name, ino FROM fs_dentry WHERE parent_ino = ? '
            'ORDER BY name',
            [srcDir],
          );
          for (final row in children) {
            if (++nodes > recursiveNodeLimit) {
              throw const EfsException(
                EfsErrorCode.quotaExceeded,
                'recursive copy exceeds the atomic node limit',
              );
            }
            final childIno = row['ino'] as int;
            final childName = row['name'] as String;
            final childStat = loadInodeStat(db, generation, childIno);
            if (hardlinks.containsKey(childIno)) {
              final existing = hardlinks[childIno]!;
              _insertDentry(db, dstDir, childName, existing);
              final existingStat = loadInodeStat(db, generation, existing);
              _updateInode(
                db,
                existing,
                nlink: existingStat.linkCount + 1,
                ctimeUs: ctx.stampUs,
              );
              continue;
            }
            switch (childStat.type) {
              case FileType.directory:
                final newDir = _insertInode(
                  db,
                  mode: childStat.mode,
                  nlink: 1,
                  stamp: stamp,
                );
                _insertDentry(db, dstDir, childName, newDir);
                hardlinks[childIno] = newDir;
                queue.add((
                  srcDir: childIno,
                  dstDir: newDir,
                  depth: dirDepth + 1,
                ));
              case FileType.regular:
                final copied = createFileCopy(dstDir, childName, childStat);
                hardlinks[childIno] = copied;
              case FileType.symlink:
                final copied = createSymlinkCopy(dstDir, childName, childStat);
                hardlinks[childIno] = copied;
              case FileType.other:
                throw EfsException(
                  EfsErrorCode.unsupported,
                  'special files cannot be copied',
                  path: source,
                );
            }
          }
        }
        ctx.event(
          'fs.copy',
          callId: callId,
          subject: srcEntry.canonicalPath,
          destination: dstEntry.canonicalPath,
          ino: srcStat.ino,
        );
        return;
      }

      // Non-recursive: source is followed; an existing destination file
      // (or symlink target) is overwritten in place; a destination
      // directory receives the source basename.
      final srcResolved = resolver.resolve(srcPath);
      final srcStat = srcResolved.stat!;
      _requireRegular(srcStat, source);

      var dstEntry = resolver.resolveEntry(dstPath);
      var effectivePath = dstPath;
      if (dstEntry.found) {
        final dstStat = dstEntry.stat!;
        final followsToDir =
            dstStat.type == FileType.directory ||
            (dstStat.type == FileType.symlink &&
                resolver.resolve(dstPath).stat!.type == FileType.directory);
        if (followsToDir) {
          final base = srcPath.components.isEmpty
              ? null
              : srcPath.components.last;
          if (base == null || base == '.' || base == '..') {
            throw EfsException(
              EfsErrorCode.invalidPath,
              'cannot derive a destination name for copying into a directory',
              path: source,
            );
          }
          final joined = dstPath.isRoot ? '/$base' : '${dstPath.value}/$base';
          effectivePath = VirtualPath.parse(joined);
          dstEntry = resolver.resolveEntry(effectivePath);
        }
      }

      if (!dstEntry.found) {
        if (dstEntry.name == null) {
          throw EfsException(
            EfsErrorCode.invalidPath,
            'invalid destination',
            path: destination,
          );
        }
        createFileCopy(dstEntry.parentIno, dstEntry.name!, srcStat);
        ctx.event(
          'fs.copy',
          callId: callId,
          subject: srcResolved.canonicalPath,
          destination: dstEntry.canonicalPath,
          ino: srcStat.ino,
        );
        return;
      }

      final dstStat = dstEntry.stat!;
      if (dstStat.type == FileType.symlink) {
        final followed = resolver.resolve(
          effectivePath,
          missingFinalOk: true,
        );
        if (!followed.found) {
          createFileCopy(followed.parentIno, followed.name!, srcStat);
        } else {
          _requireRegular(followed.stat!, destination);
          copyIntoExisting(
            followed.ino!,
            followed.stat!,
            srcStat.ino,
            srcStat.size,
          );
        }
        ctx.event(
          'fs.copy',
          callId: callId,
          subject: srcResolved.canonicalPath,
          destination: followed.canonicalPath,
          ino: srcStat.ino,
        );
        return;
      }
      _requireRegular(dstStat, destination);
      copyIntoExisting(dstStat.ino, dstStat, srcStat.ino, srcStat.size);
      ctx.event(
        'fs.copy',
        callId: callId,
        subject: srcResolved.canonicalPath,
        destination: dstEntry.canonicalPath,
        ino: srcStat.ino,
      );
    }
  }

  // ----------------------------------------------------------------- temp

  void _validateTempPrefix(String prefix) {
    if (prefix.isEmpty ||
        prefix.contains('/') ||
        prefix == '.' ||
        prefix == '..' ||
        utf8.encode(prefix).length + 16 > maxVirtualNameBytes) {
      throw ArgumentError.value(
        prefix,
        'prefix',
        'must be a single virtual name component leaving room for a suffix',
      );
    }
  }

  @override
  Future<String> createTempFile({
    String? directory,
    String prefix = '.tmp-',
  }) async {
    _validateTempPrefix(prefix);
    final dirPath = _parse(directory ?? '/');
    for (var attempt = 0; attempt < 64; attempt++) {
      final name = '$prefix${_randomHex(8)}';
      final candidate = dirPath.isRoot ? '/$name' : '${dirPath.value}/$name';
      try {
        _write((db, ctx) {
          final entry = _resolver(
            db,
          ).resolveEntry(VirtualPath.parse(candidate));
          if (entry.found) {
            throw const EfsException(
              EfsErrorCode.alreadyExists,
              'temp name collision',
            );
          }
          final ino = _createRegular(
            db,
            ctx,
            entry.parentIno,
            name,
            384, // 0o600
          );
          ctx.event('fs.create', subject: entry.canonicalPath, ino: ino);
        });
        return candidate;
      } on EfsException catch (e) {
        if (e.code == EfsErrorCode.alreadyExists) continue;
        rethrow;
      }
    }
    throw const EfsException(
      EfsErrorCode.quotaExceeded,
      'could not allocate a unique temp file name',
    );
  }

  @override
  Future<String> createTempDirectory({
    String? directory,
    String prefix = '.tmp-',
  }) async {
    _validateTempPrefix(prefix);
    final dirPath = _parse(directory ?? '/');
    for (var attempt = 0; attempt < 64; attempt++) {
      final name = '$prefix${_randomHex(8)}';
      final candidate = dirPath.isRoot ? '/$name' : '${dirPath.value}/$name';
      try {
        _write((db, ctx) {
          final entry = _resolver(
            db,
          ).resolveEntry(VirtualPath.parse(candidate));
          if (entry.found) {
            throw const EfsException(
              EfsErrorCode.alreadyExists,
              'temp name collision',
            );
          }
          final ino = _createDir(db, ctx, entry.parentIno, name, 448); // 0o700
          ctx.event('fs.create', subject: entry.canonicalPath, ino: ino);
        });
        return candidate;
      } on EfsException catch (e) {
        if (e.code == EfsErrorCode.alreadyExists) continue;
        rethrow;
      }
    }
    throw const EfsException(
      EfsErrorCode.quotaExceeded,
      'could not allocate a unique temp directory name',
    );
  }
}

/// [FileHandle] implementation: pins one inode, serializes position
/// operations through a future chain, and unpins (reaping a zero-link
/// inode) on close.
final class _FileHandleImpl implements FileHandle {
  _FileHandleImpl(this._engine, this._ino, this._generation, this._append);

  final FsEngine _engine;
  final int _ino;
  final String _generation;
  final bool _append;

  int _position = 0;
  bool _open = true;
  Future<void> _tail = Future<void>.value();

  @override
  int get position => _position;

  @override
  bool get isOpen => _open;

  Future<T> _serialized<T>(Future<T> Function() body) {
    final result = _tail.then((_) => body());
    _tail = result.then((_) {}, onError: (_) {});
    return result;
  }

  void _check() {
    if (!_open) {
      throw const EfsException(
        EfsErrorCode.staleHandle,
        'handle is closed',
      );
    }
    _engine._checkHandleGeneration(_generation);
  }

  void _validateWindow(int length, String name) {
    if (length < 0) {
      throw ArgumentError.value(length, name, 'must not be negative');
    }
    if (length > maxWindowBytes) {
      throw ArgumentError.value(
        length,
        name,
        'exceeds the $maxWindowBytes byte window',
      );
    }
  }

  @override
  Future<Uint8List> read([int maxBytes = maxWindowBytes]) {
    return _serialized(() async {
      _check();
      _validateWindow(maxBytes, 'maxBytes');
      final bytes = _engine._handleReadAt(_ino, _position, maxBytes);
      _position += bytes.length;
      return bytes;
    });
  }

  @override
  Future<Uint8List> readAt(int offset, int length) {
    return _serialized(() async {
      _check();
      if (offset < 0) {
        throw ArgumentError.value(offset, 'offset', 'must not be negative');
      }
      _validateWindow(length, 'length');
      return _engine._handleReadAt(_ino, offset, length);
    });
  }

  @override
  Future<void> write(Uint8List bytes) {
    return _serialized(() async {
      _check();
      _validateWindow(bytes.length, 'bytes.length');
      if (bytes.isEmpty) return;
      if (_append) {
        final at = _engine._handleAppend(_ino, bytes);
        _position = at + bytes.length;
      } else {
        _engine._handleWriteAt(_ino, _position, bytes, 'fs.write');
        _position += bytes.length;
      }
    });
  }

  @override
  Future<void> writeAt(int offset, Uint8List bytes) {
    return _serialized(() async {
      _check();
      if (offset < 0) {
        throw ArgumentError.value(offset, 'offset', 'must not be negative');
      }
      _validateWindow(bytes.length, 'bytes.length');
      if (bytes.isEmpty) return;
      _engine._handleWriteAt(_ino, offset, bytes, 'fs.write');
    });
  }

  @override
  Future<int> append(Uint8List bytes) {
    return _serialized(() async {
      _check();
      _validateWindow(bytes.length, 'bytes.length');
      final at = _engine._handleAppend(_ino, bytes);
      _position = at + bytes.length;
      return at;
    });
  }

  @override
  Future<void> truncate(int length) {
    return _serialized(() async {
      _check();
      if (length < 0) {
        throw ArgumentError.value(length, 'length', 'must not be negative');
      }
      _engine._handleTruncate(_ino, length);
    });
  }

  @override
  Future<FileStat> stat() {
    return _serialized(() async {
      _check();
      return _engine._handleStat(_ino);
    });
  }

  @override
  Future<void> flush() {
    return _serialized(() async {
      _check();
      // Every handle write commits its own transaction before returning,
      // so there is never buffered data to flush. Durability is the
      // workspace connection's configured mode (plan §6).
    });
  }

  @override
  Future<void> close() {
    if (!_open) return Future<void>.value();
    _open = false;
    final reap = _tail.then((_) => _engine._releasePin(_ino));
    _tail = reap.then((_) {}, onError: (_) {});
    return reap;
  }
}

/// Capability-checking wrapper over the shared [FsEngine] (mirrors the
/// KV `KvNamespaceImpl` pattern): one engine per opened database, one
/// guard per workspace grant. Reads require `Capability.read`, mutations
/// require `Capability.mutate`; handles are re-checked per operation.
final class CapabilityFileSystem implements VirtualFileSystem {
  CapabilityFileSystem(this._inner, this._require);

  final FsEngine _inner;
  final void Function(Capability capability) _require;

  void _read() => _require(Capability.read);
  void _mutate() => _require(Capability.mutate);

  @override
  Future<FileStat> stat(String path) async {
    _read();
    return await _inner.stat(path);
  }

  @override
  Future<FileStat> lstat(String path) async {
    _read();
    return await _inner.lstat(path);
  }

  @override
  Future<bool> exists(String path) async {
    _read();
    return await _inner.exists(path);
  }

  @override
  Future<DirectoryPage> list(
    String path, {
    String? cursor,
    int limit = 100,
  }) async {
    _read();
    return await _inner.list(path, cursor: cursor, limit: limit);
  }

  @override
  Future<Uint8List> readFile(
    String path, {
    int maxBytes = maxReadFileBytes,
  }) async {
    _read();
    return await _inner.readFile(path, maxBytes: maxBytes);
  }

  @override
  Stream<Uint8List> openRead(
    String path, {
    ByteRange? range,
    ReadConsistency consistency = ReadConsistency.snapshot,
  }) {
    // Stream-returning: permission failures throw synchronously here
    // (the engine reports its own failures as stream errors).
    _read();
    return _inner.openRead(path, range: range, consistency: consistency);
  }

  @override
  Future<void> writeFile(
    String path,
    Uint8List bytes, {
    WriteFileOptions options = const WriteFileOptions(),
  }) async {
    _mutate();
    return await _inner.writeFile(path, bytes, options: options);
  }

  @override
  Future<void> replaceFileStream(
    String path,
    Stream<Uint8List> bytes, {
    WriteFileOptions options = const WriteFileOptions(),
  }) async {
    _mutate();
    return await _inner.replaceFileStream(path, bytes, options: options);
  }

  @override
  Future<FileHandle> openFile(
    String path, [
    OpenFileOptions options = const OpenFileOptions(),
  ]) async {
    (options.create || options.truncate) ? _mutate() : _read();
    final handle = await _inner.openFile(path, options);
    return CapabilityFileHandle(handle, _require);
  }

  @override
  Future<void> mkdir(
    String path, {
    bool parents = false,
    int mode = defaultDirectoryMode,
  }) async {
    _mutate();
    return await _inner.mkdir(path, parents: parents, mode: mode);
  }

  @override
  Future<void> remove(String path, {bool recursive = false}) async {
    _mutate();
    return await _inner.remove(path, recursive: recursive);
  }

  @override
  Future<void> copy(
    String source,
    String destination, {
    bool recursive = false,
  }) async {
    _mutate();
    return await _inner.copy(source, destination, recursive: recursive);
  }

  @override
  Future<void> rename(String source, String destination) async {
    _mutate();
    return await _inner.rename(source, destination);
  }

  @override
  Future<void> link(String source, String destination) async {
    _mutate();
    return await _inner.link(source, destination);
  }

  @override
  Future<void> symlink(String target, String path) async {
    _mutate();
    return await _inner.symlink(target, path);
  }

  @override
  Future<String> readLink(String path) async {
    _read();
    return await _inner.readLink(path);
  }

  @override
  Future<String> createTempFile({
    String? directory,
    String prefix = '.tmp-',
  }) async {
    _mutate();
    return await _inner.createTempFile(directory: directory, prefix: prefix);
  }

  @override
  Future<String> createTempDirectory({
    String? directory,
    String prefix = '.tmp-',
  }) async {
    _mutate();
    return await _inner.createTempDirectory(
      directory: directory,
      prefix: prefix,
    );
  }

  @override
  Future<void> setMetadata(String path, MetadataUpdate update) async {
    _mutate();
    return await _inner.setMetadata(path, update);
  }
}

/// Capability-checking [FileHandle] wrapper; `close` is always allowed
/// so a read-only grant can still release a pin it acquired.
final class CapabilityFileHandle implements FileHandle {
  CapabilityFileHandle(this._inner, this._require);

  final FileHandle _inner;
  final void Function(Capability capability) _require;

  @override
  int get position => _inner.position;

  @override
  bool get isOpen => _inner.isOpen;

  @override
  Future<Uint8List> read([int maxBytes = maxWindowBytes]) async {
    _require(Capability.read);
    return await _inner.read(maxBytes);
  }

  @override
  Future<Uint8List> readAt(int offset, int length) async {
    _require(Capability.read);
    return await _inner.readAt(offset, length);
  }

  @override
  Future<void> write(Uint8List bytes) async {
    _require(Capability.mutate);
    return await _inner.write(bytes);
  }

  @override
  Future<void> writeAt(int offset, Uint8List bytes) async {
    _require(Capability.mutate);
    return await _inner.writeAt(offset, bytes);
  }

  @override
  Future<int> append(Uint8List bytes) async {
    _require(Capability.mutate);
    return await _inner.append(bytes);
  }

  @override
  Future<void> truncate(int length) async {
    _require(Capability.mutate);
    return await _inner.truncate(length);
  }

  @override
  Future<FileStat> stat() async {
    _require(Capability.read);
    return await _inner.stat();
  }

  @override
  Future<void> flush() async {
    _require(Capability.read);
    return await _inner.flush();
  }

  @override
  Future<void> close() => _inner.close();
}
