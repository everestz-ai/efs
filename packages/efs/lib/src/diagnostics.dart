// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

/// Structured diagnostics hook for the engine.
///
/// The core library never prints. Hosts that want logs supply an
/// [EfsDiagnosticsCallback] via `OpenOptions.diagnostics`; the CLI may
/// adapt this to `package:logging`. Messages are pre-sanitized by the
/// engine (no host paths, SQL, credentials, or payloads) — redaction of
/// audit payloads happens before persistence, per plan §7/§12.
library;

/// Severity of a diagnostic emitted by the engine.
enum DiagnosticLevel {
  /// Fine-grained tracing (off by default in hosts).
  trace,

  /// Developer-level progress detail.
  debug,

  /// Normal operational milestones (open/close, checkpoint boundaries).
  info,

  /// Recoverable anomalies (retry succeeded, sweeper reaped a stage).
  warning,

  /// Failures that did not abort the operation (e.g. interrupted run
  /// recorded during owner recovery).
  error,
}

/// Synchronous diagnostics sink.
///
/// Implementations must be cheap and must not throw; the Phase 2 actor
/// isolates hosts from faulty callbacks by guarding invocation.
typedef EfsDiagnosticsCallback = void Function(
  DiagnosticLevel level,
  String message,
);
