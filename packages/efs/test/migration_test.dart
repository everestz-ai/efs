// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

import 'dart:convert';
import 'dart:io';

import 'package:efs/efs.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

/// Schema migration v1 -> v2 (Phase 9 COW tables): writable opens
/// migrate transactionally under fencing; read-only v1 opens refuse.
void main() {
  late Directory dir;
  late String dbPath;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('efs_migration_test_');
    dbPath = '${dir.path}/work.db';
  });

  tearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  /// Creates a v2 database with content, then surgically rewinds it
  /// to a v1 shape (drop COW tables + v2 migration row).
  Future<void> seedV1() async {
    final efs = await Efs.open(dbPath, const OpenOptions(create: true));
    final ws = efs.workspace(
      WorkspaceGrant(
        workspaceId: efs.info.workspaceId,
        capabilities: {Capability.admin},
      ),
    );
    await ws.fs.writeFile('/keep.txt', utf8.encode('survivor'));
    await efs.close();

    final raw = sqlite3.open(dbPath);
    raw.execute('DROP TABLE efs_content_ref');
    raw.execute('DROP TABLE efs_branch');
    raw.execute('DELETE FROM efs_migration WHERE version = 2');
    raw.execute(
      "INSERT INTO efs_migration(version, applied_us, migration_hash) "
      "VALUES (1, 1700000000000000, 'v1fixture')",
    );
    raw.close();
  }

  test('read-only v1 open refuses with a migration hint', () async {
    await seedV1();
    await expectLater(
      Efs.open(dbPath, const OpenOptions(readOnly: true)),
      throwsA(
        isA<EfsException>()
            .having((e) => e.code, 'code', EfsErrorCode.unsupportedFormat)
            .having((e) => e.message, 'message', contains('migrate')),
      ),
    );
  });

  test('writable v1 open migrates to v2 and preserves content', () async {
    await seedV1();
    final efs = await Efs.open(dbPath);
    final ws = efs.workspace(
      WorkspaceGrant(
        workspaceId: efs.info.workspaceId,
        capabilities: {Capability.admin},
      ),
    );
    expect(
      utf8.decode(await ws.fs.readFile('/keep.txt')),
      'survivor',
    );
    await ws.fs.writeFile('/after.txt', utf8.encode('migrated'));
    final report = await ws.doctor();
    expect(report.ok, isTrue, reason: '${report.findings}');
    await efs.close();

    final raw = sqlite3.open(dbPath, mode: OpenMode.readOnly);
    addTearDown(raw.close);
    final tables = {
      for (final row in raw.select(
        "SELECT name FROM sqlite_master WHERE type = 'table'",
      ))
        row['name'] as String,
    };
    expect(tables, containsAll(['efs_branch', 'efs_content_ref']));
    final versions = [
      for (final row in raw.select(
        'SELECT version FROM efs_migration ORDER BY version',
      ))
        row['version'],
    ];
    expect(versions, [1, 2]);
  });
}
