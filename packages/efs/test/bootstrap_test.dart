// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

import 'dart:io';

import 'package:efs/efs.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

void main() {
  late Directory dir;
  late String dbPath;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('efs_bootstrap_test_');
    dbPath = '${dir.path}/work.db';
  });

  tearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  test('create bootstraps a managed spec-0.4 database', () async {
    final efs = await Efs.open(dbPath, const OpenOptions(create: true));
    final info = efs.info;
    expect(info.schemaVersion, '0.4');
    expect(info.chunkSize, 4096);
    expect(info.profile, 'dense');
    expect(info.revision, 0);
    expect(info.readOnly, isFalse);
    expect(info.workspaceId, isNotEmpty);
    expect(info.epoch, isNotEmpty);
    await efs.close();
    // Idempotent close.
    await efs.close();
  });

  test(
    'bootstrap writes portable tables, root inode, and managed rows',
    () async {
      final efs = await Efs.open(dbPath, const OpenOptions(create: true));
      await efs.close();

      final raw = sqlite3.open(dbPath);
      addTearDown(raw.close);

      final tables = raw
          .select("SELECT name FROM sqlite_master WHERE type = 'table'")
          .map((row) => row['name'] as String)
          .toSet();
      for (final table in [
        'fs_config',
        'fs_inode',
        'fs_dentry',
        'fs_data',
        'fs_symlink',
        'kv_store',
        'tool_calls',
        'efs_space',
        'efs_migration',
        'efs_event',
        'efs_inode_rev',
      ]) {
        expect(tables, contains(table), reason: 'missing table $table');
      }
      // COW tables landed with schema v2 (Phase 9).
      expect(tables, containsAll(['efs_branch', 'efs_content_ref']));

      final config = raw.select('SELECT key, value FROM fs_config');
      final configMap = {
        for (final r in config) r['key'] as String: r['value'] as String,
      };
      expect(configMap['schema_version'], '0.4');
      expect(configMap['chunk_size'], '4096');

      final root = raw.select('SELECT * FROM fs_inode WHERE ino = 1');
      expect(root, hasLength(1));
      expect(root.first['mode'], 16877); // 0040755 octal
      expect(root.first['nlink'], 1);
      expect(root.first['size'], 0);
      expect(raw.select('SELECT * FROM fs_dentry'), isEmpty);

      final space = raw.select('SELECT * FROM efs_space');
      expect(space, hasLength(1));
      expect(space.first['profile'], 'dense');
      expect(space.first['revision'], 0);

      final migration = raw.select('SELECT * FROM efs_migration');
      expect(migration.first['version'], managedSchemaVersion);
      expect(migration.first['migration_hash'], isA<String>());
      expect(
        (migration.first['migration_hash'] as String).length,
        64,
      ); // sha256 hex

      final journal = raw.select('PRAGMA journal_mode');
      expect(journal.first['journal_mode'], 'wal');
    },
  );

  test('reopen preserves identity and does not re-bootstrap', () async {
    final first = await Efs.open(dbPath, const OpenOptions(create: true));
    final firstInfo = first.info;
    await first.close();

    final second = await Efs.open(dbPath);
    expect(second.info.workspaceId, firstInfo.workspaceId);
    expect(second.info.epoch, firstInfo.epoch);
    expect(second.info.revision, 0);
    await second.close();
  });

  test('read-only open works on an existing managed database', () async {
    final efs = await Efs.open(dbPath, const OpenOptions(create: true));
    await efs.close();

    final readOnly = await Efs.open(dbPath, const OpenOptions(readOnly: true));
    expect(readOnly.info.readOnly, isTrue);
    await readOnly.close();
  });

  test(
    'missing file without create is notFound, without leaking the host path',
    () async {
      EfsException? caught;
      try {
        await Efs.open(dbPath);
      } on EfsException catch (e) {
        caught = e;
      }
      expect(caught, isNotNull);
      expect(caught!.code, EfsErrorCode.notFound);
      expect(caught.toString(), isNot(contains(dir.path)));
    },
  );

  test('portable-only database is refused pending validated import', () async {
    final raw = sqlite3.open(dbPath);
    raw.execute(
      'CREATE TABLE fs_config (key TEXT PRIMARY KEY, value TEXT NOT NULL)',
    );
    raw.execute(
      "INSERT INTO fs_config VALUES ('schema_version', '0.4'), ('chunk_size', '4096')",
    );
    raw.close();

    await expectLater(
      Efs.open(dbPath),
      throwsA(
        isA<EfsException>().having(
          (e) => e.code,
          'code',
          EfsErrorCode.unsupportedFormat,
        ),
      ),
    );
  });

  test('non-4096 creation chunk size is a programmer error', () async {
    await expectLater(
      Efs.open(dbPath, const OpenOptions(create: true, chunkSize: 8192)),
      throwsA(isA<ArgumentError>()),
    );
    expect(File(dbPath).existsSync(), isFalse);
  });

  test(':memory: database bootstraps ephemerally', () async {
    final efs = await Efs.open(':memory:', const OpenOptions(create: true));
    expect(efs.info.path, ':memory:');
    expect(efs.info.workspaceId, isNotEmpty);
    await efs.close();
  });
}
