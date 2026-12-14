// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

/// Phase 6 audit engine (plan §7): run/call lifecycle in the `efs_run`/
/// `efs_call` extension tables, exactly-once terminals, projection of
/// succeeded/failed calls into the portable insert-only `tool_calls`
/// table, seek-paginated timeline, and versioned NDJSON export.
///
/// Frozen semantics (ADR-0002):
///
/// * Every lifecycle write is one `BEGIN IMMEDIATE` transaction whose
///   audit seq is allocated from `efs_audit_order` in the same txn.
///   Audit writes do **not** bump `efs_space.revision` and write no
///   `efs_event` rows: the watch feed is the FS/KV invalidation feed,
///   and audit has its own seq-ordered timeline. (Inside a `WriteBatch`
///   the batch txn may still bump the revision for its FS/KV commands.)
/// * Terminal uniqueness is enforced by the engine (`conflict` on a
///   second terminal), backed by the PK/UNIQUE constraints.
/// * Projection (§7): succeeded/failed only. `duration_ms` uses the
///   upstream second formula — `(completed_at - started_at) * 1000`
///   over second-resolution timestamps, with `completed_at` clamped to
///   `started_at` when wall time went backwards between begin and
///   finish. The caller's actual elapsed (monotonic when available) is
///   preserved verbatim in `efs_call_end.elapsed_us`.
/// * Payloads are redacted + size-limited by the trusted
///   [AuditRedactionPolicy] *before* binding, so neither the extension
///   rows nor the portable projection ever hold raw secrets. Payloads
///   must be JSON-encodable (or `Uint8List`, stored base64-tagged);
///   errors may also be a [String] (stored as `{"message": ...}`) or an
///   [Exception]/[Error] (stored by its `toString()` message).
/// * Pending runs/calls stay pending across a clean close. Only when a
///   later owner acquires fencing — proving the former owner is gone —
///   does [AuditEngine.recoverInterruptedRuns] mark them `interrupted`.
///   `interrupted` never implies the external action did not run.
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import '../db/database.dart';
import '../db/system_database.dart';
import '../db/txn.dart';
import '../diagnostics.dart';
import '../errors.dart';
import '../workspace/workspace.dart' show Capability;
import 'audit.dart';

/// Maximum accepted `timeline` page size; larger is an [ArgumentError].
const int maxTimelineLimit = 1000;

/// Maximum UTF-8 byte length of an audit id (run/call).
const int maxAuditIdBytes = 256;

/// Maximum UTF-8 byte length of an agent/session/tool-name label.
const int maxAuditLabelBytes = 1024;

/// Depth cap for the audit JSON-shape validator (recursion guard).
const int _maxJsonDepth = 100;

/// Pending records interrupted per recovery transaction (bounded).
const int _recoveryBatch = 64;

/// Export rows read per batch (bounded).
const int _exportBatch = 100;

String _randomHex(int byteCount) {
  final random = Random.secure();
  final buffer = StringBuffer();
  for (var i = 0; i < byteCount; i++) {
    buffer.write(random.nextInt(256).toRadixString(16).padLeft(2, '0'));
  }
  return buffer.toString();
}

/// Validates an audit id: non-empty, no NUL, within [maxAuditIdBytes].
void validateAuditId(String value, String name) {
  if (value.isEmpty) {
    throw ArgumentError.value(value, name, 'must not be empty');
  }
  if (value.contains('\u0000')) {
    throw ArgumentError.value(value, name, 'must not contain NUL');
  }
  if (utf8.encode(value).length > maxAuditIdBytes) {
    throw ArgumentError.value(
      value,
      name,
      'exceeds $maxAuditIdBytes UTF-8 bytes',
    );
  }
}

/// Validates an agent/session/tool-name label (bounded, no NUL).
void validateAuditLabel(String value, String name) {
  if (value.isEmpty) {
    throw ArgumentError.value(value, name, 'must not be empty');
  }
  if (value.contains('\u0000')) {
    throw ArgumentError.value(value, name, 'must not contain NUL');
  }
  if (utf8.encode(value).length > maxAuditLabelBytes) {
    throw ArgumentError.value(
      value,
      name,
      'exceeds $maxAuditLabelBytes UTF-8 bytes',
    );
  }
}

