// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

import '../errors.dart';
import '../third_party/sqlite3.g.dart' as native;

enum OpenMode { readOnly, readWrite, readWriteCreate }

typedef Row = Map<String, Object?>;

final class SqliteException implements Exception {
  const SqliteException(this.extendedResultCode);

  final int extendedResultCode;
  int get resultCode => extendedResultCode & 0xff;

  @override
  String toString() =>
      'SQLite operation failed (extended code $extendedResultCode)';
}

/// Inspect the runtime library independently of its qualification status.
final class SystemSqlite {
  SystemSqlite._(this._bindings);

  static final SystemSqlite loaded = SystemSqlite._load();
  static const minimumVersion = 3053000;

  final native.SqliteBindings _bindings;
  late final int versionNumber = _bindings.sqlite3_libversion_number();
  late final String version = _bindings
      .sqlite3_libversion()
      .cast<Utf8>()
      .toDartString();
  late final String sourceId = _bindings
      .sqlite3_sourceid()
      .cast<Utf8>()
      .toDartString();

  Iterable<String> get compileOptions sync* {
    for (var i = 0; ; i++) {
      final option = _bindings.sqlite3_compileoption_get(i);
      if (option == nullptr) return;
      yield option.cast<Utf8>().toDartString();
    }
  }

  void requireSupported() {
    if (versionNumber < minimumVersion) {
      throw EfsException(
        EfsErrorCode.unsupportedFormat,
        'system SQLite $version is too old; Efs requires SQLite 3.53.0 or '
        'newer with the WAL-reset fix',
      );
    }
  }

  static SystemSqlite _load() {
    final paths = switch (Platform.operatingSystem) {
      'windows' => [
        // Do not search the working directory or PATH for an unofficial DLL.
        if (Platform.environment['SystemRoot'] case final root?
            when p.isAbsolute(root))
          p.join(root, 'System32', 'winsqlite3.dll'),
      ],
      'macos' => [
        '/usr/lib/libsqlite3.dylib',
        if (Abi.current() == Abi.macosArm64)
          '/opt/homebrew/opt/sqlite/lib/libsqlite3.dylib'
        else
          '/usr/local/opt/sqlite/lib/libsqlite3.dylib',
      ],
      'linux' => ['libsqlite3.so.0'],
      _ => throw const EfsException(
        EfsErrorCode.unsupported,
        'system SQLite is supported only on Windows, macOS and Linux',
      ),
    };
    SystemSqlite? previous;
    for (final path in paths) {
      try {
        final sqlite = SystemSqlite._(
          native.SqliteBindings(DynamicLibrary.open(path)),
        );
        if (sqlite.versionNumber >= minimumVersion) return sqlite;
        previous ??= sqlite;
      } on ArgumentError {
        // Library or entry point missing; try the next install location.
      }
    }
    if (previous != null) return previous; // The probe can still report it.
    throw EfsException(
      EfsErrorCode.unsupportedFormat,
      'could not load system SQLite; install or update the SQLite library for '
      '${Platform.operatingSystem}',
    );
  }
}

/// A synchronous SQLite connection. Use and close it on its owning isolate.
final class Database {
  Database._(this._api, this._handle);

  static const _maxCachedStatements = 256;
  final native.SqliteBindings _api;
  Pointer<native.sqlite3> _handle;
  final _statements = <String, Pointer<native.sqlite3_stmt>>{};

