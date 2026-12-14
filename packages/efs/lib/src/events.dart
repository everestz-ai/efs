// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

/// Durable change-feed types (plan §5.2 `efs_event`, §7 watch contract).
///
/// Every observable mutation writes its `efs_event` rows inside the same
/// SQLite transaction as the change itself, so subscribers waking after
/// commit always re-read a consistent durable feed keyed by
/// `(epoch, seq)`.
library;

/// Domain of a change event (`efs_event.domain`).
enum ChangeDomain {
  /// Filesystem mutation (create/write/rename/unlink/…).
  fs,

  /// Key/value mutation.
  kv,

  /// Workspace-level lifecycle (restore, migration, quota change, …).
  workspace,
}

/// A resumable position in the durable event feed.
///
/// [seq] is the `efs_event.seq` high-water mark within [epoch]. A cursor
/// from another epoch, or older than retention (`efs_space.event_floor`),
/// yields `resyncRequired` rather than a partial feed.
final class EventCursor {
  /// Creates a cursor for [epoch] at event sequence [seq].
  const EventCursor({required this.epoch, required this.seq});

  /// Workspace generation this cursor belongs to.
  final String epoch;

  /// Last consumed `efs_event.seq` (0 = before the first retained event).
  final int seq;

  @override
  bool operator ==(Object other) =>
      other is EventCursor && other.epoch == epoch && other.seq == seq;

  @override
  int get hashCode => Object.hash(epoch, seq);

  @override
  String toString() => '$epoch@$seq';
}

/// One committed change. Rename is a single logical move event carrying
/// both [subject] and [destination]; recursive operations may emit a
/// bounded subtree invalidation instead of one event per file.
final class ChangeEvent {
  /// Creates a change event at [cursor].
  const ChangeEvent({
    required this.cursor,
    required this.timeUs,
    required this.domain,
    required this.kind,
    required this.txId,
    required this.ordinal,
    this.subject,
    this.destination,
    this.ino,
    this.callId,
  });

  /// Position of this event in the durable feed.
  final EventCursor cursor;

  /// Commit time, UTC microseconds since the epoch (`time_us`).
  final int timeUs;

  /// Which subsystem changed.
  final ChangeDomain domain;

  /// Operation kind, e.g. `fs.write`, `fs.rename`, `kv.set`, `workspace.restore`.
  final String kind;

  /// Transaction that committed the change (matches `efs_event.tx_id`).
  final String txId;

  /// Ordering of this event inside [txId] (`efs_event.ordinal`).
  final int ordinal;

  /// Virtual path (or KV key) primarily affected.
  final String? subject;

  /// Destination virtual path for moves/copies.
  final String? destination;

  /// Inode involved, when applicable. Historical numbers are descriptive
  /// only; the inode may already have been reclaimed.
  final int? ino;

  /// Tool call that caused the change, when attributed.
  final String? callId;

  @override
  bool operator ==(Object other) =>
      other is ChangeEvent &&
      other.cursor == cursor &&
      other.timeUs == timeUs &&
      other.domain == domain &&
      other.kind == kind &&
      other.txId == txId &&
      other.ordinal == ordinal &&
      other.subject == subject &&
      other.destination == destination &&
      other.ino == ino &&
      other.callId == callId;

  @override
  int get hashCode => Object.hash(
    cursor,
    timeUs,
    domain,
    kind,
    txId,
    ordinal,
    subject,
    destination,
    ino,
    callId,
  );

  @override
  String toString() =>
      'ChangeEvent($cursor, $kind, subject: $subject, tx: $txId#$ordinal)';
}

/// Optional subscription filter for `Workspace.watch` / `KvNamespace.watch`.
final class ChangeFilter {
  /// Creates a filter; null fields match everything in that dimension.
  const ChangeFilter({this.domain, this.subjectPrefix});

  /// Restrict to one domain, or all domains when null.
  final ChangeDomain? domain;

  /// Restrict to subjects starting with this virtual-path prefix / KV
  /// key prefix, or no prefix restriction when null.
  final String? subjectPrefix;
}
