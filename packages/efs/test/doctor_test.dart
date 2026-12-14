// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:efs/efs.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

/// Doctor (`Workspace.doctor`, plan §6): a healthy workspace verifies
/// clean in both tiers; deliberately corrupted copies (raw SQLite
/// tampering between closes) surface stable finding codes.
void main() {
  late Directory dir;
  late String dbPath;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('efs_doctor_test_');
    dbPath = '${dir.path}/work.db';
  });

  tearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  Workspace admin(Efs efs) => efs.workspace(
    WorkspaceGrant(
      workspaceId: efs.info.workspaceId,
      capabilities: {Capability.admin},
    ),
  );

  /// Seeds a workspace with files, a symlink, KV, and a projected
  /// audit call, then closes it so raw tampering can begin.
  Future<void> seed() async {
    final efs = await Efs.open(dbPath, const OpenOptions(create: true));
    final ws = admin(efs);
    await ws.fs.writeFile('/hello.txt', utf8.encode('hello doctor'));
    await ws.fs.mkdir('/dir');
    await ws.fs.writeFile('/dir/data.bin', Uint8List.fromList([1, 2, 3, 4]));
    await ws.fs.link('/hello.txt', '/dir/hard.txt');
    await ws.fs.symlink('/hello.txt', '/dir/link');
    await ws.kv.set('k', {'v': 1});
    final run = await ws.audit.beginRun(agentId: 'a', sessionId: 's');
    final call = await ws.audit.beginCall(run, name: 'tool');
    await ws.audit.finishCall(
      call,
      status: AuditStatus.succeeded,
      result: 'ok',
      elapsed: const Duration(milliseconds: 3),
    );
    await ws.audit.endRun(run, status: AuditStatus.succeeded);
    await efs.close();
  }

  /// Applies raw SQL to the seeded database file.
  void tamper(String sql) {
    final raw = sqlite3.open(dbPath);
    try {
      raw.execute(sql);
    } finally {
      raw.close();
    }
    // Checkpoint the WAL so the next open sees exactly this state.
    final check = sqlite3.open(dbPath, mode: OpenMode.readWrite);
    try {
      check.execute('PRAGMA wal_checkpoint(TRUNCATE)');
    } finally {
      check.close();
    }
  }

  Future<DoctorReport> doctorOf({DoctorMode mode = DoctorMode.deep}) async {
    final efs = await Efs.open(
      dbPath,
      const OpenOptions(readOnly: true),
    );
    addTearDown(efs.close);
    return admin(efs).doctor(mode: mode);
  }

  Set<String> codes(DoctorReport report) =>
      report.findings.map((f) => f.code).toSet();

  test('healthy workspace verifies clean (deep and quick)', () async {
    await seed();
    final deep = await doctorOf();
    expect(deep.ok, isTrue, reason: '${deep.findings}');
    expect(deep.findings, isEmpty);
    expect(deep.inodesChecked, greaterThan(2));
    expect(deep.dentriesChecked, greaterThan(2));
    expect(deep.chunksChecked, greaterThan(0));

    final quick = await doctorOf(mode: DoctorMode.quick);
    expect(quick.ok, isTrue, reason: '${quick.findings}');
    expect(quick.mode, DoctorMode.quick);
  });

  test('doctor requires the read capability', () async {
    await seed();
    final efs = await Efs.open(dbPath, const OpenOptions(readOnly: true));
    addTearDown(efs.close);
    final noRead = efs.workspace(
      WorkspaceGrant(
        workspaceId: efs.info.workspaceId,
        capabilities: {Capability.mutate},
      ),
    );
    await expectLater(
      noRead.doctor(),
      throwsA(
        isA<EfsException>().having(
          (e) => e.code,
          'code',
          EfsErrorCode.permissionDenied,
        ),
      ),
    );
  });

  test('a missing chunk is a density error', () async {
    await seed();
    tamper(
      'DELETE FROM fs_data WHERE ino = (SELECT ino FROM fs_inode WHERE ino > 1 AND (mode & 61440) = 32768 LIMIT 1) AND chunk_index = 0',
    );
    final report = await doctorOf();
    expect(report.ok, isFalse);
    expect(codes(report), contains('chunk-density'));
  });

  test('a wrong nlink is reported', () async {
    await seed();
    tamper(
      'UPDATE fs_inode SET nlink = 9 WHERE ino = '
      '(SELECT ino FROM fs_dentry WHERE name = \'hello.txt\')',
    );
    final report = await doctorOf();
    expect(report.ok, isFalse);
    expect(codes(report), contains('nlink'));
  });

  test('a dentry to a missing inode is reported', () async {
    await seed();
    tamper(
      "INSERT INTO fs_dentry (name, parent_ino, ino) VALUES ('ghost', 1, 999999)",
    );
    final report = await doctorOf();
    expect(report.ok, isFalse);
    expect(codes(report), contains('dentry-target'));
  });

  test('invalid KV JSON is reported without leaking the value', () async {
    await seed();
    tamper("UPDATE kv_store SET value = 'CANARY-not-json' WHERE key = 'k'");
    final report = await doctorOf();
    expect(report.ok, isFalse);
    expect(codes(report), contains('kv-json'));
    expect(report.findings.toString(), isNot(contains('CANARY')));
  });

  test('logical-bytes drift is reported', () async {
    await seed();
    tamper('UPDATE efs_space SET logical_bytes = logical_bytes + 12345');
    final report = await doctorOf();
    expect(report.ok, isFalse);
    expect(codes(report), contains('logical-bytes'));
  });

  test('a symlink row on a regular file is reported', () async {
    await seed();
    tamper(
      'INSERT INTO fs_symlink (ino, target) SELECT ino, \'/x\' FROM fs_inode '
      'WHERE ino = (SELECT ino FROM fs_dentry WHERE name = \'hello.txt\')',
    );
    final report = await doctorOf();
    expect(report.ok, isFalse);
    expect(codes(report), contains('symlink-target'));
  });
}
