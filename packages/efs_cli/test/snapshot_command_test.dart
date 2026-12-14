// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:efs/efs.dart';
import 'package:efs_cli/efs_cli.dart';
import 'package:test/test.dart';

/// CLI snapshot group (Phase 8b/8c): snapshot create/list/restore,
/// fork, diff, gc, export/import — managed selection and bare paths.
void main() {
  late Directory dir;
  late String repoPath;
  late String dbPath;
  late List<String> out;
  late List<String> err;
  late List<int> bytes;
  var stdinChunks = <Uint8List>[];

  setUp(() {
    dir = Directory.systemTemp.createTempSync('efs_snap_cli_test_');
    repoPath = '${dir.path}/repo';
    dbPath = '${dir.path}/work.db';
    out = [];
    err = [];
    bytes = [];
    stdinChunks = [];
  });

  tearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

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

  List<String> managed(String name, List<String> args) => [
    '--workspace',
    name,
    '--repo',
    repoPath,
    ...args,
  ];

  Workspace admin(Efs efs) => efs.workspace(
    WorkspaceGrant(
      workspaceId: efs.info.workspaceId,
      capabilities: {Capability.admin},
    ),
  );

  Future<void> seedManaged(String name) async {
    final efs = await Efs.openWorkspace(repoPath, name);
    final ws = admin(efs);
    await ws.fs.writeFile('/a.txt', utf8.encode('v1'));
    await ws.kv.set('k', 'v1');
    await efs.close();
  }

  test('managed lifecycle: init/snapshot/diff/restore/gc/fork', () async {
    var code = await run([
      '--json',
      ...managed('alpha', ['init']),
    ]);
    expect(code, 0, reason: err.join('\n'));
    final initJson = jsonDecode(out.single) as Map<String, Object?>;
    expect(initJson['workspaceId'], isA<String>());
    // No-overwrite on re-init.
    code = await run(managed('alpha', ['init']));
    expect(code, exitCreate);

    await seedManaged('alpha');

    code = await run(managed('alpha', ['snapshot', 'create', 's1']));
    expect(code, 0, reason: out.join('\n'));
    expect(out.join('\n'), contains('s1'));

    code = await run([
      '--json',
      ...managed('alpha', ['snapshot', 'list']),
    ]);
    expect(code, 0, reason: err.join('\n'));
    final listJson = jsonDecode(out.single) as Map<String, Object?>;
    final snapshots = listJson['snapshots'] as List<Object?>;
    expect(snapshots, hasLength(1));
    expect((snapshots.single as Map<String, Object?>)['name'], 's1');

    // Mutate through the core, then diff + restore through the CLI.
    final efs = await Efs.openWorkspace(repoPath, 'alpha');
    await admin(efs).fs.writeFile('/a.txt', utf8.encode('v2'));
    await efs.close();

    code = await run([
      '--json',
      ...managed('alpha', ['diff', 's1']),
    ]);
    expect(code, 0, reason: err.join('\n'));
    final diffJson = jsonDecode(out.single) as Map<String, Object?>;
    final entries = diffJson['entries'] as List<Object?>;
    expect(entries, hasLength(1));
    final entry = entries.single as Map<String, Object?>;
    expect(entry['path'], '/a.txt');
    expect(entry['change'], 'modified');
    expect(entry['contentChanged'], isTrue);

    code = await run(managed('alpha', ['snapshot', 'restore', 's1']));
    expect(code, 0, reason: out.join('\n') + err.join('\n'));

    final reopened = await Efs.openWorkspace(repoPath, 'alpha');
    expect(
      utf8.decode(await admin(reopened).fs.readFile('/a.txt')),
      'v1',
    );
    await reopened.close();

    // Restore retired the pre-restore generation.
    code = await run([
      '--json',
      ...managed('alpha', ['gc', '--dry-run']),
    ]);
    expect(code, 0, reason: err.join('\n'));
    var gcJson = jsonDecode(out.single) as Map<String, Object?>;
    expect(gcJson['dryRun'], isTrue);
    expect(gcJson['generationsRetired'], '1');
    code = await run([
      '--json',
      ...managed('alpha', ['gc']),
    ]);
    expect(code, 0, reason: err.join('\n'));
    gcJson = jsonDecode(out.single) as Map<String, Object?>;
    expect(gcJson['generationsRetired'], '1');

    // Fork from the snapshot; the fork is independent.
    code = await run(managed('alpha', ['fork', 's1', 'beta']));
    expect(code, 0, reason: out.join('\n') + err.join('\n'));
    expect(out.join('\n'), contains('forked\tbeta\t'));
    final beta = await Efs.openWorkspace(repoPath, 'beta');
    expect(utf8.decode(await admin(beta).fs.readFile('/a.txt')), 'v1');
    await beta.close();
  });

  test('bare snapshot create --to; catalog commands need managed', () async {
    var code = await run(['--db', dbPath, 'init']);
    expect(code, 0, reason: err.join('\n'));
    stdinChunks = [utf8.encode('bare hello')];
    code = await run(['--db', dbPath, 'write', '/x.txt']);
    expect(code, 0, reason: err.join('\n'));

    final snapPath = '${dir.path}/bare-snap.db';
    code = await run([
      '--json',
      '--db',
      dbPath,
      'snapshot',
      'create',
      '--to',
      snapPath,
    ]);
    expect(code, 0, reason: err.join('\n'));
    final json = jsonDecode(out.single) as Map<String, Object?>;
    expect(json['path'], snapPath);

    final view = await Efs.open(snapPath, const OpenOptions(readOnly: true));
    expect(
      utf8.decode(await admin(view).fs.readFile('/x.txt')),
      'bare hello',
    );
    await view.close();

    // Catalog operations on a bare handle: unsupported (78).
    for (final args in [
      ['--db', dbPath, 'snapshot', 'list'],
      ['--db', dbPath, 'diff', 's1'],
      ['--db', dbPath, 'gc'],
      ['--db', dbPath, 'fork', 's1', 'other'],
    ]) {
      code = await run(args);
      expect(code, exitConfig, reason: '$args');
      expect(err.join('\n'), contains('managed'), reason: '$args');
    }

    // Bare create without --to is a usage error.
    code = await run(['--db', dbPath, 'snapshot', 'create']);
    expect(code, exitUsage);
  });

  test('export gates lossy data; import rebuilds via CLI', () async {
    final efs = await Efs.open(dbPath, const OpenOptions(create: true));
    final ws = admin(efs);
    await ws.fs.writeFile('/doc.txt', utf8.encode('payload'));
    await ws.namespace('extra').set('named', 1);
    await efs.close();

    final exportPath = '${dir.path}/export.db';
    var code = await run(['--db', dbPath, 'export', '--to', exportPath]);
    expect(code, exitData); // unsupportedFormat -> 65 without --lossy
    expect(File(exportPath).existsSync(), isFalse);

    code = await run([
      '--json',
      '--db',
      dbPath,
      'export',
      '--to',
      exportPath,
      '--lossy',
    ]);
    expect(code, 0, reason: err.join('\n'));
    final exportJson = jsonDecode(out.single) as Map<String, Object?>;
    expect(exportJson['profile'], 'spec-0.4');
    expect(
      (exportJson['omitted'] as Map<String, Object?>)['named-kv-entries'],
      1,
    );

    final importDest = '${dir.path}/imported.db';
    code = await run([
      '--json',
      'import',
      exportPath,
      '--to',
      importDest,
    ]);
    expect(code, 0, reason: err.join('\n'));
    final importJson = jsonDecode(out.single) as Map<String, Object?>;
    expect(importJson['inodesImported'], isA<String>());

    final imported = await Efs.open(importDest);
    expect(
      utf8.decode(await admin(imported).fs.readFile('/doc.txt')),
      'payload',
    );
    await imported.close();

    // Import refuses a selection target and overwrites.
    code = await run([
      '--db',
      dbPath,
      'import',
      exportPath,
      '--to',
      importDest,
    ]);
    expect(code, exitUsage);
    code = await run(['import', exportPath, '--to', importDest]);
    expect(code, exitCreate);
  });
}
