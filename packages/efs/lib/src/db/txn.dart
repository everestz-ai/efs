// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

/// Internal transaction primitives shared by every mutation engine
/// (FS, KV, audit, batches — plan §5.2 operation-txn rules).
///
/// One mutation entry point = one `BEGIN IMMEDIATE` transaction that
/// bumps `efs_space.revision` exactly once and writes its `efs_event`
/// rows before commit, so readers never see mixed content/metadata
/// state (invariant: atomicity by transaction). The scaffold runs on
/// the caller's isolate; the Phase 2 writer actor will move these same
/// helpers onto the writer isolate unchanged.
library;

import 'dart:convert';
import 'dart:math';

import '../errors.dart';
import '../events.dart';
import 'system_database.dart';

/// UTC microseconds since the epoch, sampled once per operation/txn.
int nowUs() => DateTime.now().toUtc().microsecondsSinceEpoch;

/// Converts [us] (UTC epoch microseconds) to a [DateTime] (UTC).
DateTime dateTimeFromUs(int us) =>
    DateTime.fromMicrosecondsSinceEpoch(us, isUtc: true);

/// Wraps a raw SQLite failure without leaking SQL/host detail, mirroring
/// `ManagedDatabase` bootstrap wrapping. The cause is retained for
/// diagnostics but excluded from [EfsException.toString].
EfsException ioErrorFrom(SqliteException error) => EfsException(
  EfsErrorCode.ioError,
  'SQLite operation failed (extended code ${error.extendedResultCode})',
  cause: error,
);

/// A random 32-hex-character transaction id.
String newTxId() {
  final random = Random.secure();
  final buffer = StringBuffer();
  for (var i = 0; i < 16; i++) {
    buffer.write(random.nextInt(256).toRadixString(16).padLeft(2, '0'));
  }
  return buffer.toString();
}

/// The `efs_space` singleton row as observed by one operation.
final class SpaceState {
  /// Creates a space snapshot.
  const SpaceState({
    required this.workspaceId,
    required this.epoch,
    required this.revision,
    required this.eventFloor,
  });

  /// Stable workspace identifier.
  final String workspaceId;

  /// Current generation epoch.
  final String epoch;

  /// Current committed workspace revision.
  final int revision;

  /// Highest pruned event seq; cursors below this need resync.
  final int eventFloor;
}

/// Reads the `efs_space` singleton. Caller owns any transaction.
SpaceState readSpace(Database db) {
  final rows = db.select(
    'SELECT workspace_id, epoch, revision, event_floor FROM efs_space '
    'WHERE singleton = 1',
  );
  if (rows.isEmpty) {
    throw const EfsException(EfsErrorCode.corrupt, 'efs_space row is missing');
  }
  final row = rows.first;
  final workspaceId = row['workspace_id'];
  final epoch = row['epoch'];
  final revision = row['revision'];
  final eventFloor = row['event_floor'];
  if (workspaceId is! String ||
      epoch is! String ||
      revision is! int ||
      eventFloor is! int) {
    throw const EfsException(
      EfsErrorCode.corrupt,
      'efs_space row has unexpected column types',
    );
  }
  return SpaceState(
    workspaceId: workspaceId,
    epoch: epoch,
    revision: revision,
    eventFloor: eventFloor,
  );
}

/// Throws `notFound` when no audit call [callId] exists. Used before
/// attributing events to a call so batches fail with a typed error
/// (and roll back) instead of a raw FK violation.
void assertAuditCallExists(Database db, String callId) {
  final rows = db.select('SELECT 1 FROM efs_call WHERE id = ?', [callId]);
  if (rows.isEmpty) {
    throw EfsException(
      EfsErrorCode.notFound,
      'audit call not found',
      path: callId,
    );
  }
}

/// Highest `efs_event.seq`, or 0 when the feed is empty.
int maxEventSeq(Database db) {
  final rows = db.select(
    'SELECT COALESCE(MAX(seq), 0) AS max_seq FROM efs_event',
  );
  final value = rows.first['max_seq'];
  return value is int ? value : 0;
}

/// One in-flight write transaction: sampled time, tx id, the single
/// revision bump, and ordinal-ordered event insertion.
final class WriteTxn {
  WriteTxn._(this.db, this.space, this.txId, this.timeUs);

  /// Raw connection (internal to the package).
  final Database db;

  /// Space state as read at transaction start (pre-bump revision).
  final SpaceState space;

  /// Transaction id stamped on every event row of this txn.
  final String txId;

  /// The one sampled time (UTC epoch microseconds) for the whole op:
  /// TTL evaluation, timestamps, and event times all use it (§7).
  final int timeUs;

  int _ordinal = 0;
  int? _revision;
  int _lastEventSeq = 0;

  /// Revision after this txn's bump, or the pre-txn revision if the txn
  /// made no mutation.
  int get revision => _revision ?? space.revision;

  /// Whether [bumpRevision] has run in this txn.
  bool get mutated => _revision != null;

