// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

import 'dart:io';
import 'dart:typed_data';

import 'package:efs/src/db/system_database.dart';
import 'package:test/test.dart';

void main() {
  const query = 'SELECT ? AS text, ? AS bytes, ? AS number, ? AS real';

  test('saved results own their text and blob data across statement reuse', () {
    final db = Database.openInMemory();
    addTearDown(db.close);
    final blob = Uint8List(1024 * 1024)..[0] = 17;
    final row = db.select(query, [
      'é\u0000🌍',
      blob,
      -0x8000000000000000,
      1.25,
    ]).single;
    blob[0] = 99;
    final empty = db.select(query, [
      '',
      <int>[],
      0x7fffffffffffffff,
      null,
    ]).single;
    final nulls = db.select(query, [null, null, null, null]).single;
    db.close();

    expect(row['text'], 'é\u0000🌍');
    expect(row['bytes'], hasLength(blob.length));
    expect((row['bytes'] as Uint8List).first, 17);
    expect(row['number'], -0x8000000000000000);
    expect(row['real'], 1.25);
    expect(empty['text'], '');
    expect(
      empty['bytes'],
      isA<Uint8List>().having((b) => b.length, 'length', 0),
    );
    expect(empty['number'], 0x7fffffffffffffff);
    expect(nulls.values, everyElement(isNull));
    expect(() => db.select(query), throwsStateError);
  });

  test('cached statements reprepare after schema change and evict safely', () {
    final db = Database.openInMemory();
    addTearDown(db.close);
    db.execute('CREATE TABLE t (x INTEGER UNIQUE)');
    const insert = 'INSERT INTO t VALUES (?)';
    db.execute(insert, [1]);
    expect(() => db.execute(insert, [1]), throwsA(isA<SqliteException>()));
    db.execute(insert, [2]);
    expect(db.select('SELECT * FROM t').first.keys, ['x']);
    db.execute('ALTER TABLE t ADD COLUMN y TEXT');
    expect(db.select('SELECT * FROM t').first.keys, ['x', 'y']);
    for (var n = 0; n < 300; n++) {
      expect(db.select('SELECT $n AS n').single['n'], n);
    }
    expect(db.select('SELECT * FROM t'), hasLength(2));
  });

  test('read-only and read/write open modes never create new files', () {
    final dir = Directory.systemTemp.createTempSync('efs_db_modes_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final path = '${dir.path}${Platform.pathSeparator}mode.db';
    for (final mode in [OpenMode.readOnly, OpenMode.readWrite]) {
      expect(
        () => Database.open(path, mode: mode),
        throwsA(isA<SqliteException>()),
      );
      expect(File(path).existsSync(), isFalse);
    }
    final writer = Database.open(path)..execute('CREATE TABLE t (x INTEGER)');
    writer.close();
    final reader = Database.open(path, mode: OpenMode.readOnly);
    addTearDown(reader.close);
    expect(
      () => reader.execute('INSERT INTO t VALUES (1)'),
      throwsA(isA<SqliteException>().having((e) => e.resultCode, 'code', 8)),
    );
  });

  test(
    'backup uses the pinned boundary and errors preserve BUSY codes',
    () async {
      final dir = Directory.systemTemp.createTempSync('efs_db_backup_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final path = '${dir.path}${Platform.pathSeparator}source.db';
      final writer = Database.open(path);
      addTearDown(writer.close);
      expect(
        writer.select('PRAGMA journal_mode = WAL').single.values.single,
        'wal',
      );
      writer.execute('CREATE TABLE t (x INTEGER)');
      writer.execute('INSERT INTO t VALUES (1)');
      final reader = Database.open(path, mode: OpenMode.readWrite);
      addTearDown(reader.close);
      reader.execute('BEGIN');
      expect(reader.autocommit, isFalse);
      expect(reader.select('SELECT x FROM t').single['x'], 1);
      writer.execute('BEGIN IMMEDIATE');
      final contender = Database.open(path, mode: OpenMode.readWrite);
      addTearDown(contender.close);
      contender.execute('PRAGMA busy_timeout = 0');
      expect(
        () => contender.execute('BEGIN IMMEDIATE'),
        throwsA(isA<SqliteException>().having((e) => e.resultCode, 'code', 5)),
      );
      writer.execute('UPDATE t SET x = 2');
      writer.execute('COMMIT');
      final destination = Database.openInMemory();
      addTearDown(destination.close);
      await reader.backupTo(destination);
      expect(destination.select('SELECT x FROM t').single['x'], 1);
      expect(
        () => reader.execute('UPDATE t SET x = 3'),
        throwsA(
          isA<SqliteException>()
              .having((e) => e.resultCode, 'primary code', 5)
              .having((e) => e.extendedResultCode, 'extended code', 517),
        ),
      );
      reader.execute('ROLLBACK');
      expect(reader.autocommit, isTrue);
      expect(reader.select('SELECT x FROM t').single['x'], 2);
    },
  );
}
