// Copyright 2026 the everestz

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:efs/efs.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

Uint8List bytesOf(String s) => Uint8List.fromList(utf8.encode(s));
String textOf(Uint8List b) => utf8.decode(b);

Workspace grantWorkspace(
  Efs efs, {
  Set<Capability> capabilities = const {Capability.admin},
}) => efs.workspace(
  WorkspaceGrant(
    workspaceId: efs.info.workspaceId,
    capabilities: capabilities,
  ),
);

Matcher codeIs(EfsErrorCode code) => throwsA(
  isA<EfsException>().having((e) => e.code, 'code', code),
);

void main() {
  late Efs efs;
  late Workspace ws;

  setUp(() async {
    efs = await Efs.open(':memory:', const OpenOptions(create: true));
    ws = grantWorkspace(efs);
  });

  tearDown(() => efs.close());

  test(
    'FS+KV+audit batch is atomic: last-command failure rolls back all',
    () async {
      final runId = await ws.audit.beginRun(agentId: 'a', sessionId: 's');
      final callId = await ws.audit.beginCall(runId, name: 'tool.work');
      await ws.kv.set('seed', 0);
      final revisionBefore = ws.revision;

      await expectLater(
        ws.commit(
          WriteBatch(
            commands: [
              FsWriteFileCommand('/a.txt', bytesOf('hello')),
              KvSetCommand('k', 1, callId: callId),
              AuditFinishCallCommand(
                callId,
                status: AuditStatus.succeeded,
                result: {'ok': true},
              ),
              // Fails last: the whole batch must disappear.
              const FsRenameCommand('/missing', '/x'),
            ],
          ),
        ),
        codeIs(EfsErrorCode.notFound),
      );

      expect(await ws.fs.exists('/a.txt'), isFalse);
      expect(await ws.kv.get('k'), isNull);
      expect(ws.revision, revisionBefore);
      final page = await ws.audit.timeline();
      expect(
        page.entries.map((e) => e.kind),
        [TimelineKind.runStarted, TimelineKind.callStarted],
        reason: 'no terminal leaked from the rolled-back batch',
      );
      final events = await ws
          .watch(EventCursor(epoch: ws.epoch, seq: 0))
          .take(1)
          .toList();
      expect(events.single.kind, 'kv.set', reason: 'only the seed committed');

      // The same batch without the failing command commits atomically.
      final result = await ws.commit(
        WriteBatch(
          commands: [
            FsWriteFileCommand('/a.txt', bytesOf('hello'), callId: callId),
            KvSetCommand('k', 1, callId: callId),
            AuditFinishCallCommand(
              callId,
              status: AuditStatus.succeeded,
              result: {'ok': true},
            ),
          ],
        ),
      );
      expect(result.revision, revisionBefore + 1, reason: 'one bump');
      expect(textOf(await ws.fs.readFile('/a.txt')), 'hello');
      expect((await ws.kv.get('k'))!.value, 1);
      final timeline = await ws.audit.timeline();
      expect(
        timeline.entries.map((e) => e.kind),
        [
          TimelineKind.runStarted,
          TimelineKind.callStarted,
          TimelineKind.callEnded,
        ],
      );

      final feed = await ws
          .watch(EventCursor(epoch: ws.epoch, seq: 0))
          .take(3)
          .toList();
      expect(feed.map((e) => e.kind), ['kv.set', 'fs.write', 'kv.set']);
      expect(feed[1].callId, callId);
      expect(feed[2].callId, callId);
      expect(feed[0].callId, isNull);
    },
  );

  test('efs_audit_change rows summarize attributed events per call', () async {
    final dir = Directory.systemTemp.createTempSync('efs_batch_audit_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final dbPath = p.join(dir.path, 'work.db');
    final fileEfs = await Efs.open(dbPath, const OpenOptions(create: true));
    addTearDown(fileEfs.close);
    final fws = grantWorkspace(fileEfs);
    final runId = await fws.audit.beginRun(agentId: 'a', sessionId: 's');
    final callId = await fws.audit.beginCall(runId, name: 'tool');

    await fws.commit(
      WriteBatch(
        commands: [
          FsWriteFileCommand('/a.txt', bytesOf('x'), callId: callId),
          KvSetCommand('k', 1, callId: callId),
          AuditFinishCallCommand(
            callId,
            status: AuditStatus.succeeded,
            result: {'done': true},
          ),
        ],
      ),
    );

    final raw = sqlite3.open(dbPath);
    addTearDown(raw.close);
    final changes = raw.select(
      'SELECT ordinal, detail_json FROM efs_audit_change '
      'WHERE call_id = ? ORDER BY ordinal',
      [callId],
    );
    expect(changes, hasLength(2));
    expect(changes.map((r) => r['ordinal']), [0, 1]);
    final details = [
      for (final row in changes)
        jsonDecode(row['detail_json'] as String) as Map<String, dynamic>,
    ];
    expect(details[0], {
      'domain': 'fs',
      'kind': 'fs.write',
      'subject': '/a.txt',
      'ino': isA<int>(),
    });
    expect(details[1], {'domain': 'kv', 'kind': 'kv.set', 'subject': 'k'});

    final tools = raw.select('SELECT result FROM tool_calls');
    expect(tools, hasLength(1));
    expect(jsonDecode(tools.first['result'] as String), {'done': true});
  });

  test('FS commands apply in order in one transaction', () async {
    final result = await ws.commit(
      WriteBatch(
        commands: [
          const FsMkdirCommand('/d'),
          FsWriteFileCommand('/d/a', bytesOf('A')),
          const FsCopyCommand('/d/a', '/d/b'),
          const FsRenameCommand('/d/b', '/d/c'),
          const FsLinkCommand('/d/a', '/d/hard'),
          const FsSymlinkCommand('/d/a', '/d/sym'),
          const FsSetMetadataCommand(
            '/d/c',
            MetadataUpdate(mode: 384), // 0o600
          ),
          const FsRemoveCommand('/d/hard'),
        ],
      ),
    );
    expect(result.revision, 1, reason: 'one bump for the whole batch');
    expect(textOf(await ws.fs.readFile('/d/c')), 'A');
    expect(await ws.fs.exists('/d/hard'), isFalse);
    expect((await ws.fs.lstat('/d/sym')).type, FileType.symlink);
    expect(
      (await ws.fs.stat('/d/c')).mode & 511, // 0o777 mask
      384, // 0o600
    );
    expect(await ws.fs.readFile('/d/sym'), await ws.fs.readFile('/d/a'));

    final events = await ws
        .watch(EventCursor(epoch: ws.epoch, seq: 0))
        .take(8)
        .toList();
    expect(events.map((e) => e.kind), [
      'fs.mkdir',
      'fs.write',
      'fs.copy',
      'fs.rename',
      'fs.link',
      'fs.symlink',
      'fs.metadata',
      'fs.remove',
    ]);
    expect(events.map((e) => e.txId).toSet(), {result.txId});
  });

  test('mid-batch FS failure rolls back earlier FS writes', () async {
    await ws.fs.mkdir('/existing');
    await expectLater(
      ws.commit(
        WriteBatch(
          commands: [
            FsWriteFileCommand('/x', bytesOf('data')),
            const FsMkdirCommand('/existing'),
          ],
        ),
      ),
      codeIs(EfsErrorCode.alreadyExists),
    );
    expect(await ws.fs.exists('/x'), isFalse);
    expect(ws.revision, 1, reason: 'only the standalone mkdir committed');
  });

  test('audit begin/call/finish + attributed work in one batch', () async {
    final result = await ws.commit(
      WriteBatch(
        commands: [
          const AuditBeginRunCommand(id: 'run-1', agentId: 'a', sessionId: 's'),
          const AuditBeginCallCommand(
            'run-1',
            id: 'call-1',
            name: 'tool',
            parameters: {'token': 'CANARY-batch'},
          ),
          FsWriteFileCommand('/attr', bytesOf('v'), callId: 'call-1'),
          const KvSetCommand('k', 1, callId: 'call-1'),
          const AuditFinishCallCommand(
            'call-1',
            status: AuditStatus.succeeded,
            result: {'ok': true},
          ),
          const AuditEndRunCommand('run-1', status: AuditStatus.succeeded),
        ],
      ),
    );
    expect(result.revision, 1);
    final page = await ws.audit.timeline();
    expect(page.entries.map((e) => e.kind), [
      TimelineKind.runStarted,
      TimelineKind.callStarted,
      TimelineKind.callEnded,
      TimelineKind.runEnded,
    ]);
    final exported = await ws.audit.export().toList();
    expect(exported.join('\n'), isNot(contains('CANARY-batch')));
  });

  test('unknown attribution call fails the whole batch', () async {
    await expectLater(
      ws.commit(
        WriteBatch(
          commands: [
            const KvSetCommand('before', 1),
            FsWriteFileCommand('/y', bytesOf('y'), callId: 'no-such-call'),
          ],
        ),
      ),
      codeIs(EfsErrorCode.notFound),
    );
    expect(await ws.kv.get('before'), isNull);
    expect(await ws.fs.exists('/y'), isFalse);
    expect(ws.revision, 0);
  });

  group('capabilities + receipts', () {
    test('audit-only batch needs audit capability, not mutate', () async {
      final runId = await ws.audit.beginRun(agentId: 'a', sessionId: 's');
      final callId = await ws.audit.beginCall(runId, name: 'tool');
      final batch = WriteBatch(
        commands: [
          AuditFinishCallCommand(callId, status: AuditStatus.succeeded),
        ],
      );

      final mutator = grantWorkspace(
        efs,
        capabilities: {Capability.mutate, Capability.read},
      );
      await expectLater(
        mutator.commit(batch),
        codeIs(EfsErrorCode.permissionDenied),
      );

      final auditor = grantWorkspace(
        efs,
        capabilities: {Capability.audit, Capability.read},
      );
      final result = await auditor.commit(batch);
      expect(result.revision, 0, reason: 'audit-only batch bumps nothing');
      expect(
        (await ws.audit.timeline(status: AuditStatus.succeeded)).entries,
        hasLength(1),
      );
    });

    test('FS bytes participate in the receipt fingerprint', () async {
      WriteBatch batch(String text) =>
          WriteBatch(commands: [FsWriteFileCommand('/f', bytesOf(text))]);
      final first = await ws.commit(batch('one'), requestId: 'fs-r1');
      final replay = await ws.commit(batch('one'), requestId: 'fs-r1');
      expect(replay.replayed, isTrue);
      expect(replay.txId, first.txId);
      await expectLater(
        ws.commit(batch('two'), requestId: 'fs-r1'),
        codeIs(EfsErrorCode.conflict),
      );
      expect(textOf(await ws.fs.readFile('/f')), 'one');
    });
  });
}
