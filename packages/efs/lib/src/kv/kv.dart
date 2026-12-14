// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

/// Key/value contracts (plan §7).
///
/// The default namespace stores JSON values in the portable `kv_store`
/// table so it survives `spec-0.4` export. Named namespaces (Phase 5)
/// add binary values, TTL, and revisions via `efs_kv_extra`/`efs_kv_meta`
/// while keeping the same contract. A missing key is distinct from a
/// stored JSON `null`: [get] returns a [KvEntry] or null, never a bare
/// nullable value that conflates the two.
///
/// The Phase 5 engine (`src/kv/engine.dart`) implements this contract
/// directly on the managed connection: one write transaction per op,
/// one sampled time per op, events in the same txn (plan §7).
library;

import 'dart:typed_data';

import '../events.dart';

/// Name of the default (portable `kv_store`) namespace.
const String defaultKvNamespace = 'default';

/// Maximum UTF-8 byte length of a KV key. Longer keys are rejected with
/// [ArgumentError] (bounded-everything, plan §4 invariant 5).
const int maxKvKeyBytes = 1024;

/// Maximum encoded size of one KV value: UTF-8 JSON text in JSON
/// namespaces, raw bytes in binary entries. Larger values fail with
/// `quotaExceeded` before any write.
const int maxKvValueBytes = 1024 * 1024;

/// Maximum accepted `list` page size; larger limits are [ArgumentError].
const int maxKvListLimit = 1000;

/// Maximum UTF-8 byte length of a namespace name.
const int maxKvNamespaceBytes = 128;

/// Optimistic-concurrency version of a KV entry: `(epoch, revision)`.
///
/// Delete+recreate cannot satisfy an old token (ABA prevention, §7)
/// because the revision is monotonic per workspace.
final class KvVersion {
  /// Creates a version token.
  const KvVersion({required this.epoch, required this.revision});

  /// Workspace generation the revision belongs to.
  final String epoch;

  /// Monotonic workspace revision at which the entry was written.
  final int revision;

  @override
  bool operator ==(Object other) =>
      other is KvVersion && other.epoch == epoch && other.revision == revision;

  @override
  int get hashCode => Object.hash(epoch, revision);

  @override
  String toString() => '$epoch:$revision';
}

/// A KV entry with its version and expiry.
final class KvEntry {
  /// Creates a KV entry.
  const KvEntry({
    required this.key,
    required this.value,
    required this.version,
    this.expiresAt,
  });

  /// Entry key within its namespace.
  final String key;

  /// JSON value (`null`, bool, num, String, List, or Map with String
  /// keys), or a [Uint8List] copy for binary entries in named
  /// namespaces. Stored JSON `null` is represented by a non-null
  /// [KvEntry] with a null [value].
  final Object? value;

  /// Version token for CAS.
  final KvVersion version;

  /// Absolute expiry (UTC), or null for no expiry.
  final DateTime? expiresAt;

  /// Whether this entry is expired at [now] (reads treat expired as absent).
  bool isExpiredAt(DateTime now) =>
      expiresAt != null && !expiresAt!.isAfter(now);
}

/// One keyset-paginated KV listing page, ordered by key bytewise.
final class KvPage {
  /// Creates a page from [entries] (copied unmodifiable).
  KvPage({required List<KvEntry> entries, this.nextCursor})
    : entries = List.unmodifiable(entries);

  /// Entries in this page.
  final List<KvEntry> entries;

  /// Opaque resume cursor, or null when exhausted.
  final String? nextCursor;

  /// Whether more entries remain.
  bool get hasMore => nextCursor != null;
}

/// One namespace's KV surface.
abstract interface class KvNamespace {
  /// Namespace name; the default namespace is `"default"`.
  String get name;

  /// Entry for [key], or null if absent/expired. A stored JSON null
  /// returns an entry whose `value` is null.
  Future<KvEntry?> get(String key);

  /// Stores [value] with an optional [ttl] measured from the op's one
  /// sampled time. A non-positive [ttl] is an [ArgumentError]. In the
  /// default namespace [value] must be JSON-encodable; in named
  /// namespaces a [Uint8List] value is stored as binary and any other
  /// JSON-encodable value as JSON (missing ≠ JSON null, §7). Returns
  /// the entry with its new version token.
  Future<KvEntry> set(String key, Object? value, {Duration? ttl});

  /// Deletes [key]; returns whether a *live* entry was removed. An
  /// expired-but-unswept entry is treated as absent (returns false);
  /// deleting it still physically removes it and reports `expired`.
  Future<bool> delete(String key);

  /// Physically removes up to [limit] expired entries (one transaction,
  /// one `kv.expired` event per entry) and returns how many were
  /// removed. Reads never wait for the sweeper: expired entries are
  /// already invisible to get/list/CAS.
  Future<int> sweepExpired({int limit = 100});

  /// Keyset-paginated listing, optionally restricted to [prefix],
  /// ordered by key bytewise (UTF-8). Expired entries are excluded.
  Future<KvPage> list({String? prefix, String? cursor, int limit = 100});

  /// Compare-and-swap: writes [newValue] only if the current version
  /// equals [expectedVersion] (null asserts absent-or-expired; a
  /// non-null token against an expired entry never matches). Returns
  /// the written entry, or null on precondition mismatch — including
  /// a token from another epoch, or one minted before delete+recreate
  /// (ABA prevention, §7).
  Future<KvEntry?> compareAndSwap(
    String key,
    KvVersion? expectedVersion,
    Object? newValue, {
    Duration? ttl,
  });

  /// Resumable invalidation feed for this namespace. This is an
  /// invalidation signal, not a guaranteed timer at TTL expiry instants;
  /// re-read entries after each event.
  Stream<ChangeEvent> watch({EventCursor? since});
}
