// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:efs/efs.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

Future<Workspace> openWorkspace(Efs efs) async => efs.workspace(
  WorkspaceGrant(
    workspaceId: efs.info.workspaceId,
    capabilities: {Capability.admin},
  ),
);

Matcher resyncError = throwsA(
  isA<EfsException>().having(
    (e) => e.code,
    'code',
    EfsErrorCode.resyncRequired,
  ),
);

void main() {
  late Efs efs;
  late Workspace ws;

  setUp(() async {
    efs = await Efs.open(':memory:', const OpenOptions(create: true));
    ws = await openWorkspace(efs);
  });

  tearDown(() async => efs.close());

  test('replays committed history from cursor 0 in commit order', () async {
    await ws.kv.set('a', 1);
    await ws.commit(
      WriteBatch(commands: [KvSetCommand('b', 2), KvDeleteCommand('a')]),
    );
    await ws.kv.set('c', 3, ttl: const Duration(milliseconds: 30));
    await Future<void>.delayed(const Duration(milliseconds: 70));
    await ws.kv.sweepExpired();

    final events = await ws
        .watch(EventCursor(epoch: ws.epoch, seq: 0))
        .take(5)
        .toList();
    expect(events.map((e) => e.kind), [
      'kv.set',
      'kv.set',
      'kv.delete',
      'kv.set',
      'kv.expired',
    ]);
    expect(events.map((e) => e.cursor.seq), [1, 2, 3, 4, 5]);
    expect(events.every((e) => e.domain == ChangeDomain.kv), isTrue);
    expect(events.first.subject, 'a');
    // Batch events share a txId; ordinals are per-txn.
    expect(events[1].txId, events[2].txId);
    expect(events[1].ordinal, 0);
    expect(events[2].ordinal, 1);
    expect(events[0].txId, isNot(events[1].txId));
  });

  test('live subscription receives post-subscribe commits', () async {
    await ws.kv.set('seed', 0);
    final stream = ws.kv.watch();
    final first = stream.first;
    // Give the subscription a moment to arm, then commit.
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await ws.kv.set('live', 42);
    final event = await first.timeout(const Duration(seconds: 5));
    expect(event.kind, 'kv.set');
    expect(event.subject, 'live');
  });

  test('live workspace watch sees events without replaying history', () async {
    await ws.kv.set('seed', 0); // seq 1, before subscribing live
    final events = <ChangeEvent>[];
    final sub = ws
        .watch(EventCursor(epoch: ws.epoch, seq: 1))
        .listen(events.add);
    addTearDown(sub.cancel);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await ws.kv.set('after', 1);
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (events.isEmpty && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(events.map((e) => e.subject), ['after']);
  });

  test('resume from last cursor has no duplicates or gaps', () async {
    await ws.kv.set('a', 1);
    await ws.kv.set('b', 2);
    final firstRun = await ws
        .watch(EventCursor(epoch: ws.epoch, seq: 0))
        .take(2)
        .toList();
    await ws.kv.set('c', 3);
    final resumed = await ws.watch(firstRun.last.cursor).take(1).toList();
    expect(resumed.single.subject, 'c');
    expect(resumed.single.cursor.seq, 3);
  });

  test('domain + subject-prefix filters apply (seq still advances)', () async {
    await ws.kv.set('app/one', 1);
    await ws.kv.set('app/two', 2);
    await ws.kv.set('sys/flag', 3);

    final prefixed = await ws
        .watch(
          EventCursor(epoch: ws.epoch, seq: 0),
          filter: const ChangeFilter(
            domain: ChangeDomain.kv,
            subjectPrefix: 'app/',
          ),
        )
        .take(2)
        .toList();
    expect(prefixed.map((e) => e.subject), ['app/one', 'app/two']);

    // The filtered-out seq 3 is behind the prefix cursor: listening from
    // a filtered stream's last event must not replay sys/flag.
    final after = ws.watch(
      prefixed.last.cursor,
      filter: const ChangeFilter(subjectPrefix: 'app/'),
    );
    await ws.kv.set('app/three', 3);
    expect((await after.first).subject, 'app/three');
  });

  test('foreign-epoch cursor is resyncRequired', () async {
    await expectLater(
      ws.watch(const EventCursor(epoch: 'nope', seq: 0)).toList(),
      resyncError,
    );
    await expectLater(
      ws.kv.watch(since: const EventCursor(epoch: 'nope', seq: 0)).toList(),
      resyncError,
    );
  });

  test('cursor below event_floor is resyncRequired', () async {
    final dir = Directory.systemTemp.createTempSync('efs_watch_floor_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final path = '${dir.path}/work.db';
    final created = await Efs.open(path, const OpenOptions(create: true));
    final w1 = await openWorkspace(created);
    await w1.kv.set('a', 1);
    await w1.kv.set('b', 2);
    await created.close();

    // Simulate retention pruning: drop early events, advance the floor.
    final raw = sqlite3.open(path);
    raw.execute('DELETE FROM efs_event WHERE seq <= 1');
    raw.execute('UPDATE efs_space SET event_floor = 1');
    raw.close();

    final reopened = await Efs.open(path);
    final w2 = await openWorkspace(reopened);
    await expectLater(
      w2.watch(EventCursor(epoch: w2.epoch, seq: 0)).toList(),
      resyncError,
    );
    // A cursor exactly at the floor is still valid.
    final events = await w2
        .watch(EventCursor(epoch: w2.epoch, seq: 1))
        .take(1)
        .toList();
    expect(events.single.subject, 'b');
    await reopened.close();
  });

  test('kv watch since replays only KV changes from the cursor', () async {
    await ws.kv.set('a', 1);
    await ws.kv.set('b', 2);
    final events = await ws.kv
        .watch(since: EventCursor(epoch: ws.epoch, seq: 1))
        .take(1)
        .toList();
    expect(events.single.subject, 'b');
  });

  test('closing the workspace completes watch streams', () async {
    final local = await Efs.open(':memory:', const OpenOptions(create: true));
    final w = await openWorkspace(local);
    final done = Completer<void>();
    final sub = w
        .watch(EventCursor(epoch: w.epoch, seq: 0))
        .listen((_) {}, onDone: done.complete, onError: done.completeError);
    addTearDown(sub.cancel);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    await local.close();
    await done.future.timeout(const Duration(seconds: 5));
  });

  test(
    'workspace watch interleaves FS and KV events in commit order',
    () async {
      // Cross-engine: the FS engine (Phases 3-4) shares the event feed and
      // the post-commit hub, so one cursor stream sees both domains.
      await ws.fs.writeFile('/note.txt', Uint8List.fromList([104, 105]));
      await ws.kv.set('k', 1);
      final events = await ws
          .watch(EventCursor(epoch: ws.epoch, seq: 0))
          .take(2)
          .toList();
      expect(events[0].domain, ChangeDomain.fs);
      expect(events[0].kind, 'fs.write');
      expect(events[1].domain, ChangeDomain.kv);
      expect(events[1].kind, 'kv.set');

      final fsOnly = await ws
          .watch(
            EventCursor(epoch: ws.epoch, seq: 0),
            filter: const ChangeFilter(domain: ChangeDomain.fs),
          )
          .take(1)
          .toList();
      expect(fsOnly.single.subject, '/note.txt');
    },
  );

  test(
    'mutating cache: subscribers re-read and observe latest value',
    () async {
      await ws.kv.set('k', 'v1');
      final invalidations = ws.kv.watch(
        since: EventCursor(epoch: ws.epoch, seq: 0),
      );
      final first = await invalidations.first;
      expect(first.subject, 'k');
      expect((await ws.kv.get('k'))!.value, 'v1');
    },
  );
}
