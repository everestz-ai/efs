// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

/// Process exit codes (plan §8, sysexits.h conventions).
///
/// `0` success · `64` usage · `65` invalid/unsupported input data ·
/// `66` missing input/path · `70` internal · `73` destination creation ·
/// `74` I/O or integrity · `75` retryable busy/conflict ·
/// `77` permission · `78` config/unsupported platform · `130` interrupt.
/// Structured error codes (`EfsErrorCode.name`) are finer-grained than
/// these process codes; both are pinned by contract tests.
library;

import 'package:efs/efs.dart';

/// Success.
const int exitOk = 0;

/// Command-line usage error.
const int exitUsage = 64;

/// Invalid or unsupported input data.
const int exitData = 65;

/// Missing input file/path.
const int exitNoInput = 66;

/// Internal software error.
const int exitSoftware = 70;

/// Destination creation failed (e.g. init would overwrite).
const int exitCreate = 73;

/// I/O or integrity failure.
const int exitIo = 74;

/// Retryable busy/conflict/stale-state failure.
const int exitBusy = 75;

/// Permission denied.
const int exitPermission = 77;

/// Configuration error or unsupported feature/platform.
const int exitConfig = 78;

/// Interrupted by the user (SIGINT) where applicable.
const int exitInterrupt = 130;

/// Maps a core [EfsErrorCode] to the process exit code for the CLI.
int exitCodeForEfsError(EfsErrorCode code) => switch (code) {
  EfsErrorCode.notFound => exitNoInput,
  EfsErrorCode.alreadyExists => exitCreate,
  EfsErrorCode.invalidPath ||
  EfsErrorCode.unsupportedFormat ||
  EfsErrorCode.symlinkLoop ||
  EfsErrorCode.notDirectory ||
  EfsErrorCode.isDirectory ||
  EfsErrorCode.notEmpty => exitData,
  EfsErrorCode.permissionDenied || EfsErrorCode.readOnly => exitPermission,
  EfsErrorCode.quotaExceeded ||
  EfsErrorCode.conflict ||
  EfsErrorCode.busy ||
  EfsErrorCode.staleHandle ||
  EfsErrorCode.staleRead ||
  EfsErrorCode.resyncRequired => exitBusy,
  EfsErrorCode.cancelled => exitInterrupt,
  EfsErrorCode.outcomeUnknown ||
  EfsErrorCode.corrupt ||
  EfsErrorCode.ioError => exitIo,
  EfsErrorCode.unsupported => exitConfig,
};