void _validateJsonValue(Object? value, int depth) {
  if (depth > _maxJsonDepth) {
    throw ArgumentError.value(value, 'value', 'nesting exceeds $_maxJsonDepth');
  }
  switch (value) {
    case null || bool() || int() || String():
      return;
    case double():
      if (!value.isFinite) {
        throw ArgumentError.value(value, 'value', 'non-finite double');
      }
      return;
    case List():
      for (final element in value) {
        _validateJsonValue(element, depth + 1);
      }
      return;
    case Map():
      for (final entry in value.entries) {
        if (entry.key is! String) {
          throw ArgumentError.value(
            entry.key,
            'value',
            'map keys must be String',
          );
        }
        _validateJsonValue(entry.value, depth + 1);
      }
      return;
    default:
      throw ArgumentError.value(
        value,
        'value',
        'value must be JSON-encodable (null, bool, num, String, List, Map) '
            'or Uint8List bytes',
      );
  }
}

/// The audit engine over one [ManagedDatabase].
final class AuditEngine implements ToolAudit {
  /// Creates an engine. [ownerId] defaults to the database owner's id
  /// (the fencing identity — pending rows with any other owner_id are
  /// dead-owner rows at recovery time).
  AuditEngine(
    this._database, {
    AuditRedactionPolicy policy = const AuditRedactionPolicy(),
    String? ownerId,
    this._diagnostics,
  }) : _policy = policy,
       _ownerId = ownerId ?? _database.ownerId {
    if (policy.maxPayloadBytes < 0) {
      throw ArgumentError.value(
        policy.maxPayloadBytes,
        'auditRedaction.maxPayloadBytes',
        'must not be negative',
      );
    }
  }

  final ManagedDatabase _database;
  final AuditRedactionPolicy _policy;
  final String _ownerId;
  final EfsDiagnosticsCallback? _diagnostics;

  /// Monotonic clock for best-effort elapsed when the caller supplies
  /// none. Session-local only: after a reopen the true elapsed is
  /// unknowable and stored as null (projection still works via §7).
  final Stopwatch _mono = Stopwatch()..start();

  /// Call id -> monotonic microseconds at beginCall (this session).
  final Map<String, int> _callStartMonoUs = {};

  Database get _db => _database.database;

  /// The redaction policy this engine persists under.
  AuditRedactionPolicy get policy => _policy;

  void _ensureOpen() {
    if (_database.isClosed) {
      throw const EfsException(
        EfsErrorCode.cancelled,
        'operation on a closed workspace',
      );
    }
  }

  void _ensureWritable() {
    _ensureOpen();
    if (_database.info.readOnly) {
      throw const EfsException(
        EfsErrorCode.readOnly,
        'workspace was opened read-only',
      );
    }
  }

  // ---- payload encoding (pre-txn; trusted policy, ADR-0002) -----------

  /// Encodes one audit payload to redacted JSON text, or null when
  /// [value] is null. Oversized payloads become an omission marker.
  String? encodePayload(Object? value, {required bool isError}) {
    if (value == null) return null;
    final Object? normalized;
    if (isError && value is String) {
      normalized = {'message': value};
    } else if (isError && (value is Exception || value is Error)) {
      normalized = {'message': value.toString()};
    } else if (value is Uint8List) {
      normalized = value; // policy.redact tags binary as base64
    } else {
      _validateJsonValue(value, 0);
      normalized = value;
    }
    final String text;
    try {
      text = jsonEncode(_policy.redact(normalized));
    } on JsonUnsupportedObjectError {
      throw ArgumentError.value(value, 'value', 'value is not JSON-encodable');
    }
    if (utf8.encode(text).length > _policy.maxPayloadBytes) {
      return jsonEncode({
        'omitted': 'audit payload exceeds the configured size limit',
      });
    }
    return text;
  }

