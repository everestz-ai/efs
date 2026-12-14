// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

import 'dart:async';
import 'dart:io';

import 'package:efs/efs.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

Matcher busyError = throwsA(
  isA<EfsException>()
      .having((e) => e.code, 'code', EfsErrorCode.busy)
      .having((e) => e.message, 'message', contains('owned')),
);

Workspace adminWorkspace(Efs efs) => efs.workspace(
  WorkspaceGrant(
    workspaceId: efs.info.workspaceId,
    capabilities: {Capability.admin},
  ),
);

void main() {
  late Directory dir;
  late String dbPath;
  final children = <Process>{};

  setUp(() {
    dir = Directory.systemTemp.createTempSync('efs_owner_test_');
    dbPath = p.join(dir.path, 'work.db');
  });

  tearDown(() async {
    for (final child in children) {
      child.kill();
      await child.exitCode.timeout(
        const Duration(seconds: 10),
        onTimeout: () => -1,
      );
    }
    children.clear();
    if (dir.existsSync()) {
      // Windows: killed children release file handles asynchronously;
      // retry briefly instead of failing cleanup.
      for (var attempt = 0; attempt < 20; attempt++) {
        try {
          dir.deleteSync(recursive: true);
          break;
        } on FileSystemException {
          if (attempt == 19) rethrow;
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      }
    }
  });

  Future<Process> spawnChild(String mode, String readyPath) async {
    final script = File(
      p.join(Directory.current.path, 'test', 'fixtures', 'owner_child.dart'),
    );
    final process = await Process.start(Platform.resolvedExecutable, [
      script.absolute.path,
      mode,
      dbPath,
      readyPath,
    ]);
    children.add(process);
    process.stdout.listen((_) {});
    process.stderr.listen((_) {});
    unawaited(process.exitCode.then((_) => children.remove(process)));
    return process;
  }

  Future<void> waitReady(String readyPath) async {
    final deadline = DateTime.now().add(const Duration(seconds: 60));
    while (!File(readyPath).existsSync()) {
      if (DateTime.now().isAfter(deadline)) {
        fail('child did not become ready within 60s');
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  Future<void> killAndWait(Process process) async {
    process.kill();
    await process.exitCode.timeout(const Duration(seconds: 20));
  }

  /// Opens [dbPath] tolerating a brief `busy` while the OS finishes
  /// releasing a killed child's file handles (observed on Windows
  /// under full-suite parallel load). Fails if still fenced after 15s.
  Future<Efs> openWhenFree() async {
    final deadline = DateTime.now().add(const Duration(seconds: 15));
    while (true) {
      try {
        return await Efs.open(dbPath);
      } on EfsException catch (e) {
        if (e.code != EfsErrorCode.busy || DateTime.now().isAfter(deadline)) {
          rethrow;
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
  }

  test('second writable open fails busy; first owner unaffected', () async {
    final first = await Efs.open(dbPath, const OpenOptions(create: true));
    final ws = adminWorkspace(first);
    await ws.kv.set('k', 1);

    await expectLater(Efs.open(dbPath), busyError);
    await expectLater(
      Efs.open(dbPath, const OpenOptions(create: true)),
      busyError,
    );
    expect((await ws.kv.get('k'))!.value, 1, reason: 'owner still works');

    await first.close();
    final reopened = await openWhenFree();
    expect((await adminWorkspace(reopened).kv.get('k'))!.value, 1);
    await reopened.close();
  });

  test('path alias of the same file is fenced too', () async {
    final first = await Efs.open(dbPath, const OpenOptions(create: true));
    addTearDown(first.close);
    final alias = p.normalize(p.join(dir.path, 'sub', '..', 'work.db'));
    await expectLater(Efs.open(alias), busyError);
  });

  test('read-only open is exempt from fencing', () async {
    final first = await Efs.open(dbPath, const OpenOptions(create: true));
    await adminWorkspace(first).kv.set('k', 'v');

    final ro = await Efs.open(dbPath, const OpenOptions(readOnly: true));
    expect((await adminWorkspace(ro).kv.get('k'))!.value, 'v');
    await ro.close();

    // The control file belongs to the writer; read-only created none of
    // its own and the writer is still the owner.
    expect(File('$dbPath.owner').existsSync(), isTrue);
    await first.close();
  });

  test(
    'independent process holding ownership blocks writers until killed',
    () async {
      final ready = p.join(dir.path, 'ready-hold');
      final child = await spawnChild('hold', ready);
      await waitReady(ready);

      await expectLater(Efs.open(dbPath), busyError);

      await killAndWait(child);
      // OS-released lock: after abrupt death the next open owns the DB.
      final reopened = await openWhenFree();
      expect(reopened.info.workspaceId, isNotEmpty);
      await reopened.close();
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test('dead owner pending run/call interrupted on next open', () async {
    final ready = p.join(dir.path, 'ready-run');
    final child = await spawnChild('run', ready);
    await waitReady(ready);
    await killAndWait(child);

    // Fencing proves the child (former owner) is gone; its pending
    // audit records are interrupted by the new owner's recovery.
    final reopened = await openWhenFree();
    addTearDown(reopened.close);
    final page = await adminWorkspace(reopened).audit.timeline();
    expect(page.entries.map((e) => e.kind), [
      TimelineKind.runStarted,
      TimelineKind.callStarted,
      TimelineKind.callEnded,
      TimelineKind.runEnded,
    ]);
    expect(page.entries[2].status, AuditStatus.interrupted);
    expect(page.entries[3].status, AuditStatus.interrupted);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('mid-stage kill: next owner sweeps the dead stage', () async {
    final ready = p.join(dir.path, 'ready-stage');
    final child = await spawnChild('stage', ready);
    await waitReady(ready);

    final raw = sqlite3.open(dbPath);
    final stages = raw.select('SELECT stage_id, root_ino FROM efs_stage');
    expect(stages, hasLength(1), reason: 'stage persisted before kill');
    final stageIno = stages.first['root_ino'] as int;
    raw.close();

    await killAndWait(child);

    final reopened = await openWhenFree();
    final ws = adminWorkspace(reopened);
    expect(await ws.fs.exists('/keep'), isTrue);
    expect(
      await ws.fs.exists('/staged.txt'),
      isFalse,
      reason: 'unpublished stage must not appear',
    );
    await reopened.close();

    final raw2 = sqlite3.open(dbPath);
    addTearDown(raw2.close);
    expect(raw2.select('SELECT * FROM efs_stage'), isEmpty);
    expect(
      raw2.select('SELECT * FROM fs_inode WHERE ino = ?', [stageIno]),
      isEmpty,
      reason: 'staged inode reaped by the startup sweep',
    );
    expect(
      raw2.select('SELECT * FROM fs_data WHERE ino = ?', [stageIno]),
      isEmpty,
    );
  }, timeout: const Timeout(Duration(minutes: 2)));
}
