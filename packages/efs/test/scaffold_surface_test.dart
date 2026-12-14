// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

import 'package:efs/efs.dart';
import 'package:test/test.dart';

/// Pins the phase-gating contract: not-yet-landed engines (snapshots)
/// say so explicitly instead of half-working. As each phase lands, its
/// tests replace the corresponding expectation here. The FS engine
/// landed in Phases 3-4 (`fs_test.dart`); KV, batches, and watch landed
/// in Phase 5 (`kv_test.dart`, `batch_test.dart`, `watch_test.dart`);
/// audit landed in Phase 6 (`audit_test.dart`).
void main() {
  late Efs efs;
  late Workspace workspace;

  setUp(() async {
    efs = await Efs.open(':memory:', const OpenOptions(create: true));
    workspace = efs.workspace(
      WorkspaceGrant(
        workspaceId: efs.info.workspaceId,
        capabilities: {
          Capability.read,
          Capability.mutate,
          Capability.audit,
          Capability.snapshot,
        },
      ),
    );
  });

  tearDown(() async => efs.close());

  test('workspace identity comes from efs_space', () {
    expect(workspace.workspaceId, efs.info.workspaceId);
    expect(workspace.epoch, efs.info.epoch);
    expect(workspace.revision, 0);
  });

  test('grant for another workspace is permissionDenied', () {
    expect(
      () => efs.workspace(
        WorkspaceGrant(
          workspaceId: 'someone-else',
          capabilities: {Capability.read},
        ),
      ),
      throwsA(
        isA<EfsException>().having(
          (e) => e.code,
          'code',
          EfsErrorCode.permissionDenied,
        ),
      ),
    );
  });

  test('admin capability implies others', () {
    final grant = WorkspaceGrant(
      workspaceId: 'w',
      capabilities: {Capability.admin},
    );
    for (final capability in Capability.values) {
      expect(grant.can(capability), isTrue, reason: capability.name);
    }
  });

  test('fs surface is implemented (Phases 3-4)', () async {
    final root = await workspace.fs.stat('/');
    expect(root.type, FileType.directory);
    expect(root.ino, 1);
    expect(await workspace.fs.exists('/'), isTrue);
    expect(await workspace.fs.exists('/missing'), isFalse);
    await expectLater(
      workspace.fs.readFile('/missing'),
      throwsA(
        isA<EfsException>().having(
          (e) => e.code,
          'code',
          EfsErrorCode.notFound,
        ),
      ),
    );
  });

  test('kv surface is implemented (Phase 5)', () async {
    expect(await workspace.kv.get('k'), isNull);
    final entry = await workspace.kv.set('k', 1);
    expect(entry.value, 1);
    expect((await workspace.kv.get('k'))!.value, 1);
    expect(workspace.kv.name, 'default');
    expect(workspace.namespace('extra').name, 'extra');
    expect(workspace.revision, 1, reason: 'live revision after set');
  });

  test('audit surface is implemented (Phase 6)', () async {
    final runId = await workspace.audit.beginRun(
      agentId: 'a',
      sessionId: 's',
    );
    final callId = await workspace.audit.beginCall(runId, name: 'tool.echo');
    await workspace.audit.finishCall(
      callId,
      status: AuditStatus.succeeded,
      result: {'ok': true},
    );
    await workspace.audit.endRun(runId, status: AuditStatus.succeeded);
    final page = await workspace.audit.timeline();
    expect(page.entries.map((e) => e.kind), [
      TimelineKind.runStarted,
      TimelineKind.callStarted,
      TimelineKind.callEnded,
      TimelineKind.runEnded,
    ]);
    expect(page.highWaterSeq, 4);
    // Audit lifecycle writes do not bump the FS/KV revision (ADR-0002).
    expect(workspace.revision, 0);
  });

  test(
    'managed snapshot surface requires a repository (bare: snapshot_test)',
    () async {
      // This workspace is bare-mode (:memory:), so catalog operations
      // are unsupported; managed behavior is in repository_test.dart.
      final unsupported = throwsA(
        isA<EfsException>().having(
          (e) => e.code,
          'code',
          EfsErrorCode.unsupported,
        ),
      );
      await expectLater(workspace.snapshots.create('s1'), unsupported);
      await expectLater(workspace.snapshots.list(), unsupported);
    },
  );

  test('commit and watch are implemented (Phase 5)', () async {
    final result = await workspace.commit(
      const WriteBatch(commands: [KvSetCommand('k', 1)]),
    );
    expect(result.revision, 1);
    final events = await workspace
        .watch(EventCursor(epoch: workspace.epoch, seq: 0))
        .take(1)
        .toList();
    expect(events.single.kind, 'kv.set');
    // Foreign-epoch cursors fail with resyncRequired, not unsupported.
    await expectLater(
      workspace.watch(const EventCursor(epoch: 'e', seq: 0)).toList(),
      throwsA(
        isA<EfsException>().having(
          (e) => e.code,
          'code',
          EfsErrorCode.resyncRequired,
        ),
      ),
    );
  });

  test('missing repository catalog is notFound', () async {
    await expectLater(
      Efs.openWorkspace('/nonexistent-efs-repo-xyzzy', 'w1'),
      throwsA(
        isA<EfsException>().having(
          (e) => e.code,
          'code',
          EfsErrorCode.notFound,
        ),
      ),
    );
  });

  test('exception toString never includes the cause (no SQL/host detail)', () {
    const error = EfsException(
      EfsErrorCode.ioError,
      'sanitized message',
      cause: 'SELECT * FROM secret',
    );
    expect(error.toString(), 'EfsException(ioError): sanitized message');
    expect(error.toString(), isNot(contains('SELECT')));
  });
}