  /// Validates + encodes a call terminal's result/error by [status]:
  /// succeeded carries a result and no error (`"null"` when no result);
  /// failed carries an error (synthesized when absent) and no result;
  /// cancelled/interrupted carry an error only.
  ({String? resultJson, String? errorJson}) prepareCallTerminal(
    AuditStatus status,
    Object? result,
    Object? error,
  ) {
    switch (status) {
      case AuditStatus.succeeded:
        if (error != null) {
          throw ArgumentError('a succeeded call must not carry an error');
        }
        return (
          resultJson: encodePayload(result, isError: false) ?? 'null',
          errorJson: null,
        );
      case AuditStatus.failed:
        if (result != null) {
          throw ArgumentError('a failed call must not carry a result');
        }
        return (
          resultJson: null,
          errorJson:
              encodePayload(error, isError: true) ??
              jsonEncode({'message': 'call failed'}),
        );
      case AuditStatus.cancelled || AuditStatus.interrupted:
        if (result != null) {
          throw ArgumentError('a ${status.name} call must not carry a result');
        }
        return (
          resultJson: null,
          errorJson: encodePayload(error, isError: true),
        );
    }
  }

  /// Validates + encodes a run terminal's error by [status].
  String? prepareRunError(AuditStatus status, Object? error) {
    if (status == AuditStatus.succeeded && error != null) {
      throw ArgumentError('a succeeded run must not carry an error');
    }
    return encodePayload(error, isError: true) ??
        (status == AuditStatus.failed
            ? jsonEncode({'message': 'run failed'})
            : null);
  }

  // ---- txn-scoped applies (shared by standalone ops and batches) ------

  static int _allocSeq(Database db) {
    db.execute('INSERT INTO efs_audit_order DEFAULT VALUES');
    return db.lastInsertRowId;
  }

  static bool _exists(Database db, String sql, List<Object?> params) =>
      db.select(sql, params).isNotEmpty;

  /// Inserts a run-start row in [txn]; returns [id].
  String applyBeginRun(
    WriteTxn txn, {
    required String id,
    required String agentId,
    required String sessionId,
    String? parentRunId,
  }) {
    final db = txn.db;
    if (_exists(db, 'SELECT 1 FROM efs_run WHERE id = ?', [id])) {
      throw EfsException(
        EfsErrorCode.alreadyExists,
        'run id already exists',
        path: id,
      );
    }
    if (parentRunId != null) {
      if (!_exists(db, 'SELECT 1 FROM efs_run WHERE id = ?', [parentRunId])) {
        throw EfsException(
          EfsErrorCode.notFound,
          'parent run not found',
          path: parentRunId,
        );
      }
      if (_exists(db, 'SELECT 1 FROM efs_run_end WHERE run_id = ?', [
        parentRunId,
      ])) {
        throw const EfsException(
          EfsErrorCode.conflict,
          'parent run has already ended',
        );
      }
    }
    final seq = _allocSeq(db);
    db.execute(
      'INSERT INTO efs_run (id, owner_id, agent_id, session_id, parent_run_id, '
      'started_us, seq) VALUES (?, ?, ?, ?, ?, ?, ?)',
      [id, _ownerId, agentId, sessionId, parentRunId, txn.timeUs, seq],
    );
    return id;
  }

  /// Inserts a call-start row in [txn]; returns [id].
  String applyBeginCall(
    WriteTxn txn, {
    required String id,
    required String runId,
    required String name,
    String? paramsJson,
    String? parentCallId,
  }) {
    final db = txn.db;
    if (_exists(db, 'SELECT 1 FROM efs_call WHERE id = ?', [id])) {
      throw EfsException(
        EfsErrorCode.alreadyExists,
        'call id already exists',
        path: id,
      );
    }
    if (!_exists(db, 'SELECT 1 FROM efs_run WHERE id = ?', [runId])) {
      throw EfsException(
        EfsErrorCode.notFound,
        'run not found',
        path: runId,
      );
    }
    if (_exists(db, 'SELECT 1 FROM efs_run_end WHERE run_id = ?', [runId])) {
      throw const EfsException(
        EfsErrorCode.conflict,
        'run has already ended',
      );
    }
    if (parentCallId != null) {
      final parents = db.select('SELECT run_id FROM efs_call WHERE id = ?', [
        parentCallId,
      ]);
      if (parents.isEmpty) {
        throw EfsException(
          EfsErrorCode.notFound,
          'parent call not found',
          path: parentCallId,
        );
      }
      if (parents.first['run_id'] != runId) {
        throw ArgumentError.value(
          parentCallId,
          'parentCallId',
          'parent call belongs to a different run',
        );
      }
    }
    final seq = _allocSeq(db);
    db.execute(
      'INSERT INTO efs_call (id, run_id, parent_call_id, name, params_json, '
      'started_us, seq) VALUES (?, ?, ?, ?, ?, ?, ?)',
      [id, runId, parentCallId, name, paramsJson, txn.timeUs, seq],
    );
    _callStartMonoUs[id] = _mono.elapsedMicroseconds;
    return id;
  }

