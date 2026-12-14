// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

import 'dart:convert';
import 'dart:io';

import 'package:efs_cli/efs_cli.dart';
import 'package:test/test.dart';

Future<({int code, List<String> out, List<String> err})> runCli(
  List<String> args,
) async {
  final out = <String>[];
  final err = <String>[];
  final code = await runEfsCli(
    args,
    output: CliOutput(writeOut: out.add, writeError: err.add),
  );
  return (code: code, out: out, err: err);
}

void main() {
  late Directory dir;
  late String dbPath;

  List<String> withDb(List<String> rest) => ['--db', dbPath, ...rest];

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('efs_kv_cli_test_');
    dbPath = '${dir.path}/work.db';
    final result = await runCli(withDb(['init']));
    expect(result.code, 0, reason: result.err.join('\n'));
  });

  tearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  test('set/get/delete round-trip in text mode', () async {
    final set = await runCli(withDb(['kv', 'set', 'greeting', 'hello']));
    expect(set.code, 0, reason: set.err.join('\n'));
    expect(set.out.single, startsWith('set\tgreeting\t'));

    final get = await runCli(withDb(['kv', 'get', 'greeting']));
    expect(get.code, 0);
    expect(get.out.single, '"hello"', reason: 'JSON-encoded value');

    final deleted = await runCli(withDb(['kv', 'delete', 'greeting']));
    expect(deleted.code, 0);
    final gone = await runCli(withDb(['kv', 'get', 'greeting']));
    expect(gone.code, exitNoInput, reason: 'missing key exits 66');
  });

  test(
    '--json-value parses typed JSON; --json envelopes carry counters as strings',
    () async {
      final set = await runCli([
        '--json',
        '--db',
        dbPath,
        'kv',
        'set',
        'cfg',
        '{"retries":3}',
        '--json-value',
      ]);
      expect(set.code, 0, reason: set.err.join('\n'));
      final setJson = jsonDecode(set.out.single) as Map<String, Object?>;
      expect(setJson['key'], 'cfg');
      expect(setJson['revision'], '1');
      expect(setJson['epoch'], isA<String>());

      final get = await runCli(['--json', '--db', dbPath, 'kv', 'get', 'cfg']);
      final getJson = jsonDecode(get.out.single) as Map<String, Object?>;
      expect(getJson['value'], {'retries': 3});
    },
  );

  test('list with prefix + limit/cursor paging', () async {
    for (final key in ['app/a', 'app/b', 'app/c', 'other']) {
      await runCli(withDb(['kv', 'set', key, 'v-$key']));
    }
    final first = await runCli([
      '--json',
      '--db',
      dbPath,
      'kv',
      'list',
      '--prefix',
      'app/',
      '--limit',
      '2',
    ]);
    expect(first.code, 0, reason: first.err.join('\n'));
    final page1 = jsonDecode(first.out.single) as Map<String, Object?>;
    final entries1 = page1['entries'] as List<Object?>;
    expect(entries1.map((e) => (e as Map)['key']), ['app/a', 'app/b']);
    final cursor = page1['nextCursor'] as String;
    expect(cursor, isNotNull);

    final second = await runCli([
      '--json',
      '--db',
      dbPath,
      'kv',
      'list',
      '--prefix',
      'app/',
      '--limit',
      '2',
      '--cursor',
      cursor,
    ]);
    final page2 = jsonDecode(second.out.single) as Map<String, Object?>;
    final entries2 = page2['entries'] as List<Object?>;
    expect(entries2.map((e) => (e as Map)['key']), ['app/c']);
    expect(page2['nextCursor'], isNull);
  });

  test('cas: absent-assert, version swap, mismatch exits 75', () async {
    final created = await runCli([
      '--json',
      '--db',
      dbPath,
      'kv',
      'cas',
      'k',
      'v1',
      '--expected-absent',
    ]);
    expect(created.code, 0, reason: created.err.join('\n'));
    final createdJson = jsonDecode(created.out.single) as Map<String, Object?>;
    final epoch = createdJson['epoch'] as String;
    final revision = createdJson['revision'] as String;

    final swapped = await runCli([
      '--db',
      dbPath,
      'kv',
      'cas',
      'k',
      'v2',
      '--expected-epoch',
      epoch,
      '--expected-revision',
      revision,
    ]);
    expect(swapped.code, 0, reason: swapped.err.join('\n'));

    final stale = await runCli([
      '--db',
      dbPath,
      'kv',
      'cas',
      'k',
      'v3',
      '--expected-epoch',
      epoch,
      '--expected-revision',
      revision,
    ]);
    expect(stale.code, exitBusy, reason: 'conflict exits 75');
    expect((await runCli(withDb(['kv', 'get', 'k']))).out.single, '"v2"');
  });

  test('cas without a precondition is a usage error (64)', () async {
    final result = await runCli(withDb(['kv', 'cas', 'k', 'v']));
    expect(result.code, exitUsage);
  });

  test('ttl-ms expires entries', () async {
    final set = await runCli([
      '--db',
      dbPath,
      'kv',
      'set',
      'temp',
      'x',
      '--ttl-ms',
      '60',
    ]);
    expect(set.code, 0, reason: set.err.join('\n'));
    await Future<void>.delayed(const Duration(milliseconds: 130));
    final get = await runCli(withDb(['kv', 'get', 'temp']));
    expect(get.code, exitNoInput);
  });

  test('named namespace via --namespace', () async {
    await runCli(withDb(['kv', 'set', 'k', 'default-val']));
    final set = await runCli([
      '--db',
      dbPath,
      'kv',
      'set',
      'k',
      'ns-val',
      '--namespace',
      'sess',
    ]);
    expect(set.code, 0, reason: set.err.join('\n'));
    final inNs = await runCli([
      '--db',
      dbPath,
      'kv',
      'get',
      'k',
      '--namespace',
      'sess',
    ]);
    expect(inNs.out.single, '"ns-val"');
    final inDefault = await runCli(withDb(['kv', 'get', 'k']));
    expect(inDefault.out.single, '"default-val"');
  });

  test('unknown kv subcommand is a usage error (64)', () async {
    final result = await runCli(withDb(['kv', 'frobnicate']));
    expect(result.code, exitUsage);
  });
}