  static Database open(
    String path, {
    OpenMode mode = OpenMode.readWriteCreate,
  }) {
    final sqlite = SystemSqlite.loaded;
    sqlite.requireSupported();
    final api = sqlite._bindings;
    if (path.contains('\u0000')) {
      throw ArgumentError('Database path cannot contain a NUL');
    }
    final flags = switch (mode) {
      OpenMode.readOnly => native.SQLITE_OPEN_READONLY,
      OpenMode.readWrite => native.SQLITE_OPEN_READWRITE,
      OpenMode.readWriteCreate =>
        native.SQLITE_OPEN_READWRITE | native.SQLITE_OPEN_CREATE,
    };
    return using((arena) {
      final output = arena<Pointer<native.sqlite3>>();
      final rc = api.sqlite3_open_v2(
        (path == ':memory:' ? path : p.absolute(path))
            .toNativeUtf8(allocator: arena)
            .cast(),
        output,
        flags | native.SQLITE_OPEN_FULLMUTEX | native.SQLITE_OPEN_EXRESCODE,
        nullptr,
      );
      final handle = output.value;
      if (rc != native.SQLITE_OK) {
        if (handle != nullptr) api.sqlite3_close_v2(handle);
        throw SqliteException(rc);
      }
      final db = Database._(api, handle);
      try {
        // SQLite may silently fall back to read-only on a READWRITE open.
        if (mode != OpenMode.readOnly &&
            api.sqlite3_db_readonly(
                  handle,
                  'main'.toNativeUtf8(allocator: arena).cast(),
                ) ==
                1) {
          throw const SqliteException(native.SQLITE_READONLY);
        }
        db.execute('PRAGMA trusted_schema = OFF');
        return db;
      } catch (_) {
        db.close();
        rethrow;
      }
    });
  }

  static Database openInMemory() => open(':memory:');

  Pointer<native.sqlite3> get _openHandle {
    if (_handle == nullptr) throw StateError('SQLite connection is closed');
    return _handle;
  }

  bool get autocommit => _api.sqlite3_get_autocommit(_openHandle) != 0;
  int get updatedRows => _api.sqlite3_changes(_openHandle);
  int get lastInsertRowId => _api.sqlite3_last_insert_rowid(_openHandle);

  void execute(String sql, [List<Object?> params = const []]) =>
      _run(sql, params, collect: false);

  List<Row> select(String sql, [List<Object?> params = const []]) =>
      _run(sql, params, collect: true);

  List<Row> _run(String sql, List<Object?> params, {required bool collect}) {
    final handle = _openHandle;
    // Some PRAGMAs act during prepare rather than step. Cache only DML.
    final cacheable = _cacheableSql.hasMatch(sql);
    return using((arena) {
      final statement = _statements.remove(sql) ?? _prepare(handle, sql, arena);
      var completed = false;
      try {
        if (_api.sqlite3_bind_parameter_count(statement) != params.length) {
          throw ArgumentError('Wrong number of SQLite bind parameters');
        }
        for (var i = 0; i < params.length; i++) {
          _check(_bind(statement, i + 1, params[i], arena));
        }
        final rows = <Row>[];
        List<String>? columns;
        var rc = _api.sqlite3_step(statement);
        while (rc == native.SQLITE_ROW) {
          if (collect) {
            // Read names after the first step, which may auto-reprepare.
            columns ??= List.generate(_api.sqlite3_column_count(statement), (
              i,
            ) {
              final name = _api.sqlite3_column_name(statement, i);
              if (name == nullptr) {
                throw const SqliteException(native.SQLITE_NOMEM);
              }
              return name.cast<Utf8>().toDartString();
            });
            rows.add({
              for (var i = 0; i < columns.length; i++)
                columns[i]: _readColumn(statement, i),
            });
          }
          rc = _api.sqlite3_step(statement);
        }
        if (rc != native.SQLITE_DONE) throw SqliteException(rc);
        completed = true;
        return rows;
      } finally {
        // STATIC bindings must be cleared or finalized before the arena
        // releases them. Never replay an operation that ran and failed.
        if (cacheable &&
            completed &&
            _api.sqlite3_reset(statement) == native.SQLITE_OK &&
            _api.sqlite3_clear_bindings(statement) == native.SQLITE_OK) {
          if (_statements.length == _maxCachedStatements) {
            _api.sqlite3_finalize(_statements.remove(_statements.keys.first)!);
          }
          _statements[sql] = statement;
        } else {
          _api.sqlite3_finalize(statement);
        }
      }
    });
  }

  static final _cacheableSql = RegExp(
    r'^\s*(SELECT|INSERT|UPDATE|DELETE|REPLACE|WITH)\b',
    caseSensitive: false,
  );

