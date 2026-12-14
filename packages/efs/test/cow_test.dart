// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:efs/efs.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

/// COW branching gates (Phase 9, plan §9/§15): fork copies no file
/// content, writes materialize touched chunks only, truncate clips
/// inheritance (no resurrection), snapshot-of-branch flattens.
void main() {
  late Directory dir;
  late String repoPath;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('efs_cow_test_');
    repoPath = '${dir.path}/repo';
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

  Uint8List pattern(int n) =>
      Uint8List.fromList(List.generate(n, (i) => i % 251));

  /// Seeds source workspace 'src' with [content] at /big.bin and a
  /// catalog snapshot 's1'. Returns the snapshot info.
  Future<SnapshotInfo> seedSource(Uint8List content) async {
    final efs = await Efs.openWorkspace(
      repoPath,
      'src',
      const OpenOptions(create: true),
    );
    final ws = admin(efs);
    await ws.fs.writeFile('/big.bin', content);
    await ws.fs.link('/big.bin', '/hard.bin');
    final info = await ws.snapshots.create('s1');
    await efs.close();
    return info;
  }

  Future<Workspace> checkoutFork(String snapRef, String name) async {
    final src = await Efs.openWorkspace(repoPath, 'src');
    final fork = await admin(src).snapshots.checkout(
      snapRef,
      workspaceName: name,
    );
    await src.close();
    return fork;
  }

  String generationFile() => Directory(
    '$repoPath/generations',
  ).listSync().whereType<File>().firstWhere((f) => f.path.endsWith('.db')).path;

  int rawCount(String dbPath, String sql, [List<Object?> params = const []]) {
    final raw = sqlite3.open(dbPath, mode: OpenMode.readOnly);
    try {
      return raw.select(sql, params).first['n'] as int;
    } finally {
      raw.close();
    }
  }

  test('fork copies no content; reads resolve through the base', () async {
    final content = pattern(1024 * 1024);
    final info = await seedSource(content);
    final snapFile = '$repoPath/snapshots/${info.id}.db';
    final snapSize = File(snapFile).lengthSync();

    final fork = await checkoutFork(info.id, 'fork1');
    addTearDown(() => fork.close());
    expect(await fork.fs.readFile('/big.bin'), content);
    final report = await fork.doctor();
    expect(report.ok, isTrue, reason: '${report.findings}');
    expect(
      report.findings.map((f) => f.code),
      contains('cow-chunks'),
      reason: 'live COW density check is explicitly partial',
    );

    await fork.close();
    // The branch generation (newest .db by exclusion of source gen)
    // is metadata-sized after VACUUM, nowhere near the 1 MiB payload.
    final genFiles = Directory('$repoPath/generations')
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.db'))
        .toList();
    final sizes = genFiles.map((f) => f.lengthSync()).toList()..sort();
    expect(sizes.first, lessThan(snapSize ~/ 2));
    // Base artifact untouched.
    expect(File(snapFile).lengthSync(), snapSize);
  });

  test('partial write materializes only the touched chunk', () async {
    final content = pattern(1024 * 1024);
    final info = await seedSource(content);
    final fork = await checkoutFork(info.id, 'fork1');
    final stat = await fork.fs.stat('/big.bin');
    final handle = await fork.fs.openFile('/big.bin');
    await handle.writeAt(5 * 4096 + 10, utf8.encode('XYZ'));
    await handle.close();
    final after = await fork.fs.readFile('/big.bin');
    expect(after.sublist(5 * 4096 + 10, 5 * 4096 + 13), utf8.encode('XYZ'));
    expect(after[0], content[0]);
    await fork.close();

    // Find the fork generation by excluding the source generation:
    // both exist; the fork's has exactly one local chunk row.
    final gens = Directory('$repoPath/generations')
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.db'))
        .map((f) => f.path)
        .toList();
    final counts = [
      for (final g in gens)
        rawCount(g, 'SELECT COUNT(*) AS n FROM fs_data WHERE ino = ?', [
          stat.ino,
        ]),
    ]..sort();
    expect(counts, [1, 256], reason: 'fork=1 materialized, source=256 dense');
  });

  test('truncate clips inheritance; re-expansion reads zeros', () async {
    final info = await seedSource(utf8.encode('abcdefghij'));
    final fork = await checkoutFork(info.id, 'fork1');
    addTearDown(() => fork.close());
    final handle = await fork.fs.openFile('/big.bin');
    await handle.truncate(4);
    expect(utf8.decode(await handle.readAt(0, 10)), 'abcd');
    await handle.truncate(10);
    expect(
      await handle.readAt(0, 10),
      [97, 98, 99, 100, 0, 0, 0, 0, 0, 0],
    );
    await handle.close();
    // Base still has the original bytes for other forks.
    final fork2 = await checkoutFork(info.id, 'fork2');
    addTearDown(() => fork2.close());
    expect(utf8.decode(await fork2.fs.readFile('/big.bin')), 'abcdefghij');
  });

  test('hardlink aliases share the inode and its materialization', () async {
    final info = await seedSource(utf8.encode('shared-bytes'));
    final fork = await checkoutFork(info.id, 'fork1');
    addTearDown(() => fork.close());
    expect(
      (await fork.fs.stat('/big.bin')).ino,
      (await fork.fs.stat('/hard.bin')).ino,
    );
    final handle = await fork.fs.openFile('/hard.bin');
    await handle.writeAt(0, utf8.encode('SHARED'));
    await handle.close();
    expect(utf8.decode(await fork.fs.readFile('/big.bin')), 'SHARED-bytes');
  });

  test('unlink-while-open keeps inherited reads until close', () async {
    final info = await seedSource(utf8.encode('pinned-content'));
    final fork = await checkoutFork(info.id, 'fork1');
    addTearDown(() => fork.close());
    final stat = await fork.fs.stat('/big.bin');
    final handle = await fork.fs.openFile('/big.bin');
    await fork.fs.remove('/big.bin');
    await fork.fs.remove('/hard.bin');
    expect(
      utf8.decode(await handle.readAt(0, 100)),
      'pinned-content',
    );
    await handle.close();
    await expectLater(fork.fs.stat('/big.bin'), throwsA(isA<EfsException>()));
    final gen = generationFile();
    expect(
      rawCount(gen, 'SELECT COUNT(*) AS n FROM efs_content_ref WHERE ino = ?', [
        stat.ino,
      ]),
      0,
      reason: 'ref reaped with the inode',
    );
  });

  test(
    'snapshot of a branch flattens to a standalone dense artifact',
    () async {
      final content = pattern(50000);
      final info = await seedSource(content);
      final fork = await checkoutFork(info.id, 'fork1');
      addTearDown(() => fork.close());
      final handle = await fork.fs.openFile('/big.bin');
      await handle.writeAt(100, utf8.encode('PATCH!'));
      await handle.close();
      final flat = await fork.snapshots.create('flat1');
      final flatPath = '$repoPath/snapshots/${flat.id}.db';
      final raw = sqlite3.open(flatPath, mode: OpenMode.readOnly);
      final profile = raw
          .select('SELECT profile FROM efs_space')
          .first['profile'];
      final branchRows = raw
          .select('SELECT COUNT(*) AS n FROM efs_branch')
          .first['n'];
      raw.close();
      expect(profile, 'dense');
      expect(branchRows, 0);

      final view = await fork.snapshots.openView(flat.id);
      addTearDown(() => view.close());
      final bytes = await view.fs.readFile('/big.bin');
      expect(bytes.sublist(100, 106), utf8.encode('PATCH!'));
      expect(bytes[0], content[0]);
      final report = await view.doctor();
      expect(report.ok, isTrue, reason: '${report.findings}');
      expect(report.findings.map((f) => f.code), isNot(contains('cow-chunks')));
    },
  );

  test('export of a branch emits the resolved logical view', () async {
    final content = pattern(20000);
    final info = await seedSource(content);
    final fork = await checkoutFork(info.id, 'fork1');
    addTearDown(() => fork.close());
    final handle = await fork.fs.openFile('/big.bin');
    await handle.writeAt(0, utf8.encode('HEAD'));
    await handle.close();
    final exportPath = '${dir.path}/cow-export.db';
    await fork.snapshots.exportToFile(exportPath);
    final (efs: imported, report: _) = await Efs.importDatabase(
      exportPath,
      '${dir.path}/cow-imported.db',
    );
    addTearDown(imported.close);
    final bytes = await admin(imported).fs.readFile('/big.bin');
    expect(bytes.sublist(0, 4), utf8.encode('HEAD'));
    expect(bytes.sublist(4), content.sublist(4));
  });

  test('tampered or missing base refuses to open', () async {
    final info = await seedSource(utf8.encode('base-bytes'));
    final fork = await checkoutFork(info.id, 'fork1');
    await fork.close();

    final snapFile = File('$repoPath/snapshots/${info.id}.db');
    final original = snapFile.readAsBytesSync();
    final tampered = Uint8List.fromList(original);
    tampered[tampered.length ~/ 2] ^= 0xFF;
    snapFile.writeAsBytesSync(tampered);
    await expectLater(
      Efs.openWorkspace(repoPath, 'fork1'),
      throwsA(
        isA<EfsException>().having(
          (e) => e.code,
          'code',
          EfsErrorCode.corrupt,
        ),
      ),
    );

    snapFile.writeAsBytesSync(original);
    snapFile.deleteSync();
    await expectLater(
      Efs.openWorkspace(repoPath, 'fork1'),
      throwsA(
        isA<EfsException>().having(
          (e) => e.code,
          'code',
          EfsErrorCode.corrupt,
        ),
      ),
    );
  });

  test('bare open of a branch generation resolves the sibling base', () async {
    final info = await seedSource(utf8.encode('sibling-base'));
    final fork = await checkoutFork(info.id, 'fork1');
    await fork.close();
    final gen = generationFile();
    final bare = await Efs.open(gen);
    addTearDown(bare.close);
    expect(
      utf8.decode(await admin(bare).fs.readFile('/big.bin')),
      'sibling-base',
    );
  });
}
