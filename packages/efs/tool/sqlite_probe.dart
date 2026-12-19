// Copyright 2026 the everestz

/// Qualifies the actually-loaded SQLite build.
///
/// Prints the system library version/source id, confirms WAL mode on a
/// real file, and exercises the online-backup path used by
/// snapshots. Run with:
///
/// dart run tool/sqlite_probe.dart
///
/// The probe is a development diagnostic, not part of the public API.
library;

import 'dart:io';

import 'package:efs/src/db/system_database.dart';

Future<void> main() async {
  final sqlite = SystemSqlite.loaded;
  stdout
    ..writeln('SQLite library version : ${sqlite.version}')
    ..writeln('SQLite source ID       : ${sqlite.sourceId}')
    ..writeln('SQLite version number  : ${sqlite.versionNumber}')
    ..writeln(
      'Compile options        : ${sqlite.compileOptions.join(', ')}',
    );

  final inMemory = Database.openInMemory();
  final row = inMemory
      .select('SELECT sqlite_version() AS v, sqlite_source_id() AS s')
      .first;
  stdout
    ..writeln('SQL sqlite_version()    : ${row['v']}')
    ..writeln('SQL sqlite_source_id()  : ${row['s']}');
  inMemory
    ..execute('CREATE TABLE probe (x INTEGER)')
    ..execute('INSERT INTO probe VALUES (42)');

  final copy = Database.openInMemory();
  await inMemory.backupTo(copy);
  final copied = copy.select('SELECT x FROM probe').first['x'];
  stdout.writeln('backup smoke test       : x=$copied (expected 42)');
  copy.close();
  inMemory.close();

  final dir = Directory.systemTemp.createTempSync('efs_probe_');
  try {
    final fileDb = Database.open('${dir.path}/probe.db');
    final journal = fileDb
        .select('PRAGMA journal_mode = WAL')
        .first['journal_mode'];
    stdout.writeln('file journal_mode       : $journal (expected wal)');
    fileDb.close();
  } finally {
    dir.deleteSync(recursive: true);
  }
}
