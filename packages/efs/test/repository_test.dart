// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

import 'dart:convert';
import 'dart:io';

import 'package:efs/efs.dart';
import 'package:test/test.dart';

/// Managed repositories + catalog snapshots (Phase 8b, plan §5.3/§9):
/// openWorkspace resolution/creation, snapshot create/list/restore
/// with generation head-flip, checkout forks, restore fencing.
void main() {
  late Directory dir;
  late String repoPath;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('efs_repo_test_');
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

  Future<Efs> openManaged(
    String name, {
    bool create = true,
    bool readOnly = false,
  }) => Efs.openWorkspace(
    repoPath,
    name,
    OpenOptions(create: create, readOnly: readOnly),
  );

  test('openWorkspace creates, then resolves by name and by id', () async {
    final created = await openManaged('alpha');
    final wsId = created.info.workspaceId;
    final ws = admin(created);
    await ws.fs.writeFile('/note.txt', utf8.encode('alpha'));
    await created.close();

    // By name.
    final byName = await openManaged('alpha', create: false);
    addTearDown(byName.close);
    expect(byName.info.workspaceId, wsId);
    expect(
      utf8.decode(await admin(byName).fs.readFile('/note.txt')),
      'alpha',
    );

    // Missing workspace without create is notFound.
    await expectLater(
      openManaged('missing', create: false),
      throwsA(
        isA<EfsException>().having(
          (e) => e.code,
          'code',
          EfsErrorCode.notFound,
        ),
      ),
    );

    await byName.close();

    // By catalog id (== efs_space workspace_id).
    final byId = await Efs.openWorkspace(repoPath, wsId);
    addTearDown(byId.close);
    expect(byId.info.workspaceId, wsId);
    expect(byId.repository, isNotNull);
  });

  test('catalog snapshot create/list/restore rolls back in place', () async {
    final efs = await openManaged('alpha');
    addTearDown(efs.close);
    final ws = admin(efs);
    await ws.fs.writeFile('/a.txt', utf8.encode('v1'));
    await ws.kv.set('k', 'v1');
    final run = await ws.audit.beginRun(agentId: 'a', sessionId: 's');
    final call = await ws.audit.beginCall(run, name: 'call.one');
    await ws.audit.finishCall(
      call,
      status: AuditStatus.succeeded,
      result: 'one',
    );
    await ws.audit.endRun(run, status: AuditStatus.succeeded);

    final info = await ws.snapshots.create('s1');
    expect(info.name, 's1');
    expect(info.digest, hasLength(64));
    expect(info.sourceRevision, ws.revision);
    expect((await ws.snapshots.list()).single.id, info.id);

    // Post-snapshot world.
    await ws.fs.writeFile('/a.txt', utf8.encode('v2'));
    await ws.fs.writeFile('/b.txt', utf8.encode('b'));
    await ws.kv.set('k', 'v2');
    final epochBefore = ws.epoch;

    await ws.snapshots.restore(info.id);
    // The same Efs handle swapped generations; fresh Workspace
    // objects see the restored state. Audit history is preserved.
    final restored = admin(efs);
    expect(restored.epoch, isNot(epochBefore));
    expect(utf8.decode(await restored.fs.readFile('/a.txt')), 'v1');
    expect(await restored.fs.exists('/b.txt'), isFalse);
    expect((await restored.kv.get('k'))!.value, 'v1');
    final names = [
      for (final e in (await restored.audit.timeline(limit: 100)).entries)
        e.name,
    ];
    expect(names, contains('call.one'));
    final doctor = await restored.doctor();
    expect(doctor.ok, isTrue, reason: '${doctor.findings}');

    // The pre-restore Workspace object is stale (old engine closed).
    await expectLater(
      ws.fs.stat('/a.txt'),
      throwsA(
        isA<EfsException>().having(
          (e) => e.code,
          'code',
          EfsErrorCode.staleHandle,
        ),
      ),
    );

    // Reopen resolves the new head generation.
    await efs.close();
    final reopened = await openManaged('alpha', create: false);
    addTearDown(reopened.close);
    expect(
      utf8.decode(await admin(reopened).fs.readFile('/a.txt')),
      'v1',
    );
  });

  test('duplicate snapshot names are refused', () async {
    final efs = await openManaged('alpha');
    addTearDown(efs.close);
    final ws = admin(efs);
    await ws.snapshots.create('s1');
    await expectLater(
      ws.snapshots.create('s1'),
      throwsA(
        isA<EfsException>().having(
          (e) => e.code,
          'code',
          EfsErrorCode.alreadyExists,
        ),
      ),
    );
    await expectLater(
      ws.snapshots.restore('nope'),
      throwsA(
        isA<EfsException>().having(
          (e) => e.code,
          'code',
          EfsErrorCode.notFound,
        ),
      ),
    );
  });

  test('restore is fenced by open handles and pending runs', () async {
    final efs = await openManaged('alpha');
    addTearDown(efs.close);
    final ws = admin(efs);
    await ws.fs.writeFile('/a.txt', utf8.encode('v1'));
    final info = await ws.snapshots.create('s1');

    final handle = await ws.fs.openFile('/a.txt');
    await expectLater(
      ws.snapshots.restore(info.id),
      throwsA(
        isA<EfsException>().having(
          (e) => e.code,
          'code',
          EfsErrorCode.busy,
        ),
      ),
    );
    await handle.close();

    final run = await ws.audit.beginRun(agentId: 'a', sessionId: 's');
    await expectLater(
      ws.snapshots.restore(info.id),
      throwsA(
        isA<EfsException>().having(
          (e) => e.code,
          'code',
          EfsErrorCode.busy,
        ),
      ),
    );
    await ws.audit.endRun(run, status: AuditStatus.succeeded);
    await ws.snapshots.restore(info.id); // settled now: succeeds
    expect(admin(efs).epoch, isNot(ws.epoch));
  });

  test('openView is an exact read-only historical view', () async {
    final efs = await openManaged('alpha');
    addTearDown(efs.close);
    final ws = admin(efs);
    await ws.fs.writeFile('/a.txt', utf8.encode('v1'));
    final info = await ws.snapshots.create('s1');
    await ws.fs.writeFile('/a.txt', utf8.encode('v2'));

    final view = await ws.snapshots.openView(info.name);
    addTearDown(() => view.close());
    expect(utf8.decode(await view.fs.readFile('/a.txt')), 'v1');
    await expectLater(
      view.fs.writeFile('/a.txt', utf8.encode('x')),
      throwsA(
        isA<EfsException>().having(
          (e) => e.code,
          'code',
          EfsErrorCode.readOnly,
        ),
      ),
    );
  });

  test('checkout forks an independent workspace at the snapshot', () async {
    final efs = await openManaged('alpha');
    addTearDown(efs.close);
    final ws = admin(efs);
    await ws.fs.writeFile('/a.txt', utf8.encode('v1'));
    final run = await ws.audit.beginRun(agentId: 'a', sessionId: 's');
    final pending = await ws.audit.beginCall(run, name: 'call.pending');
    expect(pending, isNotEmpty);
    final info = await ws.snapshots.create('s1');
    await ws.fs.writeFile('/a.txt', utf8.encode('v2'));

    final forkWs = await ws.snapshots.checkout(
      info.id,
      workspaceName: 'beta',
    );
    addTearDown(() => forkWs.close());
    expect(forkWs.workspaceId, isNot(ws.workspaceId));
    expect(utf8.decode(await forkWs.fs.readFile('/a.txt')), 'v1');
    // Captured pending work was recorded interrupted in the fork on
    // open (ownership recovery), never silently dropped.
    final page = await forkWs.audit.timeline(limit: 100);
    expect(
      page.entries.any(
        (e) => e.name == 'call.pending' && e.status == AuditStatus.interrupted,
      ),
      isTrue,
      reason: '${page.entries.map((e) => (e.name, e.status)).toList()}',
    );

    // Forks diverge independently; source is untouched.
    await forkWs.fs.writeFile('/a.txt', utf8.encode('fork'));
    expect(utf8.decode(await ws.fs.readFile('/a.txt')), 'v2');

    // Name collision refused.
    await expectLater(
      ws.snapshots.checkout(info.id, workspaceName: 'beta'),
      throwsA(
        isA<EfsException>().having(
          (e) => e.code,
          'code',
          EfsErrorCode.alreadyExists,
        ),
      ),
    );

    await forkWs.close();

    // The fork reopens by name in the repository.
    final reopened = await openManaged('beta', create: false);
    addTearDown(reopened.close);
    expect(
      utf8.decode(await admin(reopened).fs.readFile('/a.txt')),
      'fork',
    );
  });

  test('diff reports added/removed/modified (content, metadata, KV)', () async {
    final efs = await openManaged('alpha');
    addTearDown(efs.close);
    final ws = admin(efs);
    await ws.fs.writeFile('/keep.txt', utf8.encode('same'));
    await ws.fs.writeFile('/content.txt', utf8.encode('before'));
    await ws.fs.writeFile('/meta.txt', utf8.encode('meta'));
    await ws.fs.writeFile('/gone.txt', utf8.encode('gone'));
    await ws.kv.set('stable', 1);
    await ws.kv.set('changed', 'old');
    final info = await ws.snapshots.create('s1');

    await ws.fs.writeFile('/content.txt', utf8.encode('after!'));
    await ws.fs.setMetadata(
      '/meta.txt',
      MetadataUpdate(mode: 384, modified: DateTime.utc(2020, 1, 1)), // 0o600
    );
    await ws.fs.remove('/gone.txt');
    await ws.fs.writeFile('/new.txt', utf8.encode('new'));
    await ws.kv.set('changed', 'new');
    await ws.kv.set('added', true);

    final diff = await ws.snapshots.diff(info.id);
    expect(diff.from.kind, 'snapshot');
    expect(diff.from.reference, info.id);
    expect(diff.to.kind, 'current');
    final byPath = {for (final e in diff.entries) e.path: e};
    expect(byPath.keys, isNot(contains('/keep.txt')));
    expect(byPath.keys, isNot(contains('kv:stable')));

    expect(byPath['/content.txt']!.change, DiffChange.modified);
    expect(byPath['/content.txt']!.contentChanged, isTrue);
    expect(byPath['/meta.txt']!.change, DiffChange.modified);
    expect(byPath['/meta.txt']!.contentChanged, isFalse);
    expect(byPath['/meta.txt']!.metadataChanged, isTrue);
    expect(byPath['/gone.txt']!.change, DiffChange.removed);
    expect(byPath['/new.txt']!.change, DiffChange.added);
    expect(byPath['new.txt'], isNull);
    expect(byPath['kv:changed']!.contentChanged, isTrue);
    expect(byPath['kv:added']!.change, DiffChange.added);
  });

  test(
    'gc retires old generations and candidate files, keeps pinned',
    () async {
      final efs = await openManaged('alpha');
      addTearDown(efs.close);
      final ws = admin(efs);
      await ws.fs.writeFile('/a.txt', utf8.encode('v1'));
      final info = await ws.snapshots.create('s1');
      await ws.fs.writeFile('/a.txt', utf8.encode('v2'));
      await ws.snapshots.restore(info.id);
      final current = admin(efs);

      // Unpublished candidates from a crashed/interrupted publish.
      final orphanGen = File('$repoPath/generations/deadbeef.db')
        ..writeAsStringSync('junk');
      final orphanSnap = File('$repoPath/snapshots/cafe.db.partial-1234')
        ..writeAsStringSync('junk');

      final dry = await current.snapshots.gc(dryRun: true);
      expect(dry.dryRun, isTrue);
      expect(dry.generationsRetired, 1);
      expect(dry.candidateFilesDeleted, 2);
      expect(dry.pinnedSnapshotsKept, 1);
      expect(dry.bytesReclaimed, greaterThan(0));
      expect(orphanGen.existsSync(), isTrue, reason: 'dry run deletes nothing');

      final applied = await current.snapshots.gc();
      expect(applied.dryRun, isFalse);
      expect(applied.generationsRetired, 1);
      expect(orphanGen.existsSync(), isFalse);
      expect(orphanSnap.existsSync(), isFalse);
      // Head generation and the pinned snapshot survive; workspace works.
      expect((await current.snapshots.list()).single.id, info.id);
      expect(utf8.decode(await current.fs.readFile('/a.txt')), 'v1');
      final again = await current.snapshots.gc();
      expect(again.generationsRetired, 0);
      expect(again.candidateFilesDeleted, 0);
    },
  );

  test('diff/gc on a bare handle are unsupported', () async {
    final barePath = '${dir.path}/bare.db';
    final bare = await Efs.open(barePath, const OpenOptions(create: true));
    addTearDown(bare.close);
    final ws = admin(bare);
    for (final call in [
      () => ws.snapshots.diff('anything'),
      () => ws.snapshots.gc(),
    ]) {
      await expectLater(
        call(),
        throwsA(
          isA<EfsException>().having(
            (e) => e.code,
            'code',
            EfsErrorCode.unsupported,
          ),
        ),
      );
    }
  });

  test('writable managed opens are fenced per generation', () async {
    final first = await openManaged('alpha');
    addTearDown(first.close);
    await expectLater(
      openManaged('alpha', create: false),
      throwsA(
        isA<EfsException>().having(
          (e) => e.code,
          'code',
          EfsErrorCode.busy,
        ),
      ),
    );
  });
}
