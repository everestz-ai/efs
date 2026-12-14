// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

/// Efs command-line interface library.
///
/// The executable surface is `bin/efs.dart` (thin trampoline); this
/// barrel exposes the in-memory runner and output/exit-code plumbing
/// for embedding and tests. Command implementations live under
/// `lib/src/` and are internal to this package.
library;

export 'src/exit_codes.dart';
export 'src/output.dart';
export 'src/runner.dart';
export 'src/version.dart';