  /// The one textual error stored in a portable `tool_calls` row:
  /// the `message` of the redacted error object, else its JSON text.
  static String _portableErrorText(String errorJson) {
    try {
      final decoded = jsonDecode(errorJson);
      if (decoded is Map && decoded['message'] is String) {
        return decoded['message'] as String;
      }
    } on FormatException {
      // Fall through to the raw stored text.
    }
    return errorJson;
  }

  /// Inserts a call terminal in [txn] (assumes existence/uniqueness
  /// already checked). Projects succeeded/failed into `tool_calls`
  /// with the §7 second-formula duration clamp.
  void _insertCallEnd(
    WriteTxn txn, {
    required String callId,
    required int startedUs,
    required String? paramsJson,
    required AuditStatus status,
    required String? resultJson,
    required String? errorJson,
    int? elapsedUs,
  }) {
    final db = txn.db;
    int? portableId;
    if (status == AuditStatus.succeeded || status == AuditStatus.failed) {
      final startedSec = startedUs ~/ 1000000;
      var completedSec = txn.timeUs ~/ 1000000;
      if (completedSec < startedSec) completedSec = startedSec;
      final durationMs = (completedSec - startedSec) * 1000;
      db.execute(
        'INSERT INTO tool_calls'
        '(name, parameters, result, error, started_at, completed_at, duration_ms) '
        'VALUES (?, ?, ?, ?, ?, ?, ?)',
        [
          txn.db.select('SELECT name FROM efs_call WHERE id = ?', [
            callId,
          ]).first['name'],
          paramsJson,
          status == AuditStatus.succeeded ? resultJson : null,
          status == AuditStatus.failed ? _portableErrorText(errorJson!) : null,
          startedSec,
          completedSec,
          durationMs,
        ],
      );
      portableId = db.lastInsertRowId;
    }
    final seq = _allocSeq(db);
    db.execute(
      'INSERT INTO efs_call_end'
      '(call_id, status, ended_us, elapsed_us, result_json, error_json, '
      'usage_json, cost_minor_units, currency, portable_id, seq) '
      'VALUES (?, ?, ?, ?, ?, ?, NULL, NULL, NULL, ?, ?)',
      [
        callId,
        status.name,
        txn.timeUs,
        elapsedUs,
        resultJson,
        errorJson,
        portableId,
        seq,
      ],
    );
  }

  /// Commits a call terminal exactly once in [txn].
  void applyFinishCall(
    WriteTxn txn, {
    required String callId,
    required AuditStatus status,
    required String? resultJson,
    required String? errorJson,
    int? elapsedUs,
  }) {
    if (elapsedUs != null && elapsedUs < 0) {
      throw ArgumentError.value(elapsedUs, 'elapsed', 'must not be negative');
    }
    final db = txn.db;
    final calls = db.select(
      'SELECT started_us, params_json FROM efs_call WHERE id = ?',
      [callId],
    );
    if (calls.isEmpty) {
      throw EfsException(
        EfsErrorCode.notFound,
        'call not found',
        path: callId,
      );
    }
    if (_exists(db, 'SELECT 1 FROM efs_call_end WHERE call_id = ?', [callId])) {
      throw EfsException(
        EfsErrorCode.conflict,
        'call already has a terminal record',
        path: callId,
      );
    }
    final monoStart = _callStartMonoUs.remove(callId);
    final resolvedElapsed =
        elapsedUs ??
        (monoStart == null ? null : _mono.elapsedMicroseconds - monoStart);
    _insertCallEnd(
      txn,
      callId: callId,
      startedUs: calls.first['started_us'] as int,
      paramsJson: calls.first['params_json'] as String?,
      status: status,
      resultJson: resultJson,
      errorJson: errorJson,
      elapsedUs: (resolvedElapsed != null && resolvedElapsed < 0)
          ? null
          : resolvedElapsed,
    );
  }