  Pointer<native.sqlite3_stmt> _prepare(
    Pointer<native.sqlite3> handle,
    String sql,
    Arena arena,
  ) {
    if (sql.contains('\u0000')) throw ArgumentError('SQL cannot contain a NUL');
    final input = sql.toNativeUtf8(allocator: arena).cast<Char>();
    final output = arena<Pointer<native.sqlite3_stmt>>();
    final tail = arena<Pointer<Char>>();
    _check(_api.sqlite3_prepare_v2(handle, input, -1, output, tail));
    final statement = output.value;
    if (statement == nullptr ||
        tail.value.cast<Utf8>().toDartString().trim().isNotEmpty) {
      if (statement != nullptr) _api.sqlite3_finalize(statement);
      throw ArgumentError('Expected exactly one SQLite statement');
    }
    return statement;
  }

  int _bind(
    Pointer<native.sqlite3_stmt> stmt,
    int index,
    Object? value,
    Arena arena,
  ) {
    switch (value) {
      case null:
        return _api.sqlite3_bind_null(stmt, index);
      case int():
        return _api.sqlite3_bind_int64(stmt, index, value);
      case double():
        return _api.sqlite3_bind_double(stmt, index, value);
      case String():
        // UTF lengths are explicit so stored strings can contain NUL bytes.
        final bytes = utf8.encode(value);
        final length = bytes.length;
        if (length > 0x7fffffff) {
          throw ArgumentError('SQLite text is too large');
        }
        final text = arena<Uint8>(length + 1);
        text.asTypedList(length).setAll(0, bytes);
        return _api.sqlite3_bind_text(
          stmt,
          index,
          text.cast(),
          length,
          nullptr,
        );
      case List<int>():
        final length = value.length;
        if (length > 0x7fffffff) {
          throw ArgumentError('SQLite blob is too large');
        }
        final blob = arena<Uint8>(length == 0 ? 1 : length);
        blob.asTypedList(length).setAll(0, value);
        return _api.sqlite3_bind_blob(
          stmt,
          index,
          blob.cast(),
          length,
          nullptr,
        );
      default:
        throw ArgumentError(
          'Unsupported SQLite bind type: ${value.runtimeType}',
        );
    }
  }

  Object? _readColumn(Pointer<native.sqlite3_stmt> stmt, int index) {
    switch (_api.sqlite3_column_type(stmt, index)) {
      case native.SQLITE_INTEGER:
        return _api.sqlite3_column_int64(stmt, index);
      case native.SQLITE_FLOAT:
        return _api.sqlite3_column_double(stmt, index);
      case native.SQLITE_TEXT:
        final text = _api.sqlite3_column_text(stmt, index);
        if (text == nullptr) throw const SqliteException(native.SQLITE_NOMEM);
        return text.cast<Utf8>().toDartString(
          length: _api.sqlite3_column_bytes(stmt, index),
        );
      case native.SQLITE_BLOB:
        final blob = _api.sqlite3_column_blob(stmt, index).cast<Uint8>();
        final length = _api.sqlite3_column_bytes(stmt, index);
        if (blob == nullptr) {
          if (_api.sqlite3_extended_errcode(_handle) == native.SQLITE_NOMEM) {
            throw const SqliteException(native.SQLITE_NOMEM);
          }
          return Uint8List(0);
        }
        return Uint8List.fromList(blob.asTypedList(length));
      default:
        return null;
    }
  }

  /// Copies the source's pinned read boundary in one SQLite backup step.
  Future<void> backupTo(Database destination) async {
    final source = _openHandle;
    final target = destination._openHandle;
    using((arena) {
      final main = 'main'.toNativeUtf8(allocator: arena).cast<Char>();
      final backup = _api.sqlite3_backup_init(target, main, source, main);
      if (backup == nullptr) {
        throw SqliteException(_api.sqlite3_extended_errcode(target));
      }
      final step = _api.sqlite3_backup_step(backup, -1);
      final finish = _api.sqlite3_backup_finish(backup);
      // finish can return OK after BUSY/LOCKED even though nothing was copied.
      if (step != native.SQLITE_DONE) throw SqliteException(step);
      _check(finish);
    });
  }

  void close() {
    if (_handle == nullptr) return;
    for (final statement in _statements.values) {
      _api.sqlite3_finalize(statement);
    }
    _statements.clear();
    _check(_api.sqlite3_close_v2(_handle));
    _handle = nullptr;
  }

  static void _check(int code) {
    if (code != native.SQLITE_OK) throw SqliteException(code);
  }
}
