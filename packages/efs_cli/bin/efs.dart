// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

/// Thin entrypoint trampoline for the `efs` executable.
/// All logic lives in `lib/src/` (dart-build-cli-app pattern):
/// exit codes are returned and assigned, `exit()` is never called in
/// normal flow, so async cleanup (closing databases) always runs.
library;

import 'dart:io';

import 'package:efs_cli/efs_cli.dart';

Future<void> main(List<String> args) async {
  exitCode = await runEfsCli(args);
}