  /// Commits a run terminal exactly once in [txn].
  void applyEndRun(
    WriteTxn txn, {
    required String runId,
    required AuditStatus status,
    String? errorJson,
  }) {
    final db = txn.db;
    if (!_exists(db, 'SELECT 1 FROM efs_run WHERE id = ?', [runId])) {
      throw EfsException(
        EfsErrorCode.notFound,
        'run not found',
        path: runId,
      );
    }
    if (_exists(db, 'SELECT 1 FROM efs_run_end WHERE run_id = ?', [runId])) {
      throw EfsException(
        EfsErrorCode.conflict,
        'run already has a terminal record',
        path: runId,
      );
    }
    final seq = _allocSeq(db);
    db.execute(
      'INSERT INTO efs_run_end (run_id, status, ended_us, error_json, seq) '
      'VALUES (?, ?, ?, ?, ?)',
      [runId, status.name, txn.timeUs, errorJson, seq],
    );
  }

  // ---- standalone lifecycle ops ----------------------------------------

  @override
  Future<String> beginRun({
    required String agentId,
    required String sessionId,
    String? parentRunId,
  }) async {
    _ensureWritable();
    validateAuditLabel(agentId, 'agentId');
    validateAuditLabel(sessionId, 'sessionId');
    if (parentRunId != null) validateAuditId(parentRunId, 'parentRunId');
    for (var attempt = 0; attempt < 3; attempt++) {
      final id = _randomHex(16);
      try {
        final created = runWriteTxn(
          _db,
          (txn) => applyBeginRun(
            txn,
            id: id,
            agentId: agentId,
            sessionId: sessionId,
            parentRunId: parentRunId,
          ),
        );
        return created;
      } on EfsException catch (e) {
        if (e.code != EfsErrorCode.alreadyExists || attempt == 2) rethrow;
      }
    }
    throw StateError('unreachable: beginRun retry loop');
  }

  @override
  Future<void> endRun(
    String runId, {
    required AuditStatus status,
    Object? error,
  }) async {
    _ensureWritable();
    validateAuditId(runId, 'runId');
    final errorJson = prepareRunError(status, error);
    runWriteTxn(
      _db,
      (txn) =>
          applyEndRun(txn, runId: runId, status: status, errorJson: errorJson),
    );
  }

  @override
  Future<String> beginCall(
    String runId, {
    required String name,
    Object? parameters,
    String? parentCallId,
  }) async {
    _ensureWritable();
    validateAuditId(runId, 'runId');
    validateAuditLabel(name, 'name');
    if (parentCallId != null) {
      validateAuditId(parentCallId, 'parentCallId');
    }
    final paramsJson = encodePayload(parameters, isError: false);
    for (var attempt = 0; attempt < 3; attempt++) {
      final id = _randomHex(16);
      try {
        final created = runWriteTxn(
          _db,
          (txn) => applyBeginCall(
            txn,
            id: id,
            runId: runId,
            name: name,
            paramsJson: paramsJson,
            parentCallId: parentCallId,
          ),
        );
        return created;
      } on EfsException catch (e) {
        if (e.code != EfsErrorCode.alreadyExists || attempt == 2) rethrow;
      }
    }
    throw StateError('unreachable: beginCall retry loop');
  }

  @override
  Future<void> finishCall(
    String callId, {
    required AuditStatus status,
    Object? result,
    Object? error,
    Duration? elapsed,
  }) async {
    _ensureWritable();
    validateAuditId(callId, 'callId');
    if (elapsed != null && elapsed.isNegative) {
      throw ArgumentError.value(elapsed, 'elapsed', 'must not be negative');
    }
    final payload = prepareCallTerminal(status, result, error);
    runWriteTxn(
      _db,
      (txn) => applyFinishCall(
        txn,
        callId: callId,
        status: status,
        resultJson: payload.resultJson,
        errorJson: payload.errorJson,
        elapsedUs: elapsed?.inMicroseconds,
      ),
    );
  }

  // ---- dead-owner recovery (Slice 1 fencing gates this) ----------------

