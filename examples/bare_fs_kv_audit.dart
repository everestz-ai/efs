// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

// Repo-root examples intentionally import the workspace member
// package; the root pubspec is a virtual workspace package.

/// Example 1 — bare-mode workspace: filesystem, KV, audit, atomic
/// FS+KV+audit batches, watch, bare snapshots/restore, and doctor.
///
/// Run from the repository root:
///
///     dart run examples/bare_fs_kv_audit.dart
///
/// Everything happens in a temp directory that is removed on exit.
/// Every step is checked: a failed expectation throws and the
/// process exits non-zero.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:efs/efs.dart';

void check(bool condition, String label) {
  if (!condition) throw StateError('check failed: $label');
  stdout.writeln('  ok  $label');
}

String _octal(int mode) =>
    '0${(mode & 0x1FF).toRadixString(8).padLeft(3, '0')}';

Future<void> main() async {
  final dir = Directory.systemTemp.createTempSync('efs_example1_');
  final dbPath = '${dir.path}/agent.db';
  final snapPath = '${dir.path}/agent.snapshot.db';
  final restoredPath = '${dir.path}/agent.restored.db';
  Efs? efs;
  try {
    efs = await Efs.open(dbPath, const OpenOptions(create: true));
    final ws = efs.workspace(
      WorkspaceGrant(
        workspaceId: efs.info.workspaceId,
        capabilities: {Capability.admin},
      ),
    );
    stdout.writeln(
      'workspace ${efs.info.workspaceId.substring(0, 8)}… '
      'profile=${efs.info.profile} schema=${efs.info.schemaVersion}',
    );

    // --- Filesystem: create, links, handle-pinned unlink ------------
    await ws.fs.mkdir('/notes');
    await ws.fs.writeFile('/notes/hello.txt', utf8.encode('hello efs'));
    await ws.fs.symlink('/notes/hello.txt', '/notes/link.txt');
    await ws.fs.link('/notes/hello.txt', '/notes/hard.txt');
    final handle = await ws.fs.openFile(
      '/notes/hello.txt',
      const OpenFileOptions(append: true),
    );
    await handle.append(utf8.encode(' + state'));
    await ws.fs.remove('/notes/hello.txt'); // unlink while open
    final pinned = await handle.readAt(0, 100);
    check(
      utf8.decode(pinned) == 'hello efs + state',
      'open handle keeps reading after unlink',
    );
    await handle.close();
    check(
      !await ws.fs.exists('/notes/hello.txt'),
      'unlinked path is gone once the handle closes',
    );
    stdout.writeln(
      '  ok  symlink -> ${await ws.fs.readLink('/notes/link.txt')} '
      '(dangles after unlink, which is legal)',
    );
    await ws.fs.writeFile('/notes/hello.txt', utf8.encode('v1'));
    final stat = await ws.fs.stat('/notes/link.txt');
    stdout.writeln(
      '  ok  stat through symlink: type=${stat.type.name} '
      'size=${stat.size} mode=${_octal(stat.mode)} ino=${stat.ino}',
    );
    final names = [
      for (final e in (await ws.fs.list('/notes')).entries) e.name,
    ];
    check(
      names.toSet().containsAll({'hard.txt', 'link.txt', 'hello.txt'}),
      'list /notes',
    );

    // --- KV: CAS, binary namespace, TTL ------------------------------
    await ws.kv.set('agent:name', 'demo');
    final entry = (await ws.kv.get('agent:name'))!;
    final swapped = await ws.kv.compareAndSwap(
      'agent:name',
      entry.version,
      'demo2',
    );
    check(swapped != null, 'KV compare-and-swap with fresh version');
    final stale = await ws.kv.compareAndSwap(
      'agent:name',
      entry.version,
      'stale',
    );
    check(stale == null, 'KV compare-and-swap with stale version refused');
    await ws
        .namespace('scratch')
        .set(
          'blob',
          Uint8List.fromList([0, 255, 7]),
        );
    final blob = await ws.namespace('scratch').get('blob');
    check(
      blob != null && (blob.value! as Uint8List).join(',') == '0,255,7',
      'binary KV in a named namespace',
    );
    await ws.kv.set(
      'session',
      'temp',
      ttl: const Duration(milliseconds: 60),
    );
    await Future<void>.delayed(const Duration(milliseconds: 90));
    check(await ws.kv.get('session') == null, 'expired TTL reads as absent');
    check(
      await ws.kv.sweepExpired() == 1,
      'sweepExpired reaps the expired row (kv.expired event)',
    );

    // --- Atomic batch: FS + KV + audit in one transaction ------------
    const batch = WriteBatch(
      commands: [
        AuditBeginRunCommand(id: 'run-ex1', agentId: 'demo', sessionId: 's1'),
        AuditBeginCallCommand(
          'run-ex1',
          name: 'note.write',
          id: 'call-ex1',
          parameters: {'path': '/notes/from-batch.txt', 'api_key': 'CANARY'},
        ),
        FsWriteFileCommand(
          '/notes/from-batch.txt',
          // 'batched' as bytes (const context: build via top-level below)
          _batchBytes,
          options: WriteFileOptions(createParents: true),
          callId: 'call-ex1',
        ),
        KvSetCommand('from-batch', 'yes', callId: 'call-ex1'),
        AuditFinishCallCommand(
          'call-ex1',
          status: AuditStatus.succeeded,
          result: {'ok': true},
        ),
        AuditEndRunCommand('run-ex1', status: AuditStatus.succeeded),
      ],
    );
    final commit = await ws.commit(batch, requestId: 'ex1-request-1');
    check(!commit.replayed, 'batch committed (revision ${commit.revision})');
    final replay = await ws.commit(batch, requestId: 'ex1-request-1');
    check(replay.replayed, 'same requestId replays the receipt, no re-apply');
    check(
      utf8.decode(await ws.fs.readFile('/notes/from-batch.txt')) == 'batched',
      'batch file written atomically with its audit terminal',
    );

    // --- Audit timeline + redacted export ----------------------------
    final page = await ws.audit.timeline();
    final names2 = [
      for (final e in page.entries) ?e.name,
    ];
    check(names2.contains('note.write'), 'timeline contains the batch call');
    final exportText = await ws.audit.export().join('\n');
    check(
      !exportText.contains('CANARY'),
      'audit export is redacted (api_key canary absent)',
    );

    // --- Watch: resumable event feed ----------------------------------
    final events = <ChangeEvent>[];
    final sub = ws
        .watch(EventCursor(epoch: ws.epoch, seq: 0))
        .listen(events.add);
    try {
      await ws.kv.set('watched', 1);
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (events.isEmpty && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    } finally {
      await sub.cancel();
    }
    check(events.isNotEmpty, 'watch delivered the kv.set event');
    stdout.writeln(
      '  ok  first events: ${events.take(2).map((e) => e.kind).join(', ')}',
    );

    // --- Bare snapshot + restore-to-new-file --------------------------
    final artifact = await ws.snapshots.createToFile(snapPath);
    stdout.writeln(
      '  ok  snapshot rev=${artifact.sourceRevision} '
      'auditSeq=${artifact.auditSeq} bytes=${artifact.byteSize} '
      'digest=${artifact.digest.substring(0, 12)}…',
    );
    await ws.fs.writeFile('/notes/hello.txt', utf8.encode('v2'));
    await ws.snapshots.restoreToFile(snapPath, restoredPath);
    final restored = await Efs.open(restoredPath);
    try {
      final restoredWs = restored.workspace(
        WorkspaceGrant(
          workspaceId: restored.info.workspaceId,
          capabilities: {Capability.admin},
        ),
      );
      check(
        utf8.decode(await restoredWs.fs.readFile('/notes/hello.txt')) == 'v1',
        'restored workspace rolled FS back to the snapshot',
      );
      final restoredNames = [
        for (final e in (await restoredWs.audit.timeline()).entries) ?e.name,
      ];
      check(
        restoredNames.contains('note.write'),
        'restored workspace preserved current audit history',
      );
    } finally {
      await restored.close();
    }

    // --- Doctor --------------------------------------------------------
    final report = await ws.doctor();
    check(report.ok, 'doctor deep verification is clean');

    stdout.writeln('example 1: all checks passed');
  } finally {
    await efs?.close();
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  }
}

/// Bytes for the const batch above (const-friendly top-level).
const _batchBytes = <int>[
  98, 97, 116, 99, 104, 101, 100, // 'batched'
];
