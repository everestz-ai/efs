// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

/// Child-process fixture for the ownership tests (`ownership_test.dart`):
/// opens a workspace, signals readiness through a file, then hangs until
/// the parent kills it — simulating abrupt owner death (no close).
///
/// Modes:
/// * `hold`  — own the database and hang.
/// * `stage` — hang mid-`replaceFileStream` with a persisted stage row.
/// * `run`   — hang with a pending audit run/call (Slice 2 recovery).
library;

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:efs/efs.dart';

Future<void> main(List<String> args) async {
  final mode = args[0];
  final dbPath = args[1];
  final readyPath = args[2];

  final efs = await Efs.open(dbPath, const OpenOptions(create: true));
  final ws = efs.workspace(
    WorkspaceGrant(
      workspaceId: efs.info.workspaceId,
      capabilities: {Capability.admin},
    ),
  );

  switch (mode) {
    case 'hold':
      break;
    case 'stage':
      await ws.fs.writeFile('/keep', Uint8List.fromList([65]));
      // ignore: close_sinks -- intentionally left open; the process is killed
      final controller = StreamController<Uint8List>();
      unawaited(ws.fs.replaceFileStream('/staged.txt', controller.stream));
      controller.add(Uint8List.fromList([66, 67, 68]));
      // Let the stage insert + first window commit before signalling.
      await Future<void>.delayed(const Duration(seconds: 1));
      break;
    case 'run':
      final runId = await ws.audit.beginRun(agentId: 'child', sessionId: 's1');
      await ws.audit.beginCall(runId, name: 'child.call');
      break;
    default:
      throw ArgumentError('unknown mode: $mode');
  }

  File(readyPath).writeAsStringSync('ready');
  // Hang until killed; the OS must release the owner lock for us.
  await Future<void>.delayed(const Duration(minutes: 10));
}