  /// Marks pending calls/runs of *other* owners `interrupted`, in
  /// bounded transactions. Called by `Efs.open` after fencing proves
  /// this handle is the sole owner: every other owner_id is dead.
  /// Records are interrupted calls-first (their terminals precede their
  /// run's), then runs — plus any orphaned pending calls whose run
  /// already ended. No revision bump, no events; the audit timeline
  /// itself is the record. Idempotent: a second pass finds nothing.
  void recoverInterruptedRuns() {
    _ensureWritable();
    var total = 0;
    while (true) {
      final batch = runWriteTxn(_db, (txn) {
        final db = txn.db;
        var count = 0;
        final calls = db.select(
          'SELECT c.id AS id, c.started_us AS started_us, '
          'c.params_json AS params_json '
          'FROM efs_call c JOIN efs_run r ON r.id = c.run_id '
          'WHERE r.owner_id <> ? '
          'AND NOT EXISTS (SELECT 1 FROM efs_call_end e WHERE e.call_id = c.id) '
          'ORDER BY c.seq LIMIT ?',
          [_ownerId, _recoveryBatch],
        );
        for (final row in calls) {
          _insertCallEnd(
            txn,
            callId: row['id'] as String,
            startedUs: row['started_us'] as int,
            paramsJson: row['params_json'] as String?,
            status: AuditStatus.interrupted,
            resultJson: null,
            errorJson: null,
            elapsedUs: null,
          );
          _callStartMonoUs.remove(row['id']);
          count++;
        }
        final runs = db.select(
          'SELECT r.id AS id FROM efs_run r '
          'WHERE r.owner_id <> ? '
          'AND NOT EXISTS (SELECT 1 FROM efs_run_end e WHERE e.run_id = r.id) '
          'ORDER BY r.seq LIMIT ?',
          [_ownerId, _recoveryBatch],
        );
        for (final row in runs) {
          final seq = _allocSeq(db);
          db.execute(
            'INSERT INTO efs_run_end (run_id, status, ended_us, error_json, seq) '
            'VALUES (?, ?, ?, NULL, ?)',
            [row['id'], AuditStatus.interrupted.name, txn.timeUs, seq],
          );
          count++;
        }
        return count;
      });
      total += batch;
      if (batch == 0) break;
    }
    if (total > 0 && _diagnostics != null) {
      try {
        _diagnostics(
          DiagnosticLevel.warning,
          'interrupted $total pending audit record(s) from a dead owner',
        );
      } on Object {
        // Host callbacks must never break engine operation.
      }
    }
  }

  // ---- timeline ----------------------------------------------------------

  static const String _timelineUnion = '''
SELECT seq, kind, id, name, status, time_us, run_id, call_id FROM (
  SELECT r.seq AS seq, 'runStarted' AS kind, r.id AS id, NULL AS name,
         NULL AS status, r.started_us AS time_us, r.id AS run_id,
         NULL AS call_id
  FROM efs_run r
  UNION ALL
  SELECT e.seq, 'runEnded', e.run_id, NULL, e.status, e.ended_us, e.run_id, NULL
  FROM efs_run_end e
  UNION ALL
  SELECT c.seq, 'callStarted', c.id, c.name, NULL, c.started_us, c.run_id, c.id
  FROM efs_call c
  UNION ALL
  SELECT e.seq, 'callEnded', e.call_id, c.name, e.status, e.ended_us, c.run_id,
         e.call_id
  FROM efs_call_end e JOIN efs_call c ON c.id = e.call_id
)''';

  static TimelineKind _kindOf(String name) => switch (name) {
    'runStarted' => TimelineKind.runStarted,
    'runEnded' => TimelineKind.runEnded,
    'callStarted' => TimelineKind.callStarted,
    _ => TimelineKind.callEnded,
  };

  static AuditStatus? _statusOf(Object? name) => switch (name) {
    'succeeded' => AuditStatus.succeeded,
    'failed' => AuditStatus.failed,
    'cancelled' => AuditStatus.cancelled,
    'interrupted' => AuditStatus.interrupted,
    _ => null,
  };

  static String _encodeTimelineCursor(int highWaterSeq, int afterSeq) =>
      'v1.$highWaterSeq.$afterSeq';

  static ({int highWaterSeq, int afterSeq}) _decodeTimelineCursor(
    String cursor,
  ) {
    ArgumentError invalid() =>
        ArgumentError.value(cursor, 'cursor', 'invalid timeline cursor');
    final parts = cursor.split('.');
    if (parts.length != 3 || parts[0] != 'v1') throw invalid();
    final highWater = int.tryParse(parts[1]);
    final after = int.tryParse(parts[2]);
    if (highWater == null || after == null || highWater < 0 || after < 0) {
      throw invalid();
    }
    return (highWaterSeq: highWater, afterSeq: after);
  }

