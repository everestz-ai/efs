// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

import 'dart:convert';
import 'dart:io';

import 'package:efs/efs.dart';
import 'package:efs_cli/efs_cli.dart';
import 'package:test/test.dart';

/// Runs the CLI in-memory, capturing stdout/stderr lines separately.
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

  setUp(() {
    dir = Directory.systemTemp.createTempSync('efs_cli_test_');
    dbPath = '${dir.path}/work.db';
  });

  tearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  group('runner plumbing', () {
    test('--version exits 0 on stdout', () async {
      final result = await runCli(['--version']);
      expect(result.code, 0);
      expect(result.out.join('\n'), 'efs $efsVersion');
      expect(result.err, isEmpty);
    });

    test('no command is a usage error (64) on stderr', () async {
      final result = await runCli([]);
      expect(result.code, exitUsage);
      expect(result.out, isEmpty);
      expect(result.err.join('\n'), contains('missing command'));
    });

    test('--help exits 0 with usage on stdout', () async {
      final result = await runCli(['--help']);
      expect(result.code, 0);
      expect(result.out.join('\n'), contains('init'));
      expect(result.err, isEmpty);
    });

    test('unknown command is a usage error (64)', () async {
      final result = await runCli(['frobnicate']);
      expect(result.code, exitUsage);
      expect(result.err.join('\n'), contains('frobnicate'));
    });

    test('--workspace XOR --db is enforced (64)', () async {
      final result = await runCli([
        '--workspace',
        'w',
        '--db',
        dbPath,
        'inspect',
      ]);
      expect(result.code, exitUsage);
      expect(result.err.join('\n'), contains('mutually exclusive'));
    });

    test('missing target is a usage error (64)', () async {
      final result = await runCli(['inspect']);
      expect(result.code, exitUsage);
      expect(result.err.join('\n'), contains('--db'));
    });

    test('--workspace alone (no --repo) is a usage error (64)', () async {
      final result = await runCli(['--workspace', 'w', 'inspect']);
      expect(result.code, exitUsage);
      expect(result.err.join('\n'), contains('--repo'));
    });
  });

  group('init + inspect (bare mode)', () {
    test('init creates a database and prints identity as text', () async {
      final result = await runCli(['--db', dbPath, 'init']);
      expect(result.code, 0, reason: result.err.join('\n'));
      expect(File(dbPath).existsSync(), isTrue);
      expect(result.out.join('\n'), contains('initialized: $dbPath'));
      expect(result.out.join('\n'), contains('schema_version: 0.4'));
    });

    test('init refuses to overwrite (73)', () async {
      expect((await runCli(['--db', dbPath, 'init'])).code, 0);
      final again = await runCli(['--db', dbPath, 'init']);
      expect(again.code, exitCreate);
      expect(again.err.join('\n'), contains('will not overwrite'));
    });

    test(
      'init --json emits one structured object with string counters',
      () async {
        final result = await runCli(['--json', '--db', dbPath, 'init']);
        expect(result.code, 0, reason: result.err.join('\n'));
        final json = jsonDecode(result.out.single) as Map<String, Object?>;
        expect(json['workspaceId'], isA<String>());
        expect(json['revision'], '0');
        expect(json['chunkSize'], '4096');
        expect(json['portableSchemaVersion'], '0.4');
      },
    );

    test('inspect --json reports the same workspace init created', () async {
      await runCli(['--db', dbPath, 'init']);
      final result = await runCli(['--json', '--db', dbPath, 'inspect']);
      expect(result.code, 0, reason: result.err.join('\n'));
      final json = jsonDecode(result.out.single) as Map<String, Object?>;
      expect(json['workspaceId'], isA<String>());
      expect(json['epoch'], isA<String>());
    });

    test('inspect of a missing database is 66', () async {
      final result = await runCli(['--db', dbPath, 'inspect']);
      expect(result.code, exitNoInput);
    });
  });

  group('planned commands', () {
    test(
      'implemented fs commands without --db are usage errors (64)',
      () async {
        for (final command in ['ls', 'cat', 'mkdir', 'stat']) {
          final result = await runCli([command, '/x']);
          expect(result.code, exitUsage, reason: command);
          expect(result.err.join('\n'), contains('--db'), reason: command);
          expect(result.out, isEmpty, reason: command);
        }
      },
    );

    test('planned error is a JSON envelope in --json mode', () async {
      final result = await runCli(['--json', 'mount']);
      expect(result.code, exitConfig);
      final json = jsonDecode(result.out.single) as Map<String, Object?>;
      final error = json['error'] as Map<String, Object?>;
      expect(error['code'], 'unsupported');
      expect(error['message'], contains('Phase 11'));
    });

    test('snapshot bare create needs a target; kv is implemented', () async {
      final snapshot = await runCli(['snapshot', 'create', 's1']);
      expect(snapshot.code, exitUsage);
      expect(snapshot.err.join('\n'), contains('--db'));

      // kv without a --db target is a usage error, not planned-78.
      final kv = await runCli(['kv', 'get', 'k']);
      expect(kv.code, exitUsage);
      expect(kv.err.join('\n'), contains('--db'));
    });

    test('mount is unsupported until qualified (78)', () async {
      final result = await runCli(['mount']);
      expect(result.code, exitConfig);
      expect(result.err.join('\n'), contains('Phase 11'));
    });

    test('every remaining planned command in §8 is registered', () async {
      const expected = ['mount', 'unmount'];
      for (final command in expected) {
        final result = await runCli([command]);
        expect(result.code, exitConfig, reason: 'efs $command');
      }
    });
  });

  group('exit code mapping', () {
    test('every EfsErrorCode maps to a pinned sysexits-style code', () {
      final expected = <EfsErrorCode, int>{
        EfsErrorCode.notFound: 66,
        EfsErrorCode.alreadyExists: 73,
        EfsErrorCode.notDirectory: 65,
        EfsErrorCode.isDirectory: 65,
        EfsErrorCode.notEmpty: 65,
        EfsErrorCode.invalidPath: 65,
        EfsErrorCode.symlinkLoop: 65,
        EfsErrorCode.permissionDenied: 77,
        EfsErrorCode.quotaExceeded: 75,
        EfsErrorCode.conflict: 75,
        EfsErrorCode.busy: 75,
        EfsErrorCode.readOnly: 77,
        EfsErrorCode.staleHandle: 75,
        EfsErrorCode.staleRead: 75,
        EfsErrorCode.resyncRequired: 75,
        EfsErrorCode.cancelled: 130,
        EfsErrorCode.outcomeUnknown: 74,
        EfsErrorCode.unsupportedFormat: 65,
        EfsErrorCode.unsupported: 78,
        EfsErrorCode.corrupt: 74,
        EfsErrorCode.ioError: 74,
      };
      // Exhaustiveness guard: adding a code without a mapping fails here.
      expect(expected.keys.toSet(), EfsErrorCode.values.toSet());
      for (final entry in expected.entries) {
        expect(
          exitCodeForEfsError(entry.key),
          entry.value,
          reason: entry.key.name,
        );
      }
    });
  });
}
