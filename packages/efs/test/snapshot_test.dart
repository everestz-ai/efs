// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:efs/efs.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

/// Bare-mode snapshots (Phase 8a, plan §9): pinned-boundary capture,
/// sealing, restore-to-new-file with preserved audit history.
void main() {
  late Directory dir;
  late String dbPath;
  late String snapPath;
  late String restoredPath;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('efs_snapshot_test_');
    dbPath = '${dir.path}/work.db';
    snapPath = '${dir.path}/snap.db';
    restoredPath = '${dir.path}/restored.db';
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

  /// Seeds v1 content + one finished audit call; returns its ids.
  Future<({String runId, String callId})> seedV1(Workspace ws) async {
    await ws.fs.writeFile('/a.txt', utf8.encode('v1'));
    await ws.kv.set('k', 'v1');
    final runId = await ws.audit.beginRun(agentId: 'agent', sessionId: 's');
    final callId = await ws.audit.beginCall(runId, name: 'call.one');
    await ws.audit.finishCall(
      callId,
      status: AuditStatus.succeeded,
      result: 'one',
    );
    return (runId: runId, callId: callId);
  }

  List<String> partialLeftovers() => dir
      .listSync()
      .map((e) => e.path)
      .where((path) => path.contains('.partial-'))
      .toList();

  test(
    'capture pins a boundary; artifact is an exact historical view',
    () async {
      final efs = await Efs.open(dbPath, const OpenOptions(create: true));
      addTearDown(efs.close);
      final ws = admin(efs);
      await seedV1(ws);
      final revisionAtPin = ws.revision;
      final artifact = await ws.snapshots.createToFile(snapPath);
      expect(artifact.sourceRevision, revisionAtPin);
      expect(artifact.digest, hasLength(64));
      expect(artifact.byteSize, File(snapPath).lengthSync());
      expect(partialLeftovers(), isEmpty);

      // Post-capture mutations must not leak into the artifact.
      await ws.fs.writeFile('/a.txt', utf8.encode('v2'));
      await ws.kv.set('k', 'v2');
      final run2Call = await ws.audit.beginCall(
        (await ws.audit.timeline()).entries
            .firstWhere((e) => e.kind == TimelineKind.runStarted)
            .id,
        name: 'call.two',
      );
      await ws.audit.finishCall(
        run2Call,
        status: AuditStatus.failed,
        error: 'boom',
      );

      final view = await Efs.open(snapPath, const OpenOptions(readOnly: true));
      addTearDown(view.close);
      final viewWs = admin(view);
      expect(
        utf8.decode(await viewWs.fs.readFile('/a.txt')),
        'v1',
      );
      expect((await viewWs.kv.get('k'))!.value, 'v1');
      final names = [
        for (final entry in (await viewWs.audit.timeline(limit: 100)).entries)
          entry.name,
      ];
      expect(names, contains('call.one'));
      expect(names, isNot(contains('call.two')));
    },
  );

  test('writes landing after the pin are excluded (interleaved)', () async {
    final efs = await Efs.open(dbPath, const OpenOptions(create: true));
    addTearDown(efs.close);
    final ws = admin(efs);
    await seedV1(ws);

    final capturing = ws.snapshots.createToFile(snapPath);
    // The pin is established synchronously at call time; these
    // commits land afterwards and must stay out of the artifact.
    await ws.fs.writeFile('/late.txt', utf8.encode('late'));
    await ws.fs.writeFile('/a.txt', utf8.encode('v2'));
    final artifact = await capturing;
    expect(artifact.sourceRevision, greaterThan(0));

    final view = await Efs.open(snapPath, const OpenOptions(readOnly: true));
    addTearDown(view.close);
    final viewWs = admin(view);
    expect(await viewWs.fs.exists('/late.txt'), isFalse);
    expect(utf8.decode(await viewWs.fs.readFile('/a.txt')), 'v1');
  });

  test('capture refuses existing destinations and the live file', () async {
    final efs = await Efs.open(dbPath, const OpenOptions(create: true));
    addTearDown(efs.close);
    final ws = admin(efs);
    await seedV1(ws);
    await ws.snapshots.createToFile(snapPath);

    await expectLater(
      ws.snapshots.createToFile(snapPath),
      throwsA(
        isA<EfsException>().having(
          (e) => e.code,
          'code',
          EfsErrorCode.alreadyExists,
        ),
      ),
    );
    await expectLater(
      ws.snapshots.createToFile(dbPath),
      throwsA(
        isA<EfsException>().having(
          (e) => e.code,
          'code',
          EfsErrorCode.invalidPath,
        ),
      ),
    );
    expect(partialLeftovers(), isEmpty);
  });

  test('in-flight staged replace is sealed out of the artifact', () async {
    final efs = await Efs.open(dbPath, const OpenOptions(create: true));
    addTearDown(efs.close);
    final ws = admin(efs);
    await seedV1(ws);

    final controller = StreamController<Uint8List>();
    final replacing = ws.fs.replaceFileStream('/a.txt', controller.stream);
    controller.add(utf8.encode('partial-'));
    await Future<void>.delayed(Duration.zero);
    final artifact = await ws.snapshots.createToFile(snapPath);
    expect(artifact.byteSize, greaterThan(0));

    controller.add(utf8.encode('done'));
    await controller.close();
    await replacing;
    expect(utf8.decode(await ws.fs.readFile('/a.txt')), 'partial-done');

    final view = await Efs.open(snapPath, const OpenOptions(readOnly: true));
    addTearDown(view.close);
    final viewWs = admin(view);
    expect(utf8.decode(await viewWs.fs.readFile('/a.txt')), 'v1');
    final report = await viewWs.doctor();
    expect(report.ok, isTrue, reason: '${report.findings}');
  });

  test('restoreToFile: FS/KV roll back, audit history is preserved', () async {
    final efs = await Efs.open(dbPath, const OpenOptions(create: true));
    addTearDown(efs.close);
    final ws = admin(efs);
    final seeded = await seedV1(ws);
    final originalEpoch = ws.epoch;
    await ws.snapshots.createToFile(snapPath);

    // Post-snapshot world: new content + a second finished call.
    await ws.fs.writeFile('/a.txt', utf8.encode('v2'));
    await ws.fs.writeFile('/b.txt', utf8.encode('b'));
    await ws.kv.set('k', 'v2');
    final call2 = await ws.audit.beginCall(seeded.runId, name: 'call.two');
    await ws.audit.finishCall(
      call2,
      status: AuditStatus.succeeded,
      result: 'two',
    );
    final highWater = (await ws.audit.timeline(limit: 1)).highWaterSeq;

    final restored = await ws.snapshots.restoreToFile(snapPath, restoredPath);
    expect(restored.sourceEpoch, isNot(originalEpoch));
    expect(restored.auditSeq, highWater);
    expect(restored.digest, hasLength(64));

    final restoredEfs = await Efs.open(restoredPath);
    addTearDown(restoredEfs.close);
    final restoredWs = admin(restoredEfs);
    expect(restoredWs.epoch, restored.sourceEpoch);
    expect(utf8.decode(await restoredWs.fs.readFile('/a.txt')), 'v1');
    expect(await restoredWs.fs.exists('/b.txt'), isFalse);
    expect((await restoredWs.kv.get('k'))!.value, 'v1');
    final names = [
      for (final entry in (await restoredWs.audit.timeline(limit: 100)).entries)
        entry.name,
    ];
    expect(names, containsAll(['call.one', 'call.two']));
    // Portable projection survived the copy intact.
    final doctor = await restoredWs.doctor();
    expect(doctor.ok, isTrue, reason: '${doctor.findings}');

    // The live workspace is untouched by the restore.
    expect(utf8.decode(await ws.fs.readFile('/a.txt')), 'v2');

    // Exactly one restore event, subject is the artifact digest.
    await restoredEfs.close();
    final raw = sqlite3.open(restoredPath);
    addTearDown(raw.close);
    final rows = raw.select(
      "SELECT subject FROM efs_event WHERE kind = 'workspace.restore'",
    );
    expect(rows, hasLength(1));
    expect(rows.single['subject'] as String, startsWith('sha256:'));
  });

  test('restore refuses bad inputs without creating a destination', () async {
    final efs = await Efs.open(dbPath, const OpenOptions(create: true));
    addTearDown(efs.close);
    final ws = admin(efs);
    await seedV1(ws);
    await ws.snapshots.createToFile(snapPath);
    File(restoredPath).writeAsStringSync('occupied');

    Future<void> expectCode(
      Future<Object?> Function() body,
      EfsErrorCode code,
    ) => expectLater(
      body(),
      throwsA(
        isA<EfsException>().having((e) => e.code, 'code', code),
      ),
    );

    await expectCode(
      () => ws.snapshots.restoreToFile(snapPath, restoredPath),
      EfsErrorCode.alreadyExists,
    );
    await expectCode(
      () => ws.snapshots.restoreToFile('${dir.path}/missing.db', restoredPath),
      EfsErrorCode.alreadyExists, // dest check fires first
    );
    File(restoredPath).deleteSync();
    await expectCode(
      () => ws.snapshots.restoreToFile('${dir.path}/missing.db', restoredPath),
      EfsErrorCode.notFound,
    );
    await expectCode(
      () => ws.snapshots.restoreToFile(dbPath, restoredPath),
      EfsErrorCode.invalidPath,
    );
    await expectCode(
      () => ws.snapshots.restoreToFile(snapPath, snapPath),
      EfsErrorCode.invalidPath,
    );
    expect(File(restoredPath).existsSync(), isFalse);
    expect(partialLeftovers(), isEmpty);
  });

  test('restore rejects artifacts of a different workspace', () async {
    final otherPath = '${dir.path}/other.db';
    final otherSnap = '${dir.path}/other-snap.db';
    final other = await Efs.open(otherPath, const OpenOptions(create: true));
    await seedV1(admin(other));
    await admin(other).snapshots.createToFile(otherSnap);
    await other.close();

    final efs = await Efs.open(dbPath, const OpenOptions(create: true));
    addTearDown(efs.close);
    final ws = admin(efs);
    await seedV1(ws);
    await expectLater(
      ws.snapshots.restoreToFile(otherSnap, restoredPath),
      throwsA(
        isA<EfsException>().having(
          (e) => e.code,
          'code',
          EfsErrorCode.unsupportedFormat,
        ),
      ),
    );
    expect(File(restoredPath).existsSync(), isFalse);
  });

  test('corrupted artifact is rejected on restore', () async {
    final efs = await Efs.open(dbPath, const OpenOptions(create: true));
    addTearDown(efs.close);
    final ws = admin(efs);
    await seedV1(ws);
    await ws.snapshots.createToFile(snapPath);

    final raw = sqlite3.open(snapPath);
    raw.execute('DELETE FROM fs_data WHERE chunk_index = 0');
    raw.close();

    await expectLater(
      ws.snapshots.restoreToFile(snapPath, restoredPath),
      throwsA(
        isA<EfsException>().having(
          (e) => e.code,
          'code',
          EfsErrorCode.corrupt,
        ),
      ),
    );
    expect(File(restoredPath).existsSync(), isFalse);
    expect(partialLeftovers(), isEmpty);
  });

  test(
    ':memory: capture is unsupported; snapshot capability required',
    () async {
      final memory = await Efs.open(
        ':memory:',
        const OpenOptions(create: true),
      );
      addTearDown(memory.close);
      final memoryWs = admin(memory);
      await expectLater(
        memoryWs.snapshots.createToFile(snapPath),
        throwsA(
          isA<EfsException>().having(
            (e) => e.code,
            'code',
            EfsErrorCode.unsupported,
          ),
        ),
      );

      final efs = await Efs.open(dbPath, const OpenOptions(create: true));
      addTearDown(efs.close);
      await seedV1(admin(efs));
      final noSnapshotCap = efs.workspace(
        WorkspaceGrant(
          workspaceId: efs.info.workspaceId,
          capabilities: {Capability.mutate, Capability.read},
        ),
      );
      await expectLater(
        noSnapshotCap.snapshots.createToFile(snapPath),
        throwsA(
          isA<EfsException>().having(
            (e) => e.code,
            'code',
            EfsErrorCode.permissionDenied,
          ),
        ),
      );
    },
  );

  test('managed catalog surface requires a repository handle', () async {
    final efs = await Efs.open(dbPath, const OpenOptions(create: true));
    addTearDown(efs.close);
    final ws = admin(efs);
    await expectLater(
      ws.snapshots.create('s1'),
      throwsA(
        isA<EfsException>()
            .having((e) => e.code, 'code', EfsErrorCode.unsupported)
            .having((e) => e.message, 'message', contains('repository')),
      ),
    );
  });
}
