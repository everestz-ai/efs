// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

/// Durable change-feed subscriptions (plan §7 watch): commit-ordered
/// `(epoch, seq)` cursors over `efs_event`, woken post-commit.
///
/// Delivery model: in-process commits publish a [WatchHub] wake; the
/// subscription loop then re-reads the durable feed in seq order (and
/// polls on a short tick as a fallback, which also surfaces events
/// committed through paths that do not signal the hub — e.g. a future
/// FS engine writer). Delivery is at-least-once across reconnects:
/// resume from the last seen cursor and dedupe by it. A cursor from
/// another epoch, or below `efs_space.event_floor`, fails the stream
/// with `resyncRequired`. Closing the workspace completes streams.
library;

import 'dart:async';

import '../db/database.dart';
import '../db/system_database.dart';
import '../db/txn.dart';
import '../errors.dart';
import '../events.dart';

/// Bounded poll batch per wake (bounded-everything, §4 invariant 5).
const int _watchBatchSize = 128;

/// Fallback poll tick when no hub wake arrives.
const Duration _watchTick = Duration(milliseconds: 25);

/// In-process post-commit wake signal. One pending completer at a time;
/// publishers after a commit complete it, waiters re-arm.
final class WatchHub {
  Completer<void>? _pending;

  /// Wakes any current waiter (extra wakes are harmless no-ops).
  void publish() {
    final pending = _pending;
    _pending = null;
    if (pending != null && !pending.isCompleted) pending.complete();
  }

  /// Waits for the next publish or [timeout] (poll fallback tick).
  Future<void> wait(Duration timeout) {
    final pending = _pending ??= Completer<void>();
    return pending.future.timeout(timeout, onTimeout: () {});
  }
}

/// Reads the durable `efs_event` feed as resumable streams.
final class EventFeed {
  /// Creates a feed over [database] woken by [hub].
  EventFeed(this._database, this._hub);

  final ManagedDatabase _database;
  final WatchHub _hub;

  Database get _db => _database.database;

  /// Workspace-wide feed from [cursor] (see library doc for semantics).
  Stream<ChangeEvent> watch(EventCursor cursor, {ChangeFilter? filter}) {
    return _stream(cursor, (event) {
      if (filter == null) return true;
      final domain = filter.domain;
      if (domain != null && event.domain != domain) return false;
      final prefix = filter.subjectPrefix;
      if (prefix != null) {
        final subject = event.subject;
        if (subject == null || !subject.startsWith(prefix)) return false;
      }
      return true;
    });
  }

  /// KV-namespace invalidation feed. [since] null starts at the current
  /// high-water (live only); otherwise replays from that cursor.
  ///
  /// Note: `efs_event` (schema v1, plan §5.2) has no namespace column,
  /// so a named-namespace feed may include invalidations from other KV
  /// namespaces (all `domain == kv`, subject = the key in *its*
  /// namespace). Treat events as hints and re-read your keys — the
  /// documented §7 contract.
  Stream<ChangeEvent> watchKv({EventCursor? since}) {
    return _stream(since, (event) => event.domain == ChangeDomain.kv);
  }

  /// Controller-backed stream (not `async*`): cancellation of an idle
  /// `async*` generator is only delivered at its next `yield`, which a
  /// quiet watch feed may not reach for arbitrarily long — subscribers
  /// must be able to unsubscribe promptly. The loop here checks a
  /// cancel flag every tick (≤ [_watchTick]) and stops.
  Stream<ChangeEvent> _stream(
    EventCursor? start,
    bool Function(ChangeEvent event) accept,
  ) {
    var cancelled = false;
    late final StreamController<ChangeEvent> controller;
    controller = StreamController<ChangeEvent>(
      onListen: () {
        // The loop drives the controller and reports failures as
        // stream errors instead of completing this future.
        unawaited(_run(controller, start, accept, () => cancelled));
      },
      onCancel: () {
        cancelled = true;
      },
    );
    return controller.stream;
  }

  Future<void> _run(
    StreamController<ChangeEvent> controller,
    EventCursor? start,
    bool Function(ChangeEvent event) accept,
    bool Function() isCancelled,
  ) async {
    try {
      final EventCursor effective;
      if (start != null) {
        effective = start;
      } else {
        // Live-only: start at the current high-water mark.
        effective = runReadTxn(_db, () {
          final space = readSpace(_db);
          return EventCursor(epoch: space.epoch, seq: maxEventSeq(_db));
        });
      }
      var seq = effective.seq;
      final epoch = effective.epoch;
      while (!isCancelled()) {
        if (_database.isClosed) break;
        final events = runReadTxn(_db, () {
          final space = readSpace(_db);
          if (space.epoch != epoch || seq < space.eventFloor) {
            throw const EfsException(
              EfsErrorCode.resyncRequired,
              'event cursor is from another epoch or older than retention; '
              'resync required',
            );
          }
          final rows = _db.select(
            'SELECT seq, tx_id, ordinal, time_us, domain, kind, subject, '
            'destination, inode, call_id FROM efs_event '
            'WHERE seq > ? ORDER BY seq LIMIT ?',
            [seq, _watchBatchSize],
          );
          return [for (final row in rows) _rowToEvent(row, space.epoch)];
        });
        for (final event in events) {
          seq = event.cursor.seq;
          if (isCancelled()) return;
          // Respect listener backpressure: don't buffer unboundedly
          // behind a paused subscription.
          while (controller.isPaused && !isCancelled()) {
            await _hub.wait(_watchTick);
          }
          if (isCancelled()) return;
          if (accept(event)) controller.add(event);
        }
        if (events.length < _watchBatchSize && !isCancelled()) {
          await _hub.wait(_watchTick);
        }
      }
    } on Object catch (error) {
      if (!isCancelled() && !controller.isClosed) {
        controller.addError(error);
      }
      return;
    }
    if (!isCancelled() && !controller.isClosed) {
      await controller.close();
    }
  }

  ChangeEvent _rowToEvent(Row row, String epoch) {
    final domainName = row['domain'];
    final domain = switch (domainName) {
      'fs' => ChangeDomain.fs,
      'kv' => ChangeDomain.kv,
      'workspace' => ChangeDomain.workspace,
      _ => throw EfsException(
        EfsErrorCode.corrupt,
        'efs_event row has unknown domain',
      ),
    };
    return ChangeEvent(
      cursor: EventCursor(epoch: epoch, seq: row['seq'] as int),
      timeUs: row['time_us'] as int,
      domain: domain,
      kind: row['kind'] as String,
      txId: row['tx_id'] as String,
      ordinal: row['ordinal'] as int,
      subject: row['subject'] as String?,
      destination: row['destination'] as String?,
      ino: row['inode'] as int?,
      callId: row['call_id'] as String?,
    );
  }
}
