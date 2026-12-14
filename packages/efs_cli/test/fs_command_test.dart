// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:efs/efs.dart';
import 'package:efs_cli/efs_cli.dart';
import 'package:test/test.dart';

/// In-memory CLI harness capturing stdout lines, stderr lines, raw
/// stdout bytes (`cat`), and injectable stdin bytes (`write`).
final class Harness {
  final out = <String>[];
  final err = <String>[];
  final bytes = <int>[];
  var stdinChunks = <Uint8List>[];

  /// Runs one CLI invocation with fresh captures.
  Future<int> run(List<String> args) async {
    out.clear();
    err.clear();
    bytes.clear();
    return runEfsCli(
      args,
      output: CliOutput(
        writeOut: out.add,
        writeError: err.add,
        writeBytes: bytes.addAll,
        readStdin: () => Stream.fromIterable(stdinChunks),
      ),
    );
  }
}

void main() {
  late Directory dir;
  late String dbPath;
  late Harness cli;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('efs_fs_cli_test_');
    dbPath = '${dir.path}/work.db';
    cli = Harness();
  });

  tearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  Future<void> initDb() async {
    final code = await cli.run(['--db', dbPath, 'init']);
    expect(code, 0, reason: cli.err.join('\n'));
  }

  /// Seeds content through the core API (then closes, so the CLI's
  /// per-command opens are the only writers).
  Future<void> seed() async {
    final efs = await Efs.open(dbPath);
    final ws = efs.workspace(
      WorkspaceGrant(
        workspaceId: efs.info.workspaceId,
        capabilities: {Capability.admin},
      ),
    );
    await ws.fs.mkdir('/dir');
    await ws.fs.writeFile('/dir/hello.txt', utf8.encode('hello'));
    await ws.fs.symlink('/dir/hello.txt', '/dir/link');
    final run = await ws.audit.beginRun(agentId: 'agent', sessionId: 's1');
    final call = await ws.audit.beginCall(run, name: 'demo.tool');
    await ws.audit.finishCall(
      call,
      status: AuditStatus.succeeded,
      result: {'ok': true},
    );
    await efs.close();
  }

  test('mkdir -p and ls (text + JSON)', () async {
    await initDb();
    var code = await cli.run(['--db', dbPath, 'mkdir', '-p', '/a/b']);
    expect(code, 0, reason: cli.err.join('\n'));

    code = await cli.run(['--db', dbPath, 'ls', '/a']);
    expect(code, 0, reason: cli.err.join('\n'));
    expect(cli.out, ['b']);

    code = await cli.run(['--json', '--db', dbPath, 'ls', '/a']);
    expect(code, 0, reason: cli.err.join('\n'));
    final json = jsonDecode(cli.out.single) as Map<String, Object?>;
    final entries = json['entries'] as List<Object?>;
    expect(entries, hasLength(1));
    final entry = entries.single as Map<String, Object?>;
    expect(entry['name'], 'b');
    expect(entry['type'], 'directory');
    expect(entry['ino'], isA<String>());
  });

  test('write streams stdin bytes; cat streams them back raw', () async {
    await initDb();
    cli.stdinChunks = [
      Uint8List.fromList([0, 255, 1, 254]),
      utf8.encode('tail'),
    ];
    var code = await cli.run(['--db', dbPath, 'write', '/bin.dat']);
    expect(code, 0, reason: cli.err.join('\n'));

    code = await cli.run(['--db', dbPath, 'cat', '/bin.dat']);
    expect(code, 0, reason: cli.err.join('\n'));
    expect(cli.bytes, [0, 255, 1, 254, ...utf8.encode('tail')]);
    expect(cli.out, isEmpty, reason: 'cat must not add line output');

    // Raw streams refuse --json (plan §8 mutual exclusion).
    code = await cli.run(['--json', '--db', dbPath, 'cat', '/bin.dat']);
    expect(code, exitUsage);
  });

  test('stat text and JSON; missing path is 66', () async {
    await initDb();
    await seed();
    var code = await cli.run(['--db', dbPath, 'stat', '/dir/hello.txt']);
    expect(code, 0, reason: cli.err.join('\n'));
    final text = cli.out.join('\n');
    expect(text, contains('type:\tregular'));
    expect(text, contains('size:\t5'));

    code = await cli.run(['--json', '--db', dbPath, 'stat', '/dir/hello.txt']);
    expect(code, 0, reason: cli.err.join('\n'));
    final json = jsonDecode(cli.out.single) as Map<String, Object?>;
    expect(json['type'], 'regular');
    expect(json['size'], '5');
    expect(json['ino'], isA<String>());
    expect(json['modeOctal'], '0644');

    code = await cli.run(['--db', dbPath, 'stat', '/nope']);
    expect(code, exitNoInput);
  });

  test('cp, ln, mv, readlink, tree, rm', () async {
    await initDb();
    await seed();

    var code = await cli.run(['--db', dbPath, 'ln', '/dir/hello.txt', '/hard']);
    expect(code, 0, reason: cli.err.join('\n'));
    code = await cli.run(['--db', dbPath, 'cp', '/dir/hello.txt', '/copy.txt']);
    expect(code, 0, reason: cli.err.join('\n'));
    code = await cli.run(['--db', dbPath, 'mv', '/copy.txt', '/moved.txt']);
    expect(code, 0, reason: cli.err.join('\n'));

    code = await cli.run(['--db', dbPath, 'readlink', '/dir/link']);
    expect(code, 0, reason: cli.err.join('\n'));
    expect(cli.out, ['/dir/hello.txt']);

    code = await cli.run(['--db', dbPath, 'tree', '/dir']);
    expect(code, 0, reason: cli.err.join('\n'));
    final tree = cli.out.join('\n');
    expect(tree, contains('hello.txt'));
    expect(tree, contains('link -> /dir/hello.txt'));

    code = await cli.run(['--db', dbPath, 'rm', '-r', '/dir']);
    expect(code, 0, reason: cli.err.join('\n'));
    code = await cli.run(['--db', dbPath, 'stat', '/dir/hello.txt']);
    expect(code, exitNoInput);
    // The hard link keeps the inode: content survives the tree removal.
    code = await cli.run(['--db', dbPath, 'cat', '/hard']);
    expect(code, 0, reason: cli.err.join('\n'));
    expect(cli.bytes, utf8.encode('hello'));
    code = await cli.run(['--db', dbPath, 'rm', '/hard']);
    expect(code, 0, reason: cli.err.join('\n'));
  });

  test('timeline text, JSON, filters, and usage errors', () async {
    await initDb();
    await seed();

    var code = await cli.run(['--db', dbPath, 'timeline']);
    expect(code, 0, reason: cli.err.join('\n'));
    final text = cli.out.join('\n');
    expect(text, contains('demo.tool'));
    expect(text, contains('succeeded'));

    code = await cli.run([
      '--json',
      '--db',
      dbPath,
      'timeline',
      '--status',
      'succeeded',
    ]);
    expect(code, 0, reason: cli.err.join('\n'));
    final json = jsonDecode(cli.out.single) as Map<String, Object?>;
    expect(json['highWaterSeq'], isA<String>());
    final entries = json['entries'] as List<Object?>;
    expect(entries, isNotEmpty);
    expect(
      (entries.first as Map<String, Object?>)['seq'],
      isA<String>(),
    );

    code = await cli.run(['--db', dbPath, 'timeline', '--status', 'bogus']);
    expect(code, exitUsage);
    code = await cli.run(['--db', dbPath, 'timeline', '--limit', '0']);
    expect(code, exitUsage);
  });

  test('doctor reports ok (deep + quick, text + JSON)', () async {
    await initDb();
    await seed();

    var code = await cli.run(['--db', dbPath, 'doctor']);
    expect(code, 0, reason: cli.err.join('\n'));
    expect(cli.out.first, contains('ok'));

    code = await cli.run(['--json', '--db', dbPath, 'doctor', '--quick']);
    expect(code, 0, reason: cli.err.join('\n'));
    final json = jsonDecode(cli.out.single) as Map<String, Object?>;
    expect(json['ok'], isTrue);
    expect(json['mode'], 'quick');
    expect(json['inodesChecked'], isA<String>());
    expect(json['findings'], isEmpty);
  });

  test('arity errors are usage (64)', () async {
    await initDb();
    expect(await cli.run(['--db', dbPath, 'cat']), exitUsage);
    expect(await cli.run(['--db', dbPath, 'cp', '/only']), exitUsage);
    expect(await cli.run(['--db', dbPath, 'ls', '/a', '/b']), exitUsage);
  });
}
