// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

/// Tool-call audit contracts (plan §7).
///
/// Execution lifecycle lives in the `efs_run`/`efs_call` extension tables
/// (pending → terminal). Completed succeeded/failed calls are projected
/// into the portable insert-only `tool_calls` table inside the terminal
/// transaction so strict `spec-0.4` readers see exactly the rows the
/// specification requires; the SDK `status` dialect is a separate named
/// export profile (Phase 8), never written into managed databases.
///
/// Payloads are redacted by trusted configuration *before* persistence.
/// Audit rows are ordinary SQLite records — neither tamper-proof nor a
/// reproduction of external effects.
///
/// The Phase 6 engine (`src/audit/engine.dart`) implements this contract
/// directly on the managed connection. Redaction policy is trusted host
/// configuration supplied via `OpenOptions.auditRedaction` — never
/// agent-controlled input (decision frozen in ADR-0002).
library;

import 'dart:convert';
import 'dart:typed_data';

/// Keys whose values are replaced by [AuditRedactionPolicy.replacement]
/// by default (matched case-insensitively, exact key match).
const Set<String> defaultRedactedAuditKeys = {
  'password',
  'passwd',
  'secret',
  'clientsecret',
  'client_secret',
  'token',
  'accesstoken',
  'access_token',
  'refreshtoken',
  'refresh_token',
  'apikey',
  'api_key',
  'authorization',
  'auth',
  'credential',
  'credentials',
  'cookie',
  'set-cookie',
  'privatekey',
  'private_key',
};

/// Trusted redaction policy for audit payloads (plan §7/§12).
///
/// Supplied by the host via `OpenOptions.auditRedaction` at open time —
/// trusted configuration only, never agent input. Applied *before*
/// persistence (beginCall parameters, finishCall result/error, endRun
/// error) and therefore before any diagnostic logging of those values.
/// Audit payloads are ordinary SQLite records: redaction limits casual
/// secret retention, it does not make rows tamper-proof.
final class AuditRedactionPolicy {
  /// Creates a redaction policy.
  const AuditRedactionPolicy({
    this.redactedKeys = defaultRedactedAuditKeys,
    this.maxPayloadBytes = 16384,
    this.replacement = '[redacted]',
  });

  /// Map keys (case-insensitive exact match) whose values are replaced.
  /// Replaces [defaultRedactedAuditKeys] wholesale when overridden.
  final Set<String> redactedKeys;

  /// Maximum encoded JSON size retained per payload. Larger payloads
  /// persist as an omission marker (`{"omitted": ...}`) instead of the
  /// (redacted) value — including in the portable projection.
  final int maxPayloadBytes;

  /// Value substituted for a redacted entry.
  final String replacement;

  /// Whether [key] is treated as sensitive by this policy.
  bool redactsKey(String key) {
    final lowered = key.toLowerCase();
    return redactedKeys.any((candidate) => candidate.toLowerCase() == lowered);
  }

  /// Deep-transforms [value] for persistence: sensitive map values are
  /// replaced, nested maps/lists recurse, and byte values become
  /// `{"$binaryBase64": ...}` objects. Assumes JSON-shape validation
  /// already passed (see the audit engine).
  Object? redact(Object? value) {
    switch (value) {
      case Map():
        return <String, Object?>{
          for (final entry in value.entries)
            entry.key.toString(): redactsKey(entry.key.toString())
                ? replacement
                : redact(entry.value),
        };
      case Uint8List():
        return {'\$binaryBase64': base64Encode(value)};
      case List():
        return [for (final element in value) redact(element)];
      default:
        return value;
    }
  }
}

/// Terminal state of a run or call.
enum AuditStatus {
  /// Completed without error.
  succeeded,

  /// Completed with an error.
  failed,

  /// Cancelled before an outcome was known.
  cancelled,

  /// Owner process was lost; recorded only after ownership recovery
  /// proves the former owner is gone. Never implies the external action
  /// did not run.
  interrupted,
}

/// Kind of a [TimelineEntry] in the common audit sequence.
enum TimelineKind {
  /// A run started (`efs_run`).
  runStarted,

  /// A run ended (`efs_run_end`).
  runEnded,

  /// A call started (`efs_call`).
  callStarted,

  /// A call ended (`efs_call_end`).
  callEnded,
}

/// One row of the stable audit timeline, ordered by the common audit
/// sequence (`efs_audit_order.seq`).
final class TimelineEntry {
  /// Creates a timeline entry.
  const TimelineEntry({
    required this.seq,
    required this.kind,
    required this.id,
    required this.timeUs,
    this.name,
    this.status,
    this.runId,
    this.callId,
  });

  /// Position in the common audit sequence.
  final int seq;

  /// Which lifecycle record this is.
  final TimelineKind kind;

  /// Run or call id this entry describes.
  final String id;

  /// Call name, for call entries.
  final String? name;

  /// Terminal status, for end entries.
  final AuditStatus? status;

  /// UTC microseconds when the record was committed.
  final int timeUs;

  /// Owning run id for call entries; run id for run entries.
  final String? runId;

  /// Call id for call entries (same as [id]).
  final String? callId;
}

/// One seek-paginated timeline page. [highWaterSeq] is captured on the
/// first page of a session so later pages derive "pending as of
/// high-water" stably even if terminals arrive mid-query.
final class TimelinePage {
  /// Creates a page from [entries] (copied unmodifiable).
  TimelinePage({
    required List<TimelineEntry> entries,
    this.nextCursor,
    required this.highWaterSeq,
  }) : entries = List.unmodifiable(entries);

  /// Entries in this page, ordered by audit sequence.
  final List<TimelineEntry> entries;

  /// Opaque resume cursor, or null when exhausted.
  final String? nextCursor;

  /// Audit high-water mark captured for this pagination session.
  final int highWaterSeq;

  /// Whether more entries remain.
  bool get hasMore => nextCursor != null;
}

/// Run/call lifecycle and timeline surface.
abstract interface class ToolAudit {
  /// Commits a run-start record *before* dispatch and returns its id.
  /// The owner id defaults to the workspace owner identity.
  Future<String> beginRun({
    required String agentId,
    required String sessionId,
    String? parentRunId,
  });

  /// Commits the run terminal record exactly once. A second terminal
  /// transition for the same id is a `conflict` error.
  Future<void> endRun(
    String runId, {
    required AuditStatus status,
    Object? error,
  });

  /// Commits a call-start record (pending) inside [runId] and returns
  /// the call id. [parameters] is redacted before persistence.
  Future<String> beginCall(
    String runId, {
    required String name,
    Object? parameters,
    String? parentCallId,
  });

  /// Commits the call terminal record exactly once and, for
  /// succeeded/failed calls, projects the portable `tool_calls` row in
  /// the same transaction. [elapsed] is monotonic-clock duration;
  /// null when unknowable. Exactly one of [result]/[error] semantics is
  /// enforced by status (success carries no error).
  Future<void> finishCall(
    String callId, {
    required AuditStatus status,
    Object? result,
    Object? error,
    Duration? elapsed,
  });

  /// Seek-paginated timeline by audit sequence, with optional filters.
  Future<TimelinePage> timeline({
    String? cursor,
    int limit = 100,
    String? runId,
    String? name,
    AuditStatus? status,
  });

  /// Versioned NDJSON export of audit records after [afterSeq].
  /// Redaction policy applies; no arbitrary SQL is exposed.
  Stream<String> export({int? afterSeq});
}
