// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

/// Phase 1 probe: qualify the actually-loaded SQLite build (plan §17 Q4).
///
/// Prints the system library version/source id, confirms WAL mode on a
/// real file, and exercises the online-backup path used by Phase 8
/// snapshots. Run with:
///
///     dart run tool/sqlite_probe.dart
///
/// The probe is a development diagnostic, not part of the public API.
library;

import 'dart:io';

import 'package:efs/src/db/system_database.dart';

Future<void> main() async {
  final sqlite = SystemSqlite.loaded;
  stdout.writeln('SQLite library version : ${sqlite.version}');
  stdout.writeln('SQLite source ID       : ${sqlite.sourceId}');
  stdout.writeln('SQLite version number  : ${sqlite.versionNumber}');
  stdout.writeln(
    'Compile options        : ${sqlite.compileOptions.join(', ')}',
  );

  final inMemory = Database.openInMemory();
  final row = inMemory
      .select('SELECT sqlite_version() AS v, sqlite_source_id() AS s')
      .first;
  stdout.writeln('SQL sqlite_version()    : ${row['v']}');
  stdout.writeln('SQL sqlite_source_id()  : ${row['s']}');
  inMemory.execute('CREATE TABLE probe (x INTEGER)');
  inMemory.execute('INSERT INTO probe VALUES (42)');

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
