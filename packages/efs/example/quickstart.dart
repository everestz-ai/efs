// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

/// Minimal Efs quickstart.
///
/// Creates a bare-mode workspace database in a temp file, writes and
/// reads back a virtual file, stores and reads a KV entry, then cleans
/// up. Desktop platforms only; requires a system SQLite 3.53.0+ library.
///
/// Run from `packages/efs`:
///
///     dart run example/quickstart.dart
library;

import 'dart:convert';
import 'dart:io';

import 'package:efs/efs.dart';

Future<void> main() async {
  final dir = Directory.systemTemp.createTempSync('efs_quickstart_');
  try {
    final efs = await Efs.open(
      '${dir.path}/agent.db',
      const OpenOptions(create: true),
    );
    final workspace = efs.workspace(
      WorkspaceGrant(
        workspaceId: efs.info.workspaceId,
        capabilities: const {Capability.admin},
      ),
    );

    stdout.writeln('workspace : ${efs.info.workspaceId}');
    stdout.writeln(
      'schema    : ${efs.info.schemaVersion} '
      '(chunk ${efs.info.chunkSize})',
    );

    await workspace.fs.mkdir('/notes');
    await workspace.fs.writeFile(
      '/notes/todo.txt',
      utf8.encode('ship 0.1.0\n'),
    );
    final bytes = await workspace.fs.readFile('/notes/todo.txt');
    stdout.writeln('file      : ${utf8.decode(bytes).trim()}');

    await workspace.kv.set('agent/model', 'muse');
    final entry = await workspace.kv.get('agent/model');
    stdout.writeln('kv        : ${entry?.value}');

    await efs.close();
  } finally {
    dir.deleteSync(recursive: true);
  }
}
