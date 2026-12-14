// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

// Repo-root examples intentionally import the workspace member
// package; the root pubspec is a virtual workspace package.

/// Example 3 — portable interchange: spec-0.4 export with loss
/// gating, then validated-reconstruction import into a fresh
/// managed workspace.
///
/// Run from the repository root:
///
///     dart run examples/export_import.dart
///
/// Everything happens in a temp directory removed on exit.
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:efs/efs.dart';

bool _bytesEqual(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

void check(bool condition, String label) {
  if (!condition) throw StateError('check failed: $label');
  stdout.writeln('  ok  $label');
}

Workspace _admin(Efs efs) => efs.workspace(
  WorkspaceGrant(
    workspaceId: efs.info.workspaceId,
    capabilities: {Capability.admin},
  ),
);

Future<void> main() async {
  final dir = Directory.systemTemp.createTempSync('efs_example3_');
  final dbPath = '${dir.path}/work.db';
  final exportPath = '${dir.path}/export.db';
  final importPath = '${dir.path}/imported.db';
  Efs? efs;
  try {
    // --- Seed a workspace with portable + managed-only data ---------
    efs = await Efs.open(dbPath, const OpenOptions(create: true));
    final ws = _admin(efs);
    final payload = Uint8List.fromList(
      List.generate(9000, (i) => i % 241),
    );
    await ws.fs.writeFile('/data.bin', payload);
    await ws.fs.symlink('/data.bin', '/data-link');
    await ws.kv.set('plain', {'answer': 42});
    await ws.namespace('scratch').set('blob', Uint8List.fromList([1, 2, 3]));
    await ws.kv.set('session', 'temp', ttl: const Duration(hours: 1));
    final run = await ws.audit.beginRun(agentId: 'demo', sessionId: 's1');
    final done = await ws.audit.beginCall(run, name: 'export.me');
    await ws.audit.finishCall(
      done,
      status: AuditStatus.succeeded,
      result: 'yes',
    );
    final pending = await ws.audit.beginCall(run, name: 'never.finished');
    check(pending.isNotEmpty, 'seeded pending audit call');

    // --- Export refuses lossy projection without opt-in -------------
    try {
      await ws.snapshots.exportToFile(exportPath);
      throw StateError('lossy export should have been refused');
    } on EfsException catch (error) {
      stdout.writeln(
        '  ok  export without lossy refused (${error.code.name}): '
        '${error.message}',
      );
      check(error.code == EfsErrorCode.unsupportedFormat, 'refusal code');
    }
    check(!File(exportPath).existsSync(), 'no partial export left behind');

    final report = await ws.snapshots.exportToFile(exportPath, lossy: true);
    stdout.writeln(
      '  ok  lossy export: ${report.byteSize} bytes, '
      'digest=${report.digest.substring(0, 12)}…, omitted=${report.omitted}',
    );
    await efs.close();
    efs = null;

    // The SDK-dialect profile is fixture-gated, not silently wrong.
    final reopened = await Efs.open(dbPath);
    try {
      await _admin(reopened).snapshots.exportToFile(
        '${dir.path}/sdk.db',
        profile: ExportProfile.upstreamSdk04,
      );
      throw StateError('upstream-sdk export should be gated');
    } on EfsException catch (error) {
      check(
        error.code == EfsErrorCode.unsupported,
        'upstream-sdk-0.4 export gated (${error.message})',
      );
    }
    await reopened.close();

    // --- Import: validated reconstruction into a fresh workspace ----
    final (efs: imported, report: importReport) = await Efs.importDatabase(
      exportPath,
      importPath,
    );
    efs = imported;
    stdout.writeln(
      '  ok  import: inodes=${importReport.inodesImported} '
      'chunks=${importReport.chunksWritten} '
      'kv=${importReport.kvEntriesImported} '
      'auditImported=${importReport.auditRowsImported} '
      'auditSkippedPending=${importReport.auditRowsSkippedPending}',
    );
    final importedWs = _admin(imported);
    check(
      _bytesEqual(await importedWs.fs.readFile('/data.bin'), payload),
      'file bytes survived export/import',
    );
    check(
      await importedWs.fs.readLink('/data-link') == '/data.bin',
      'symlink survived',
    );
    check(
      (await importedWs.kv.get('plain'))?.value is Map &&
          ((await importedWs.kv.get('plain'))!.value! as Map)['answer'] == 42,
      'default KV survived',
    );
    check(
      await importedWs.namespace('scratch').get('blob') == null,
      'named-namespace KV was omitted (counted in the loss report)',
    );
    check(
      (await importedWs.doctor()).ok,
      'imported workspace passes deep doctor',
    );

    stdout.writeln('example 3: all checks passed');
  } finally {
    await efs?.close();
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  }
}
