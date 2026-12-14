// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

// Repo-root examples intentionally import the workspace member
// package; the root pubspec is a virtual workspace package.

/// Example 2 — managed repository: catalog snapshots, COW checkout
/// forks (no content copy), branch writes, diff, and gc.
///
/// Run from the repository root:
///
///     dart run examples/managed_snapshots_cow.dart
///
/// Everything happens in a temp repository removed on exit.
library;

import 'dart:convert';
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
  final dir = Directory.systemTemp.createTempSync('efs_example2_');
  final repoPath = '${dir.path}/repo';
  final handles = <Future<void> Function()>[];
  try {
    // --- Source workspace + catalog snapshot ------------------------
    final src = await Efs.openWorkspace(
      repoPath,
      'alpha',
      const OpenOptions(create: true),
    );
    handles.add(src.close);
    final ws = _admin(src);
    final payload = Uint8List.fromList(
      List.generate(256 * 1024, (i) => i % 251),
    );
    await ws.fs.writeFile('/big.bin', payload);
    await ws.fs.writeFile('/small.txt', utf8.encode('abcdefghij'));
    await ws.kv.set('config', {'retries': 3});
    final info = await ws.snapshots.create('s1');
    stdout.writeln(
      'snapshot s1: ${info.byteSize} bytes, '
      'digest=${info.digest.substring(0, 12)}…',
    );

    // --- COW fork: reads resolve through the sealed base ------------
    final fork = await ws.snapshots.checkout(info.id, workspaceName: 'beta');
    handles.add(fork.close);
    check(
      _bytesEqual(await fork.fs.readFile('/big.bin'), payload),
      'fork reads inherited content',
    );
    final genSizes =
        Directory('$repoPath/generations')
            .listSync()
            .whereType<File>()
            .where((f) => f.path.endsWith('.db'))
            .map((f) => f.lengthSync())
            .toList()
          ..sort();
    stdout.writeln(
      '  ok  generation main-file sizes (branch+source): $genSizes '
      'vs snapshot ${info.byteSize}',
    );
    // The branch generation was VACUUMed after stripping chunks, so
    // its main file is metadata-only. (The source main file also
    // looks small here: its payload still sits in the -wal sidecar
    // until checkpoint/close.)
    check(
      genSizes.first < info.byteSize,
      'branch generation main file is smaller than the full snapshot',
    );

    // Partial write materializes only the touched chunk; the source
    // workspace is untouched.
    final bigHandle = await fork.fs.openFile('/big.bin');
    await bigHandle.writeAt(0, utf8.encode('HEAD'));
    await bigHandle.close();
    check(
      (await fork.fs.readFile('/big.bin')).sublist(0, 4).join() ==
          utf8.encode('HEAD').join(),
      'fork partial write visible in fork',
    );
    check(
      (await ws.fs.readFile('/big.bin'))[0] == payload[0],
      'source content unchanged by fork write',
    );

    // Truncate clips inheritance: re-expansion reads zeros.
    final small = await fork.fs.openFile('/small.txt');
    await small.truncate(4);
    await small.truncate(10);
    final regrown = await small.readAt(0, 10);
    check(
      regrown.join(',') == '97,98,99,100,0,0,0,0,0,0',
      'truncate+regrow: tail is zeros, not resurrected base bytes',
    );
    await small.close();

    // --- Diff on the fork (HEAD write + small.txt) --------------------
    final diff = await fork.snapshots.diff(info.id);
    final changed = [
      for (final e in diff.entries) '${e.change.name} ${e.path}',
    ];
    stdout.writeln('  ok  diff vs s1: ${changed.join('; ')}');
    check(
      diff.entries.any((e) => e.path == '/big.bin' && e.contentChanged),
      'diff flags /big.bin content change',
    );

    // --- Snapshot of the branch flattens to dense ---------------------
    final flat = await fork.snapshots.create('flat');
    final view = await fork.snapshots.openView(flat.id);
    handles.add(view.close);
    final flatBytes = await view.fs.readFile('/big.bin');
    check(
      flatBytes.sublist(0, 4).join() == utf8.encode('HEAD').join() &&
          flatBytes.length == payload.length,
      'flattened branch snapshot carries the merged view',
    );

    // --- Restore + gc on the source -----------------------------------
    await ws.fs.writeFile('/big.bin', utf8.encode('overwritten'));
    await ws.snapshots.restore(info.id);
    final restoredWs = _admin(src);
    check(
      _bytesEqual(await restoredWs.fs.readFile('/big.bin'), payload),
      'catalog restore rolled the workspace back (new generation)',
    );
    final dry = await restoredWs.snapshots.gc(dryRun: true);
    stdout.writeln(
      '  ok  gc dry-run: retired=${dry.generationsRetired} '
      'candidates=${dry.candidateFilesDeleted} '
      'pinned-kept=${dry.pinnedSnapshotsKept}',
    );
    final applied = await restoredWs.snapshots.gc();
    check(applied.generationsRetired >= 1, 'gc retired the old generation');

    stdout.writeln('example 2: all checks passed');
  } finally {
    for (final close in handles.reversed) {
      await close();
    }
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  }
}
