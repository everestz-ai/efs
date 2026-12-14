// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

/// CLI version string. The pubspecs are the source of truth (plan §13
/// single-source versioning); `test/version_test.dart` fails CI if this
/// constant drifts from either package's `pubspec.yaml` `version:`.
library;

/// Current efs version (without the `efs ` prefix used in `--version`).
const String efsVersion = '0.1.0';
