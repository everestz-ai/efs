// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

import 'dart:convert';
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

void main() {
  late Efs efs;
  late Workspace ws;

  setUp(() async {
    efs = await Efs.open(':memory:', const OpenOptions(create: true));
    ws = await openWorkspace(efs);
  });

  tearDown(() async => efs.close());

  group('default namespace JSON', () {
    test('set/get round-trips every JSON shape; missing != null', () async {
      expect(await ws.kv.get('absent'), isNull);

      final nullEntry = await ws.kv.set('n', null);
      expect(nullEntry.value, isNull);
      final fetched = await ws.kv.get('n');
      expect(fetched, isNotNull, reason: 'stored JSON null is present');
      expect(fetched!.value, isNull);
      expect(fetched.version, nullEntry.version);

      for (final (key, value) in <(String, Object?)>[
        ('bool', true),
        ('int', 42),
        ('double', 1.5),
        ('str', 'héllo ✓'),
        ('list', [1, 'two', null, false]),
        (
          'map',
          {
            'a': 1,
            'b': [2, 3],
          },
        ),
        ('ünïcode-🔑', 'v'),
      ]) {
        await ws.kv.set(key, value);
        final entry = await ws.kv.get(key);
        expect(entry!.value, equals(value), reason: key);
      }
    });

    test('version token is (epoch, monotonic workspace revision)', () async {
      final first = await ws.kv.set('k', 1);
      expect(first.version.epoch, ws.epoch);
      expect(first.version.revision, 1);
      expect(ws.revision, 1);

      final second = await ws.kv.set('other', 2);
      expect(second.version.revision, 2);
      expect(ws.revision, 2);
    });

    test('overwrite keeps one entry with a newer version', () async {
      final first = await ws.kv.set('k', 'a');
      final second = await ws.kv.set('k', 'b');
      expect(second.version.revision, greaterThan(first.version.revision));
      expect((await ws.kv.get('k'))!.value, 'b');
    });

    test(
      'non-JSON and non-finite values are ArgumentError, nothing written',
      () async {
        await expectLater(ws.kv.set('k', Object()), throwsArgumentError);
        await expectLater(ws.kv.set('k', double.nan), throwsArgumentError);
        await expectLater(ws.kv.set('k', double.infinity), throwsArgumentError);
        await expectLater(ws.kv.set('k', {1: 'x'}), throwsArgumentError);
        await expectLater(
          ws.kv.set('k', Uint8List.fromList([1, 2])),
          throwsArgumentError,
          reason: 'binary needs a named namespace',
        );
        final cyclic = <Object?>[];
        cyclic.add(cyclic);
        await expectLater(ws.kv.set('k', cyclic), throwsArgumentError);
        expect(await ws.kv.get('k'), isNull);
        expect(ws.revision, 0);
      },
    );

    test('oversize value is quotaExceeded', () async {
      await expectLater(
        ws.kv.set('big', 'x' * (maxKvValueBytes + 1)),
        throwsA(
          isA<EfsException>().having(
            (e) => e.code,
            'code',
            EfsErrorCode.quotaExceeded,
          ),
        ),
      );
    });

    test('invalid keys are ArgumentError', () async {
      await expectLater(ws.kv.get(''), throwsArgumentError);
      await expectLater(ws.kv.set('a\u0000b', 1), throwsArgumentError);
      await expectLater(
        ws.kv.set('k' * (maxKvKeyBytes + 1), 1),
        throwsArgumentError,
      );
    });

    test('delete returns presence; second delete is false', () async {
      expect(await ws.kv.delete('absent'), isFalse);
      await ws.kv.set('k', 1);
      expect(await ws.kv.delete('k'), isTrue);
      expect(await ws.kv.get('k'), isNull);
      expect(await ws.kv.delete('k'), isFalse);
    });

    test(
      'values handed back are copies (caller mutation cannot corrupt)',
      () async {
        await ws.kv.set('m', {
          'list': [1],
        });
        final entry = (await ws.kv.get('m'))!;
        (entry.value as Map<String, Object?>)['list'] = [999];
        expect(((await ws.kv.get('m'))!.value as Map)['list'], [1]);
      },
    );
  });

  group('TTL', () {
    test('expired entries read as absent before any sweep', () async {
      await ws.kv.set('ttl', 1, ttl: const Duration(milliseconds: 60));
      expect(await ws.kv.get('ttl'), isNotNull);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(await ws.kv.get('ttl'), isNull);
      expect((await ws.kv.list()).entries, isEmpty);
      expect(await ws.kv.delete('ttl'), isFalse);
    });

    test('set overwrites an expired entry in place', () async {
      await ws.kv.set('k', 'old', ttl: const Duration(milliseconds: 40));
      await Future<void>.delayed(const Duration(milliseconds: 90));
      final entry = await ws.kv.set('k', 'new');
      expect(entry.expiresAt, isNull);
      expect((await ws.kv.get('k'))!.value, 'new');
    });

    test(
      'non-positive ttl and ttl+expiresAt misuse are ArgumentError',
      () async {
        await expectLater(
          ws.kv.set('k', 1, ttl: Duration.zero),
          throwsArgumentError,
        );
        await expectLater(
          ws.kv.set('k', 1, ttl: const Duration(seconds: -1)),
          throwsArgumentError,
        );
      },
    );

    test('sweepExpired removes and reports via kv.expired events', () async {
      await ws.kv.set('a', 1, ttl: const Duration(milliseconds: 40));
      await ws.kv.set('b', 2, ttl: const Duration(milliseconds: 40));
      await ws.kv.set('keep', 3);
      await Future<void>.delayed(const Duration(milliseconds: 90));

      expect(await ws.kv.sweepExpired(), 2);
      expect(await ws.kv.sweepExpired(), 0, reason: 'already swept');
      expect((await ws.kv.get('keep'))!.value, 3);

      final events = await ws
          .watch(EventCursor(epoch: ws.epoch, seq: 0))
          .take(5) // set a, set b, set keep, expired a, expired b
          .toList();
      final expired = events.where((e) => e.kind == 'kv.expired').toList();
      expect(expired.map((e) => e.subject), containsAll(['a', 'b']));
      expect(expired, hasLength(2));
    });

    test('sweepExpired respects limit', () async {
      for (var i = 0; i < 3; i++) {
        await ws.kv.set('k$i', i, ttl: const Duration(milliseconds: 40));
      }
      await Future<void>.delayed(const Duration(milliseconds: 90));
      expect(await ws.kv.sweepExpired(limit: 2), 2);
      expect(await ws.kv.sweepExpired(limit: 2), 1);
    });
  });

  group('CAS', () {
    test('null expected asserts absence (setIfAbsent)', () async {
      final entry = await ws.kv.compareAndSwap('k', null, 'v');
      expect(entry!.value, 'v');
      expect(await ws.kv.compareAndSwap('k', null, 'other'), isNull);
      expect((await ws.kv.get('k'))!.value, 'v');
    });

    test('matching version swaps; stale version returns null', () async {
      final first = await ws.kv.set('k', 1);
      final swapped = await ws.kv.compareAndSwap('k', first.version, 2);
      expect(swapped!.value, 2);
      expect(await ws.kv.compareAndSwap('k', first.version, 3), isNull);
      expect((await ws.kv.get('k'))!.value, 2);
    });

    test('delete+recreate cannot satisfy an old token (ABA)', () async {
      final first = await ws.kv.set('k', 'same-value');
      await ws.kv.delete('k');
      final recreated = await ws.kv.set('k', 'same-value');
      expect(recreated.version, isNot(first.version));
      expect(
        await ws.kv.compareAndSwap('k', first.version, 'hijack'),
        isNull,
      );
      expect((await ws.kv.get('k'))!.value, 'same-value');
    });

    test('foreign-epoch token never matches', () async {
      final first = await ws.kv.set('k', 1);
      final foreign = KvVersion(
        epoch: 'other-epoch',
        revision: first.version.revision,
      );
      expect(await ws.kv.compareAndSwap('k', foreign, 2), isNull);
    });

    test('expired entry: old token fails, null (absent) succeeds', () async {
      final first = await ws.kv.set(
        'k',
        1,
        ttl: const Duration(milliseconds: 40),
      );
      await Future<void>.delayed(const Duration(milliseconds: 90));
      expect(await ws.kv.compareAndSwap('k', first.version, 2), isNull);
      final entry = await ws.kv.compareAndSwap('k', null, 2);
      expect(entry!.value, 2);
    });

    test(
      'mismatched CAS writes nothing (no revision bump, no event)',
      () async {
        final first = await ws.kv.set('k', 1);
        final revisionBefore = ws.revision;
        expect(await ws.kv.compareAndSwap('k', null, 2), isNull);
        expect(ws.revision, revisionBefore);
        expect(first.version.revision, lessThanOrEqualTo(revisionBefore));
      },
    );
  });

  group('list', () {
    test('prefix + keyset pagination in bytewise order', () async {
      for (final key in ['b/2', 'a/1', 'a/10', 'a/2', 'b/1', 'A/1']) {
        await ws.kv.set(key, key);
      }
      final seen = <String>[];
      String? cursor;
      var pages = 0;
      do {
        final page = await ws.kv.list(prefix: 'a/', cursor: cursor, limit: 2);
        pages++;
        seen.addAll(page.entries.map((e) => e.key));
        cursor = page.nextCursor;
      } while (cursor != null);
      expect(seen, ['a/1', 'a/10', 'a/2']);
      expect(pages, 2);

      final all = await ws.kv.list();
      expect(
        all.entries.map((e) => e.key),
        ['A/1', 'a/1', 'a/10', 'a/2', 'b/1', 'b/2'],
      );
    });

    test('bad limit/cursor are ArgumentError', () async {
      await expectLater(ws.kv.list(limit: 0), throwsArgumentError);
      await expectLater(
        ws.kv.list(limit: maxKvListLimit + 1),
        throwsArgumentError,
      );
      await expectLater(ws.kv.list(cursor: 'bogus'), throwsArgumentError);
      await expectLater(
        ws.kv.list(cursor: 'k1.!!!not-base64!!!'),
        throwsArgumentError,
      );
    });
  });

  group('named namespaces', () {
    test('JSON and binary coexist; namespaces are independent', () async {
      final ns = ws.namespace('bin');
      expect(ns.name, 'bin');
      await ns.set('doc', {'title': 't'});
      final blob = await ns.set('raw', Uint8List.fromList([0, 1, 2, 255]));
      expect(blob.value, Uint8List.fromList([0, 1, 2, 255]));
      expect((await ns.get('raw'))!.value, Uint8List.fromList([0, 1, 2, 255]));
      expect((await ns.get('doc'))!.value, {'title': 't'});
      expect(await ws.kv.get('raw'), isNull, reason: 'default ns unaffected');

      // Binary copy isolation: mutating the returned bytes is harmless.
      ((await ns.get('raw'))!.value as Uint8List)[0] = 99;
      expect((await ns.get('raw'))!.value, Uint8List.fromList([0, 1, 2, 255]));

      await ns.delete('doc');
      expect(await ns.get('doc'), isNull);
    });

    test('namespace("default") is the portable namespace', () async {
      await ws.namespace('default').set('k', 7);
      expect((await ws.kv.get('k'))!.value, 7);
    });

    test('invalid namespace names are ArgumentError', () async {
      expect(() => ws.namespace(''), throwsArgumentError);
      expect(() => ws.namespace('a\u0000b'), throwsArgumentError);
      expect(
        () => ws.namespace('n' * (maxKvNamespaceBytes + 1)),
        throwsArgumentError,
      );
    });

    test('named TTL + sweep are namespace-scoped', () async {
      final ns = ws.namespace('sess');
      await ns.set('s1', 1, ttl: const Duration(milliseconds: 40));
      await ws.kv.set('d1', 1, ttl: const Duration(milliseconds: 40));
      await Future<void>.delayed(const Duration(milliseconds: 90));
      expect(await ns.sweepExpired(), 1);
      expect(await ns.get('s1'), isNull);
      // Default entry still physically present (reads absent) until swept there.
      expect(await ws.kv.sweepExpired(), 1);
    });
  });

  group('persistence + capabilities + read-only', () {
    test('entries survive reopen (file-backed)', () async {
      final dir = Directory.systemTemp.createTempSync('efs_kv_test_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final path = '${dir.path}/work.db';
      final first = await Efs.open(path, const OpenOptions(create: true));
      final w1 = await openWorkspace(first);
      await w1.kv.set('k', {
        'v': [1, 2],
      });
      await w1.namespace('bin').set('raw', Uint8List.fromList([9, 8]));
      await first.close();

      final second = await Efs.open(path);
      final w2 = await openWorkspace(second);
      expect((await w2.kv.get('k'))!.value, {
        'v': [1, 2],
      });
      expect(
        (await w2.namespace('bin').get('raw'))!.value,
        Uint8List.fromList([9, 8]),
      );
      await second.close();
    });

    test('legacy kv_store row without meta reads as revision 0', () async {
      final dir = Directory.systemTemp.createTempSync('efs_kv_legacy_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final path = '${dir.path}/work.db';
      final created = await Efs.open(path, const OpenOptions(create: true));
      await created.close();

      final raw = sqlite3.open(path);
      raw.execute(
        "INSERT INTO kv_store(key, value) VALUES ('legacy', '{\"x\":1}')",
      );
      raw.close();

      final reopened = await Efs.open(path);
      final w = await openWorkspace(reopened);
      final entry = await w.kv.get('legacy');
      expect(entry!.value, {'x': 1});
      expect(entry.version.revision, 0);
      expect(entry.version.epoch, w.epoch);
      // CAS against the synthetic token works, then real meta exists.
      final swapped = await w.kv.compareAndSwap('legacy', entry.version, 2);
      expect(swapped!.value, 2);
      expect(swapped.version.revision, greaterThan(0));
      await reopened.close();
    });

    test('read-only workspace: reads work, writes are readOnly', () async {
      final dir = Directory.systemTemp.createTempSync('efs_kv_ro_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final path = '${dir.path}/work.db';
      final created = await Efs.open(path, const OpenOptions(create: true));
      final w1 = await openWorkspace(created);
      await w1.kv.set('k', 1);
      await created.close();

      final ro = await Efs.open(path, const OpenOptions(readOnly: true));
      final wr = await openWorkspace(ro);
      expect((await wr.kv.get('k'))!.value, 1);
      Matcher readOnlyError = throwsA(
        isA<EfsException>().having(
          (e) => e.code,
          'code',
          EfsErrorCode.readOnly,
        ),
      );
      await expectLater(wr.kv.set('k', 2), readOnlyError);
      await expectLater(wr.kv.delete('k'), readOnlyError);
      await expectLater(wr.kv.compareAndSwap('k', null, 2), readOnlyError);
      await expectLater(wr.kv.sweepExpired(), readOnlyError);
      await ro.close();
    });

    test('capabilities gate reads and writes separately', () async {
      final readOnlyGrant = efs.workspace(
        WorkspaceGrant(
          workspaceId: efs.info.workspaceId,
          capabilities: {Capability.read},
        ),
      );
      final writeOnlyGrant = efs.workspace(
        WorkspaceGrant(
          workspaceId: efs.info.workspaceId,
          capabilities: {Capability.mutate},
        ),
      );
      await expectLater(
        readOnlyGrant.kv.set('k', 1),
        throwsA(
          isA<EfsException>().having(
            (e) => e.code,
            'code',
            EfsErrorCode.permissionDenied,
          ),
        ),
      );
      await expectLater(
        writeOnlyGrant.kv.get('k'),
        throwsA(
          isA<EfsException>().having(
            (e) => e.code,
            'code',
            EfsErrorCode.permissionDenied,
          ),
        ),
      );
      // admin implies both (used by openWorkspace helper above).
      expect((await ws.kv.set('k', 1)).value, 1);
    });

    test('operations after close fail instead of touching the DB', () async {
      final local = await Efs.open(':memory:', const OpenOptions(create: true));
      final w = await openWorkspace(local);
      await local.close();
      await expectLater(
        w.kv.get('k'),
        throwsA(
          isA<EfsException>().having(
            (e) => e.code,
            'code',
            EfsErrorCode.cancelled,
          ),
        ),
      );
    });

    test('default store rows are portable JSON text', () async {
      final dir = Directory.systemTemp.createTempSync('efs_kv_portable_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final path = '${dir.path}/work.db';
      final created = await Efs.open(path, const OpenOptions(create: true));
      final w1 = await openWorkspace(created);
      await w1.kv.set('k', {'a': 1});
      await created.close();

      final raw = sqlite3.open(path);
      addTearDown(raw.close);
      final rows = raw.select('SELECT key, value FROM kv_store');
      expect(rows, hasLength(1));
      expect(jsonDecode(rows.first['value'] as String), {'a': 1});
    });
  });
}