  /// Last `efs_event.seq` written by this txn (0 if none).
  int get lastEventSeq => _lastEventSeq;

  /// Ordinal of the most recently inserted event in this txn
  /// (only meaningful right after [insertEvent]).
  int get lastEventOrdinal => _ordinal - 1;

  /// Records one call-attributed change summary in `efs_audit_change`
  /// (plan §5.2): the redacted, FK-stable companion to an attributed
  /// `efs_event`, keyed by (call, tx, event ordinal) so it survives
  /// event-feed pruning. [detailJson] must already be redacted/bounded.
  void recordAuditChange(String callId, int ordinal, String detailJson) {
    db.execute(
      'INSERT INTO efs_audit_change (call_id, tx_id, ordinal, detail_json) '
      'VALUES (?, ?, ?, ?)',
      [callId, txId, ordinal, detailJson],
    );
  }

  /// Convenience for [recordAuditChange] with a structured detail map
  /// (domain/kind/subject/destination/inode — never payloads).
  void recordAuditChangeDetail(
    String callId,
    int ordinal,
    Map<String, Object?> detail,
  ) {
    final trimmed = <String, Object?>{
      for (final entry in detail.entries)
        if (entry.value != null) entry.key: entry.value,
    };
    recordAuditChange(callId, ordinal, jsonEncode(trimmed));
  }

  /// Bumps `efs_space.revision` by one (idempotent within the txn) and
  /// returns the new revision. Every KV version token and event in this
  /// txn carries it, so two writes in one txn share a revision and no
  /// later write can reproduce an earlier token (ABA prevention, §7).
  int bumpRevision() {
    final existing = _revision;
    if (existing != null) return existing;
    db.execute(
      'UPDATE efs_space SET revision = revision + 1 WHERE singleton = 1',
    );
    final rows = db.select(
      'SELECT revision FROM efs_space WHERE singleton = 1',
    );
    final value = rows.first['revision'];
    if (value is! int) {
      throw const EfsException(
        EfsErrorCode.corrupt,
        'efs_space.revision has unexpected column type',
      );
    }
    _revision = value;
    return value;
  }

  /// Inserts one `efs_event` row in this txn and returns its seq.
  /// Callers must [bumpRevision] first so the mutation+event commit
  /// share one revision.
  int insertEvent({
    required ChangeDomain domain,
    required String kind,
    String? subject,
    String? destination,
    int? ino,
    String? callId,
  }) {
    if (_revision == null) {
      throw StateError('insertEvent requires bumpRevision first');
    }
    db.execute(
      'INSERT INTO efs_event'
      '(tx_id, ordinal, time_us, domain, kind, subject, destination, inode, call_id) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
      [
        txId,
        _ordinal++,
        timeUs,
        domain.name,
        kind,
        subject,
        destination,
        ino,
        callId,
      ],
    );
    final rows = db.select('SELECT last_insert_rowid() AS seq');
    final seq = rows.first['seq'];
    if (seq is! int) {
      throw const EfsException(
        EfsErrorCode.corrupt,
        'efs_event insert returned no seq',
      );
    }
    _lastEventSeq = seq;
    return seq;
  }
}

/// Runs [body] in one `BEGIN IMMEDIATE` transaction. Any throw rolls
/// back (including the revision bump and any events), so a failed op is
/// never partially visible. [SqliteException]s surface as sanitized
/// [EfsErrorCode.ioError].
T runWriteTxn<T>(Database db, T Function(WriteTxn txn) body) {
  try {
    db.execute('BEGIN IMMEDIATE');
  } on SqliteException catch (error) {
    throw ioErrorFrom(error);
  }
  try {
    final txn = WriteTxn._(db, readSpace(db), newTxId(), nowUs());
    final result = body(txn);
    db.execute('COMMIT');
    return result;
  } on SqliteException catch (error) {
    _rollbackQuietly(db);
    throw ioErrorFrom(error);
  } on Object {
    _rollbackQuietly(db);
    rethrow;
  }
}

/// Runs [body] inside one deferred read transaction so multi-statement
/// observations (space + feed rows) read one committed snapshot.
T runReadTxn<T>(Database db, T Function() body) {
  // sqlite3 exposes `autocommit`; never nest — if a caller already begun
  // a txn, its snapshot is the observation and we must not COMMIT it.
  if (!db.autocommit) return body();
  try {
    db.execute('BEGIN');
  } on SqliteException catch (error) {
    throw ioErrorFrom(error);
  }
  try {
    final result = body();
    db.execute('COMMIT');
    return result;
  } on SqliteException catch (error) {
    _rollbackQuietly(db);
    throw ioErrorFrom(error);
  } on Object {
    _rollbackQuietly(db);
    rethrow;
  }
}

void _rollbackQuietly(Database db) {
  try {
    db.execute('ROLLBACK');
  } on SqliteException {
    // Connection-level failure; the original error already propagates.
  }
}