  @override
  Future<TimelinePage> timeline({
    String? cursor,
    int limit = 100,
    String? runId,
    String? name,
    AuditStatus? status,
  }) async {
    _ensureOpen();
    if (limit < 1 || limit > maxTimelineLimit) {
      throw ArgumentError.value(
        limit,
        'limit',
        'must be 1..$maxTimelineLimit',
      );
    }
    if (runId != null) validateAuditId(runId, 'runId');
    if (name != null) validateAuditLabel(name, 'name');
    final decoded = cursor == null ? null : _decodeTimelineCursor(cursor);
    return runReadTxn(_db, () {
      final int highWater;
      final int afterSeq;
      if (decoded == null) {
        final rows = _db.select(
          'SELECT COALESCE(MAX(seq), 0) AS hw FROM efs_audit_order',
        );
        highWater = rows.first['hw'] as int;
        afterSeq = 0;
      } else {
        highWater = decoded.highWaterSeq;
        afterSeq = decoded.afterSeq;
      }
      final rows = _db.select(
        '$_timelineUnion '
        'WHERE seq > ? AND seq <= ? '
        'AND (? IS NULL OR run_id = ?) '
        'AND (? IS NULL OR name = ?) '
        'AND (? IS NULL OR status = ?) '
        'ORDER BY seq LIMIT ?',
        [
          afterSeq,
          highWater,
          runId,
          runId,
          name,
          name,
          status?.name,
          status?.name,
          limit + 1,
        ],
      );
      final hasMore = rows.length > limit;
      final pageRows = hasMore ? rows.take(limit) : rows;
      final entries = [
        for (final row in pageRows)
          TimelineEntry(
            seq: row['seq'] as int,
            kind: _kindOf(row['kind'] as String),
            id: row['id'] as String,
            timeUs: row['time_us'] as int,
            name: row['name'] as String?,
            status: _statusOf(row['status']),
            runId: row['run_id'] as String?,
            callId: row['call_id'] as String?,
          ),
      ];
      return TimelinePage(
        entries: entries,
        nextCursor: hasMore
            ? _encodeTimelineCursor(highWater, entries.last.seq)
            : null,
        highWaterSeq: highWater,
      );
    });
  }

  // ---- export ------------------------------------------------------------

  static const String _exportUnion = '''
SELECT seq, kind, id, name, status, time_us, run_id, call_id, agent_id,
       session_id, parent_run_id, parent_call_id, params_json, result_json,
       error_json, elapsed_us, portable_id FROM (
  SELECT r.seq AS seq, 'runStarted' AS kind, r.id AS id, NULL AS name,
         NULL AS status, r.started_us AS time_us, r.id AS run_id,
         NULL AS call_id, r.agent_id AS agent_id, r.session_id AS session_id,
         r.parent_run_id AS parent_run_id, NULL AS parent_call_id,
         NULL AS params_json, NULL AS result_json, NULL AS error_json,
         NULL AS elapsed_us, NULL AS portable_id
  FROM efs_run r
  UNION ALL
  SELECT e.seq, 'runEnded', e.run_id, NULL, e.status, e.ended_us, e.run_id,
         NULL, NULL, NULL, NULL, NULL, NULL, NULL, e.error_json, NULL, NULL
  FROM efs_run_end e
  UNION ALL
  SELECT c.seq, 'callStarted', c.id, c.name, NULL, c.started_us, c.run_id,
         c.id, NULL, NULL, NULL, c.parent_call_id, c.params_json, NULL, NULL,
         NULL, NULL
  FROM efs_call c
  UNION ALL
  SELECT e.seq, 'callEnded', e.call_id, c.name, e.status, e.ended_us, c.run_id,
         e.call_id, NULL, NULL, NULL, NULL, NULL, e.result_json, e.error_json,
         e.elapsed_us, e.portable_id
  FROM efs_call_end e JOIN efs_call c ON c.id = e.call_id
)''';

  static Object? _decodePayload(Object? text) {
    if (text == null) return null;
    if (text is! String) {
      throw const EfsException(
        EfsErrorCode.corrupt,
        'audit payload has unexpected column type',
      );
    }
    try {
      return jsonDecode(text);
    } on FormatException {
      throw const EfsException(
        EfsErrorCode.corrupt,
        'audit payload is not valid JSON',
      );
    }
  }

