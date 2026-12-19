// Copyright 2026 the everestz

import 'dart:io';
import 'dart:typed_data';

import 'package:efs/efs.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

Future<Workspace> openWorkspace(
  Efs efs, {
  Set<Capability>? capabilities,
}) async => efs.workspace(
  WorkspaceGrant(
    workspaceId: efs.info.workspaceId,
    capabilities: capabilities ?? {Capability.admin},
  ),
);

Matcher conflictError = throwsA(
  isA<EfsException>().having((e) => e.code, 'code', EfsErrorCode.conflict),
);

void main() {
  late Efs efs;
  late Workspace ws;

  setUp(() async {
    efs = await Efs.open(':memory:', const OpenOptions(create: true));
    ws = await openWorkspace(efs);
  });

  tearDown(() => efs.close());

  test('commands apply in order in one transaction', () async {
    final result = await ws.commit(
      const WriteBatch(
        commands: [
          KvSetCommand('a', 1),
          KvSetCommand('b', 2, namespace: 'extra'),
          KvDeleteCommand('a'),
          KvSetCommand('a', 3),
        ],
      ),
    );
    expect(result.revision, 1, reason: 'one bump for the whole batch');
    expect(result.lastEventSeq, 4);
    expect(result.replayed, isFalse);
    expect(ws.revision, 1);
    expect((await ws.kv.get('a'))!.value, 3);
    expect((await ws.namespace('extra').get('b'))!.value, 2);

    // All four events share one txId with ordinals 0..3.
    final events = await ws
        .watch(EventCursor(epoch: ws.epoch, seq: 0))
        .take(4)
        .toList();
    expect(events.map((e) => e.kind), [
      'kv.set',
      'kv.set',
      'kv.delete',
      'kv.set',
    ]);
    expect(events.map((e) => e.txId).toSet(), {result.txId});
    expect(events.map((e) => e.ordinal), [0, 1, 2, 3]);
  });

  test('preconditions guard the batch (revision + KV version)', () async {
    final entry = await ws.kv.set('k', 'v');

    final ok = await ws.commit(
      WriteBatch(
        preconditions: [
          RevisionPrecondition(ws.revision),
          KvVersionPrecondition('k', entry.version),
        ],
        commands: [const KvSetCommand('k', 'v2')],
      ),
    );
    expect(ok.revision, 2);

    await expectLater(
      ws.commit(
        const WriteBatch(
          preconditions: [RevisionPrecondition(1)],
          commands: [KvSetCommand('k', 'v3')],
        ),
      ),
      conflictError,
    );
    await expectLater(
      ws.commit(
        WriteBatch(
          preconditions: [KvVersionPrecondition('k', entry.version)],
          commands: [const KvSetCommand('k', 'v3')],
        ),
      ),
      conflictError,
      reason: 'token minted before the v2 write must not match',
    );
    expect((await ws.kv.get('k'))!.value, 'v2');
  });

  test('failure rolls back everything: values, revision, events', () async {
    final seed = await ws.kv.set('seed', 0);
    expect(seed.version.revision, 1);

    await expectLater(
      ws.commit(
        const WriteBatch(
          commands: [
            KvSetCommand('x', 1),
            // Stale CAS -> whole batch fails.
            KvCompareAndSwapCommand('seed', null, 99),
            KvSetCommand('y', 2),
          ],
        ),
      ),
      conflictError,
    );
    expect(await ws.kv.get('x'), isNull);
    expect(await ws.kv.get('y'), isNull);
    expect((await ws.kv.get('seed'))!.value, 0);
    expect(ws.revision, 1, reason: 'rollback undoes the bump');

    final events = await ws
        .watch(EventCursor(epoch: ws.epoch, seq: 0))
        .take(1)
        .toList();
    expect(events, hasLength(1), reason: 'only the seed set committed');
  });

  test('CAS + conditional delete commands', () async {
    final entry = await ws.kv.set('k', 1);
    final result = await ws.commit(
      WriteBatch(
        commands: [
          KvCompareAndSwapCommand('k', entry.version, 2),
          KvDeleteCommand(
            'k',
            expectedVersion: KvVersion(
              epoch: entry.version.epoch,
              revision: entry.version.revision + 1,
            ),
          ),
        ],
      ),
    );
    expect(result.revision, 2);
    expect(await ws.kv.get('k'), isNull);

    await expectLater(
      ws.commit(
        WriteBatch(
          commands: [KvDeleteCommand('k', expectedVersion: entry.version)],
        ),
      ),
      conflictError,
      reason: 'conditional delete of an absent key conflicts',
    );
  });

  test('empty batch validates preconditions, bumps nothing', () async {
    await ws.kv.set('k', 1);
    final result = await ws.commit(
      const WriteBatch(preconditions: [RevisionPrecondition(1)]),
    );
    expect(result.revision, 1);
    expect(result.lastEventSeq, 0);
    expect(ws.revision, 1);

    await expectLater(
      ws.commit(const WriteBatch(preconditions: [RevisionPrecondition(9)])),
      conflictError,
    );
  });

  test('TTL sampled once per batch txn', () async {
    await ws.commit(
      const WriteBatch(
        commands: [
          KvSetCommand('short', 1, ttl: Duration(milliseconds: 50)),
          KvSetCommand('long', 2, ttl: Duration(minutes: 5)),
        ],
      ),
    );
    expect(await ws.kv.get('short'), isNotNull);
    await Future<void>.delayed(const Duration(milliseconds: 110));
    expect(await ws.kv.get('short'), isNull);
    expect(await ws.kv.get('long'), isNotNull);
  });

  test('batch expiry can be absolute (expiresAt)', () async {
    final past = DateTime.now().toUtc().subtract(const Duration(seconds: 1));
    await ws.commit(
      WriteBatch(commands: [KvSetCommand('born-expired', 1, expiresAt: past)]),
    );
    expect(await ws.kv.get('born-expired'), isNull);
  });

  group('idempotent receipts', () {
    test('same requestId + same batch replays without re-executing', () async {
      WriteBatch batch() => const WriteBatch(commands: [KvSetCommand('k', 1)]);
      final first = await ws.commit(batch(), requestId: 'r1');
      final replay = await ws.commit(batch(), requestId: 'r1');
      expect(replay.replayed, isTrue);
      expect(replay.txId, first.txId);
      expect(replay.revision, first.revision);
      expect(ws.revision, 1, reason: 'replay does not re-apply');
      final events = await ws
          .watch(EventCursor(epoch: ws.epoch, seq: 0))
          .take(1)
          .toList();
      expect(events, hasLength(1));
    });

    test('same requestId + different fingerprint is conflict', () async {
      await ws.commit(
        const WriteBatch(commands: [KvSetCommand('k', 1)]),
        requestId: 'r2',
      );
      await expectLater(
        ws.commit(
          const WriteBatch(commands: [KvSetCommand('k', 2)]),
          requestId: 'r2',
        ),
        conflictError,
      );
      expect((await ws.kv.get('k'))!.value, 1);
    });

    test('map key order does not change the fingerprint', () async {
      await ws.commit(
        const WriteBatch(
          commands: [
            KvSetCommand('m', {'a': 1, 'b': 2}),
          ],
        ),
        requestId: 'r3',
      );
      final replay = await ws.commit(
        const WriteBatch(
          commands: [
            KvSetCommand('m', {'b': 2, 'a': 1}),
          ],
        ),
        requestId: 'r3',
      );
      expect(replay.replayed, isTrue);
    });

    test('expired receipt re-executes (bounded retry resolution)', () async {
      final dir = Directory.systemTemp.createTempSync('efs_batch_receipt_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final path = '${dir.path}/work.db';
      final open = await Efs.open(path, const OpenOptions(create: true));
      final w = await openWorkspace(open);
      WriteBatch batch() => const WriteBatch(commands: [KvSetCommand('k', 1)]);
      final first = await w.commit(batch(), requestId: 'r4');
      expect(first.replayed, isFalse);
      await open.close();

      // Expire the receipt out-of-band (simulates the TTL passing).
      sqlite3.open(path)
        ..execute('UPDATE efs_request_receipt SET expires_us = 0')
        ..close();

      final reopened = await Efs.open(path);
      final w2 = await openWorkspace(reopened);
      final again = await w2.commit(batch(), requestId: 'r4');
      expect(again.replayed, isFalse);
      expect(again.revision, 2, reason: 'batch re-executed after expiry');
      await reopened.close();
    });

    test(
      'binary batch values fingerprint distinctly from JSON arrays',
      () async {
        await ws.commit(
          WriteBatch(
            commands: [
              KvSetCommand('raw', Uint8List.fromList([1, 2]), namespace: 'bin'),
            ],
          ),
          requestId: 'r5',
        );
        final replay = await ws.commit(
          WriteBatch(
            commands: [
              KvSetCommand('raw', Uint8List.fromList([1, 2]), namespace: 'bin'),
            ],
          ),
          requestId: 'r5',
        );
        expect(replay.replayed, isTrue);
      },
    );
  });

  group('capability + read-only gates', () {
    test('mutating batch needs mutate; empty batch needs read', () async {
      final reader = await openWorkspace(
        efs,
        capabilities: {Capability.read},
      );
      await expectLater(
        reader.commit(const WriteBatch(commands: [KvSetCommand('k', 1)])),
        throwsA(
          isA<EfsException>().having(
            (e) => e.code,
            'code',
            EfsErrorCode.permissionDenied,
          ),
        ),
      );
      final empty = await reader.commit(WriteBatch.empty);
      expect(empty.revision, 0);
    });

    test('read-only workspace rejects command batches', () async {
      final dir = Directory.systemTemp.createTempSync('efs_batch_ro_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final path = '${dir.path}/work.db';
      final created = await Efs.open(path, const OpenOptions(create: true));
      await created.close();
      final ro = await Efs.open(path, const OpenOptions(readOnly: true));
      final w = await openWorkspace(ro);
      await expectLater(
        w.commit(const WriteBatch(commands: [KvSetCommand('k', 1)])),
        throwsA(
          isA<EfsException>().having(
            (e) => e.code,
            'code',
            EfsErrorCode.readOnly,
          ),
        ),
      );
      await ro.close();
    });
  });

  test('invalid batch contents fail pre-txn with nothing applied', () async {
    await expectLater(
      ws.commit(const WriteBatch(commands: [KvSetCommand('', 1)])),
      throwsArgumentError,
    );
    await expectLater(
      ws.commit(
        WriteBatch(
          commands: [
            KvSetCommand(
              'ok',
              1,
              ttl: const Duration(seconds: 1),
              expiresAt: DateTime.now(),
            ),
          ],
        ),
      ),
      throwsArgumentError,
    );
    expect(await ws.kv.get('ok'), isNull);
    expect(ws.revision, 0);
  });
}
