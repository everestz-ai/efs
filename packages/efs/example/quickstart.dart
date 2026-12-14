// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

/// Minimal Efs quickstart (scaffold scope, Phase 1).
///
/// Creates a bare-mode workspace database in a temp file, prints its
/// identity, and cleans up. Filesystem/KV/audit operations arrive in
/// Phases 3-6; until then they throw `unsupported` naming their phase.
///
/// Run from `packages/efs`:
///
///     dart run example/quickstart.dart
library;

import 'dart:io';

import 'package:efs/efs.dart';

Future<void> main() async {
  final dir = Directory.systemTemp.createTempSync('efs_quickstart_');
  final path = '${dir.path}/agent.db';
  try {
    final efs = await Efs.open(
      path,
      const OpenOptions(
        create: true,
      ),
    );
    final info = efs.info;
    stdout.writeln('workspace : ${info.workspaceId}');
    stdout.writeln('epoch     : ${info.epoch}');
    stdout.writeln(
      'schema    : ${info.schemaVersion} (chunk ${info.chunkSize})',
    );
    stdout.writeln('profile   : ${info.profile}, revision ${info.revision}');

    final workspace = efs.workspace(
      WorkspaceGrant(
        workspaceId: info.workspaceId,
        capabilities: {Capability.admin},
      ),
    );
    stdout.writeln('revision  : ${workspace.revision}');
    await efs.close();
  } finally {
    dir.deleteSync(recursive: true);
  }
}