  /// Versioned NDJSON export (`"v": 1` per line; the first line is a
  /// header pinning the captured high-water seq). 64-bit counters are
  /// decimal strings. Payloads were redacted before persistence, so the
  /// export re-emits exactly what was stored.
  @override
  Stream<String> export({int? afterSeq}) async* {
    _ensureOpen();
    final after0 = afterSeq ?? 0;
    if (after0 < 0) {
      throw ArgumentError.value(afterSeq, 'afterSeq', 'must not be negative');
    }
    final highWater = runReadTxn(_db, () {
      final rows = _db.select(
        'SELECT COALESCE(MAX(seq), 0) AS hw FROM efs_audit_order',
      );
      return rows.first['hw'] as int;
    });
    yield jsonEncode({
      'v': 1,
      'type': 'header',
      'highWaterSeq': '$highWater',
    });
    var after = after0;
    while (after < highWater) {
      final rows = runReadTxn(_db, () {
        return _db.select(
          '$_exportUnion WHERE seq > ? AND seq <= ? ORDER BY seq LIMIT ?',
          [after, highWater, _exportBatch],
        );
      });
      if (rows.isEmpty) break;
      for (final row in rows) {
        after = row['seq'] as int;
        final record = <String, Object?>{
          'v': 1,
          'kind': row['kind'],
          'seq': '${row['seq']}',
          'id': row['id'],
          'timeUs': '${row['time_us']}',
        };
        void put(String key, Object? value) {
          if (value != null) record[key] = value;
        }

        put('name', row['name']);
        put('status', row['status']);
        put('runId', row['run_id']);
        put('callId', row['call_id']);
        put('agentId', row['agent_id']);
        put('sessionId', row['session_id']);
        put('parentRunId', row['parent_run_id']);
        put('parentCallId', row['parent_call_id']);
        put('parameters', _decodePayload(row['params_json']));
        put('result', _decodePayload(row['result_json']));
        put('error', _decodePayload(row['error_json']));
        final elapsed = row['elapsed_us'];
        if (elapsed != null) record['elapsedUs'] = '$elapsed';
        final portable = row['portable_id'];
        if (portable != null) record['portableId'] = '$portable';
        yield jsonEncode(record);
      }
    }
  }
}

/// Capability-checking [ToolAudit] wrapper (mirrors the FS/KV pattern):
/// lifecycle writes require `Capability.audit`, timeline/export
/// require `Capability.read`.
final class CapabilityToolAudit implements ToolAudit {
  /// Creates a capability-checked audit view.
  CapabilityToolAudit(this._inner, this._require);

  final AuditEngine _inner;
  final void Function(Capability capability) _require;

  @override
  Future<String> beginRun({
    required String agentId,
    required String sessionId,
    String? parentRunId,
  }) async {
    _require(Capability.audit);
    return await _inner.beginRun(
      agentId: agentId,
      sessionId: sessionId,
      parentRunId: parentRunId,
    );
  }

  @override
  Future<void> endRun(
    String runId, {
    required AuditStatus status,
    Object? error,
  }) async {
    _require(Capability.audit);
    return await _inner.endRun(runId, status: status, error: error);
  }

  @override
  Future<String> beginCall(
    String runId, {
    required String name,
    Object? parameters,
    String? parentCallId,
  }) async {
    _require(Capability.audit);
    return await _inner.beginCall(
      runId,
      name: name,
      parameters: parameters,
      parentCallId: parentCallId,
    );
  }

  @override
  Future<void> finishCall(
    String callId, {
    required AuditStatus status,
    Object? result,
    Object? error,
    Duration? elapsed,
  }) async {
    _require(Capability.audit);
    return await _inner.finishCall(
      callId,
      status: status,
      result: result,
      error: error,
      elapsed: elapsed,
    );
  }

  @override
  Future<TimelinePage> timeline({
    String? cursor,
    int limit = 100,
    String? runId,
    String? name,
    AuditStatus? status,
  }) async {
    _require(Capability.read);
    return await _inner.timeline(
      cursor: cursor,
      limit: limit,
      runId: runId,
      name: name,
      status: status,
    );
  }

  @override
  Stream<String> export({int? afterSeq}) {
    _require(Capability.read);
    return _inner.export(afterSeq: afterSeq);
  }
}
