// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

import 'dart:io';

import 'package:efs_cli/efs_cli.dart';
import 'package:test/test.dart';

/// Plan §13 single-source versioning guard: the pubspecs are the
/// source of truth; the compiled-in `efsVersion` must match both.
void main() {
  String pubspecVersion(String path) {
    final match = RegExp(
      r'^version:\s*(\S+)',
      multiLine: true,
    ).firstMatch(File(path).readAsStringSync());
    expect(match, isNotNull, reason: 'no version in $path');
    return match!.group(1)!;
  }

  test('efsVersion matches both package pubspecs', () {
    expect(efsVersion, pubspecVersion('pubspec.yaml'));
    expect(efsVersion, pubspecVersion('../efs/pubspec.yaml'));
  });
}
