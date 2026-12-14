// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

/// CLI output routing (plan §8 machine interface).
///
/// Data goes to stdout; diagnostics and human-readable errors go to
/// stderr. With `--json`, data (and the single structured error
/// envelope) is JSON on stdout while diagnostics remain on stderr.
/// Raw byte streams and machine envelopes are mutually exclusive —
/// commands that stream bytes refuse `--json` (Phase 3+).
///
/// Sinks are injectable so command tests run in-memory in milliseconds.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Output sink for CLI commands.
final class CliOutput {
  /// Creates output writing to stdout/stderr, or the given sinks.
  ///
  /// [writeBytes]/[readStdin] carry raw byte streams (`cat`/`write`);
  /// they are injectable so binary round-trips test in-memory.
  CliOutput({
    void Function(String line)? writeOut,
    void Function(String line)? writeError,
    void Function(List<int> bytes)? writeBytes,
    Stream<Uint8List> Function()? readStdin,
  }) : _writeOut = writeOut ?? stdout.writeln,
       _writeError = writeError ?? stderr.writeln,
       _writeBytes = writeBytes ?? stdout.add,
       _readStdin = readStdin ?? (() => stdin.cast<Uint8List>());

  final void Function(String line) _writeOut;
  final void Function(String line) _writeError;
  final void Function(List<int> bytes) _writeBytes;
  final Stream<Uint8List> Function() _readStdin;

  /// Writes raw bytes to stdout with no added newline (`cat`).
  void bytes(List<int> data) => _writeBytes(data);

  /// The stdin byte stream (`write`).
  Stream<Uint8List> get stdinBytes => _readStdin();

  /// Whether `--json` machine mode is active for this invocation.
  bool json = false;

  /// Writes one data line to stdout.
  void data(String line) => _writeOut(line);

  /// Writes one diagnostic line to stderr.
  void diagnostic(String line) => _writeError(line);

  /// Writes [value] as one JSON object line to stdout.
  void jsonObject(Map<String, Object?> value) => _writeOut(jsonEncode(value));

  /// Reports an error: a structured envelope on stdout in JSON mode,
  /// otherwise a human-readable line on stderr. The process exit code is
  /// decided by the caller (see `exit_codes.dart`).
  void error({required String code, required String message}) {
    if (json) {
      jsonObject({
        'schemaVersion': 1,
        'error': {'code': code, 'message': message},
      });
    } else {
      _writeError('efs: $message');
    }
  }
}
