// Copyright 2026 the everestz

/// KV engine: default JSON namespace in the portable
/// `kv_store` (+ `efs_kv_meta` rev/expiry), named namespaces in
/// `efs_kv_extra` (JSON or binary per entry).
///
/// Semantics pinned here:
///
/// * Missing ≠ JSON `null`: [KvEntry] presence carries that distinction.
/// * One sampled time per op/txn (`WriteTxn.timeUs`): TTL expiry is
/// evaluated at that instant everywhere — reads treat expired as
/// absent before any sweeper runs, CAS against an expired entry only
/// matches a null ("absent") expectation, and `sweepExpired` is the
/// only path that emits `kv.expired` (no timer-at-expiry promise).
/// * Version token = `(epoch, workspace revision)`: every write txn
/// bumps the revision once, so delete+recreate can never reproduce
/// an old token (ABA prevention). Legacy `kv_store` rows without
/// `efs_kv_meta` read as revision 0 until next written.
/// * Values are bounded ([maxKvValueBytes]) and validated before any
/// write; binary (`Uint8List`) values are named-namespace only.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:efs/src/db/database.dart';
import 'package:efs/src/db/system_database.dart';
import 'package:efs/src/db/txn.dart';
import 'package:efs/src/errors.dart';
import 'package:efs/src/events.dart';
import 'package:efs/src/kv/kv.dart';
import 'package:efs/src/workspace/watch.dart';
import 'package:efs/src/workspace/workspace.dart' show Capability;

/// Validates a KV [key]: non-empty, no NUL, within [maxKvKeyBytes].
void validateKvKey(String key) {
  if (key.isEmpty) {
    throw ArgumentError.value(key, 'key', 'must not be empty');
  }
  if (key.contains('\u0000')) {
    throw ArgumentError.value(key, 'key', 'must not contain NUL');
  }
  if (utf8.encode(key).length > maxKvKeyBytes) {
    throw ArgumentError.value(
      key,
      'key',
      'exceeds $maxKvKeyBytes UTF-8 bytes',
    );
  }
}

/// Validates a namespace [name]: non-empty, no NUL, within bounds.
/// `default` is a legal name — it routes to the portable store.
void validateKvNamespace(String name) {
  if (name.isEmpty) {
    throw ArgumentError.value(name, 'namespace', 'must not be empty');
  }
  if (name.contains('\u0000')) {
    throw ArgumentError.value(name, 'namespace', 'must not contain NUL');
  }
  if (utf8.encode(name).length > maxKvNamespaceBytes) {
    throw ArgumentError.value(
      name,
      'namespace',
      'exceeds $maxKvNamespaceBytes UTF-8 bytes',
    );
  }
}

/// Resolves [ttl]/[expiresAt] against the op's sampled [nowUs].
/// Both given, or a non-positive [ttl], is an [ArgumentError].
int? resolveExpiresUs(int nowUs, Duration? ttl, DateTime? expiresAt) {
  if (ttl != null && expiresAt != null) {
    throw ArgumentError('pass either ttl or expiresAt, not both');
  }
  if (ttl != null) {
    if (ttl <= Duration.zero) {
      throw ArgumentError.value(ttl, 'ttl', 'must be positive');
    }
    return nowUs + ttl.inMicroseconds;
  }
  return expiresAt?.toUtc().microsecondsSinceEpoch;
}

/// Validates [ttl] positivity without a sampled time (pre-txn checks).
void validateTtl(Duration? ttl, DateTime? expiresAt) {
  if (ttl != null && expiresAt != null) {
    throw ArgumentError('pass either ttl or expiresAt, not both');
  }
  if (ttl != null && ttl <= Duration.zero) {
    throw ArgumentError.value(ttl, 'ttl', 'must be positive');
  }
}

/// Depth cap for the JSON-shape validator (validator recursion guard;
/// `jsonEncode` remains the final authority).
const int _maxJsonDepth = 100;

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
            'or, in named namespaces, Uint8List bytes',
      );
  }
}

/// A value after wire encoding: JSON text, or raw binary bytes.
final class EncodedKvValue {
  new _(this.encoding, this.jsonText, this.bytes);

  /// `json` or `binary` (`efs_kv_extra.encoding`).
  final String encoding;

  /// Encoded JSON text (JSON values only).
  final String? jsonText;

  /// Raw bytes (binary values only; a copy owned by this encoding).
  final Uint8List? bytes;

  /// Fresh value to hand back in a [KvEntry] (never aliases caller data).
  Object? get returnValue {
    if (encoding == 'binary') return Uint8List.fromList(bytes!);
    return jsonText == null ? null : jsonDecode(jsonText!);
  }

  /// Bytes to bind into a BLOB column.
  Uint8List get blobBytes => encoding == 'binary'
      ? bytes!
      : Uint8List.fromList(utf8.encode(jsonText!));
}

/// Encodes [value] for [namespace], validating key-independent shape:
/// binary only outside the default namespace, JSON shape + size caps.
EncodedKvValue encodeKvValue(String namespace, Object? value) {
  validateKvNamespace(namespace);
  if (value is Uint8List) {
    if (namespace == defaultKvNamespace) {
      throw ArgumentError.value(
        value,
        'value',
        'binary (Uint8List) values require a named namespace',
      );
    }
    if (value.length > maxKvValueBytes) {
      throw const EfsException(
        EfsErrorCode.quotaExceeded,
        'KV value exceeds $maxKvValueBytes bytes',
      );
    }
    return EncodedKvValue._('binary', null, Uint8List.fromList(value));
  }
  _validateJsonValue(value, 0);
  final String text;
  try {
    text = jsonEncode(value);
    // `jsonEncode` documents this error for non-JSON values; convert it
    // to the caller-facing argument error.
    // ignore: avoid_catching_errors
  } on JsonUnsupportedObjectError {
    throw ArgumentError.value(value, 'value', 'value is not JSON-encodable');
  }
  if (utf8.encode(text).length > maxKvValueBytes) {
    throw const EfsException(
      EfsErrorCode.quotaExceeded,
      'encoded KV value exceeds the size limit',
    );
  }
  return EncodedKvValue._('json', text, null);
}

/// Internal lookup result distinguishing physical absence from
/// present-but-expired (both read as absent, but delete/sweep/CAS
/// treat the physical row differently).
typedef KvLookup = ({KvEntry entry, bool expired});

/// The KV/batch storage engine over one [ManagedDatabase].
final class KvEngine {
  /// Creates a KV engine over one managed connection.
  new(this._database) : hub = WatchHub();

  final ManagedDatabase _database;

  /// Post-commit wake signal shared with [EventFeed] watch streams.
  final WatchHub hub;

  Database get _db => _database.database;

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

  // reads

  /// Live entry for ([namespace], [key]) at [nowUs], or null when
  /// absent/expired. Caller owns any transaction.
  KvEntry? lookupLive(
    Database db,
    String namespace,
    String key,
    int nowUs,
    String epoch,
  ) {
    final found = lookup(db, namespace, key, nowUs, epoch);
    return (found == null || found.expired) ? null : found.entry;
  }

  /// Physical lookup including expired rows (see [KvLookup]).
  KvLookup? lookup(
    Database db,
    String namespace,
    String key,
    int nowUs,
    String epoch,
  ) {
    if (namespace == defaultKvNamespace) {
      final rows = db.select(
        'SELECT k.value AS value, m.rev AS rev, m.expires_us AS expires_us '
        'FROM kv_store k LEFT JOIN efs_kv_meta m ON m.key = k.key '
        'WHERE k.key = ?',
        [key],
      );
      if (rows.isEmpty) return null;
      final row = rows.first;
      final expiresUs = row['expires_us'] as int?;
      final rev = (row['rev'] as int?) ?? 0;
      return (
        entry: KvEntry(
          key: key,
          value: _decodeJsonText(row['value'], key),
          version: KvVersion(epoch: epoch, revision: rev),
          expiresAt: expiresUs == null ? null : dateTimeFromUs(expiresUs),
        ),
        expired: expiresUs != null && expiresUs <= nowUs,
      );
    }
    final rows = db.select(
      'SELECT encoding, value, rev, expires_us FROM efs_kv_extra '
      'WHERE namespace = ? AND key = ?',
      [namespace, key],
    );
    if (rows.isEmpty) return null;
    final row = rows.first;
    final expiresUs = row['expires_us'] as int?;
    return (
      entry: KvEntry(
        key: key,
        value: _decodeExtraValue(row, key),
        version: KvVersion(epoch: epoch, revision: row['rev']! as int),
        expiresAt: expiresUs == null ? null : dateTimeFromUs(expiresUs),
      ),
      expired: expiresUs != null && expiresUs <= nowUs,
    );
  }

  Object? _decodeJsonText(Object? stored, String key) {
    if (stored is! String) {
      throw EfsException(
        EfsErrorCode.corrupt,
        'kv_store value for key is not text',
        path: key,
      );
    }
    try {
      return jsonDecode(stored);
    } on FormatException {
      throw EfsException(
        EfsErrorCode.corrupt,
        'kv_store value for key is not valid JSON',
        path: key,
      );
    }
  }

  Object? _decodeExtraValue(Row row, String key) {
    final blob = row['value'];
    if (blob is! List<int>) {
      throw EfsException(
        EfsErrorCode.corrupt,
        'KV value for key is not a blob',
        path: key,
      );
    }
    final encoding = row['encoding'];
    if (encoding == 'binary') return Uint8List.fromList(blob);
    if (encoding == 'json') {
      try {
        return jsonDecode(utf8.decode(blob));
      } on FormatException {
        throw EfsException(
          EfsErrorCode.corrupt,
          'KV value for key is not valid JSON',
          path: key,
        );
      }
    }
    throw EfsException(
      EfsErrorCode.corrupt,
      'KV value for key has unknown encoding',
      path: key,
    );
  }

  /// Standalone read: entry or null (absent/expired).
  KvEntry? get(String namespace, String key) {
    _ensureOpen();
    validateKvKey(key);
    return runReadTxn(_db, () {
      final space = readSpace(_db);
      return lookupLive(_db, namespace, key, nowUs(), space.epoch);
    });
  }

  /// Standalone keyset-paginated prefix listing (live entries only).
  KvPage list(
    String namespace, {
    String? prefix,
    String? cursor,
    int limit = 100,
  }) {
    _ensureOpen();
    if (limit < 1 || limit > maxKvListLimit) {
      throw ArgumentError.value(limit, 'limit', 'must be 1..$maxKvListLimit');
    }
    if (prefix != null && utf8.encode(prefix).length > maxKvKeyBytes) {
      throw ArgumentError.value(
        prefix,
        'prefix',
        'exceeds $maxKvKeyBytes UTF-8 bytes',
      );
    }
    final cursorKey = cursor == null ? null : decodeKvCursor(cursor);
    return runReadTxn(_db, () {
      final now = nowUs();
      final epoch = readSpace(_db).epoch;
      final List<KvEntry> entries;
      if (namespace == defaultKvNamespace) {
        final rows = _db.select(
          'SELECT k.key AS key, k.value AS value, m.rev AS rev, '
          'm.expires_us AS expires_us '
          'FROM kv_store k LEFT JOIN efs_kv_meta m ON m.key = k.key '
          'WHERE (m.expires_us IS NULL OR m.expires_us > ?) '
          'AND (? IS NULL OR substr(k.key, 1, length(?)) = ?) '
          'AND (? IS NULL OR k.key > ?) '
          'ORDER BY k.key COLLATE BINARY LIMIT ?',
          [now, prefix, prefix, prefix, cursorKey, cursorKey, limit + 1],
        );
        entries = [
          for (final row in rows)
            KvEntry(
              key: row['key']! as String,
              value: _decodeJsonText(row['value'], row['key']! as String),
              version: KvVersion(
                epoch: epoch,
                revision: (row['rev'] as int?) ?? 0,
              ),
              expiresAt: row['expires_us'] == null
                  ? null
                  : dateTimeFromUs(row['expires_us']! as int),
            ),
        ];
      } else {
        final rows = _db.select(
          'SELECT key, encoding, value, rev, expires_us FROM efs_kv_extra '
          'WHERE namespace = ? '
          'AND (expires_us IS NULL OR expires_us > ?) '
          'AND (? IS NULL OR substr(key, 1, length(?)) = ?) '
          'AND (? IS NULL OR key > ?) '
          'ORDER BY key COLLATE BINARY LIMIT ?',
          [
            namespace,
            now,
            prefix,
            prefix,
            prefix,
            cursorKey,
            cursorKey,
            limit + 1,
          ],
        );
        entries = [
          for (final row in rows)
            KvEntry(
              key: row['key']! as String,
              value: _decodeExtraValue(row, row['key']! as String),
              version: KvVersion(epoch: epoch, revision: row['rev']! as int),
              expiresAt: row['expires_us'] == null
                  ? null
                  : dateTimeFromUs(row['expires_us']! as int),
            ),
        ];
      }
      final hasMore = entries.length > limit;
      final page = hasMore ? entries.sublist(0, limit) : entries;
      return KvPage(
        entries: page,
        nextCursor: hasMore ? encodeKvCursor(page.last.key) : null,
      );
    });
  }

  // writes inside a caller transaction

  DateTime? _expiryDateTime(int? expiresUs) =>
      expiresUs == null ? null : dateTimeFromUs(expiresUs);

  /// Applies an upsert in [txn] (bumps revision, writes the event).
  /// With [callId] (batch attribution) the event is linked to that
  /// audit call and an `efs_audit_change` summary is recorded.
  KvEntry applySet(
    WriteTxn txn,
    String namespace,
    String key,
    EncodedKvValue encoded,
    int? expiresUs, {
    String kind = 'kv.set',
    String? callId,
  }) {
    if (callId != null) assertAuditCallExists(txn.db, callId);
    final newRevision = txn.bumpRevision();
    final nowSec = txn.timeUs ~/ 1000000;
    if (namespace == defaultKvNamespace) {
      txn.db.execute(
        'INSERT INTO kv_store(key, value, created_at, updated_at) '
        'VALUES (?, ?, ?, ?) '
        'ON CONFLICT(key) DO UPDATE SET '
        'value = excluded.value, updated_at = excluded.updated_at',
        [key, encoded.jsonText, nowSec, nowSec],
      );
      txn.db.execute(
        'INSERT INTO efs_kv_meta(key, rev, expires_us) VALUES (?, ?, ?) '
        'ON CONFLICT(key) DO UPDATE SET '
        'rev = excluded.rev, expires_us = excluded.expires_us',
        [key, newRevision, expiresUs],
      );
    } else {
      txn.db.execute(
        'INSERT INTO efs_kv_extra '
        '(namespace, key, encoding, value, rev, created_us, updated_us, '
        'expires_us) '
        'VALUES (?, ?, ?, ?, ?, ?, ?, ?) '
        'ON CONFLICT(namespace, key) DO UPDATE SET '
        'encoding = excluded.encoding, value = excluded.value, '
        'rev = excluded.rev, updated_us = excluded.updated_us, '
        'expires_us = excluded.expires_us',
        [
          namespace,
          key,
          encoded.encoding,
          encoded.blobBytes,
          newRevision,
          txn.timeUs,
          txn.timeUs,
          expiresUs,
        ],
      );
    }
    txn.insertEvent(
      domain: ChangeDomain.kv,
      kind: kind,
      subject: key,
      callId: callId,
    );
    if (callId != null) {
      txn.recordAuditChangeDetail(callId, txn.lastEventOrdinal, {
        'domain': 'kv',
        'kind': kind,
        'subject': key,
      });
    }
    return KvEntry(
      key: key,
      value: encoded.returnValue,
      version: KvVersion(epoch: txn.space.epoch, revision: newRevision),
      expiresAt: _expiryDateTime(expiresUs),
    );
  }

  /// Physically deletes ([namespace], [key]) in [txn].
  /// Returns whether a *live* entry was removed; an expired row is
  /// removed with a `kv.expired` event and reports false.
  bool applyDelete(
    WriteTxn txn,
    String namespace,
    String key, {
    String? callId,
  }) {
    if (callId != null) assertAuditCallExists(txn.db, callId);
    final found = lookup(txn.db, namespace, key, txn.timeUs, txn.space.epoch);
    if (found == null) return false;
    if (namespace == defaultKvNamespace) {
      // efs_kv_meta cascades from kv_store (FK ON DELETE CASCADE).
      txn.db.execute('DELETE FROM kv_store WHERE key = ?', [key]);
    } else {
      txn.db.execute(
        'DELETE FROM efs_kv_extra WHERE namespace = ? AND key = ?',
        [namespace, key],
      );
    }
    txn.bumpRevision();
    final kind = found.expired ? 'kv.expired' : 'kv.delete';
    txn.insertEvent(
      domain: ChangeDomain.kv,
      kind: kind,
      subject: key,
      callId: callId,
    );
    if (callId != null) {
      txn.recordAuditChangeDetail(callId, txn.lastEventOrdinal, {
        'domain': 'kv',
        'kind': kind,
        'subject': key,
      });
    }
    return !found.expired;
  }

  /// CAS in [txn]: writes only when the live version equals
  /// [expectedVersion] (null asserts absent-or-expired). Returns the
  /// written entry, or null on mismatch (no writes made).
  KvEntry? applyCas(
    WriteTxn txn,
    String namespace,
    String key,
    KvVersion? expectedVersion,
    EncodedKvValue encoded,
    int? expiresUs, {
    String? callId,
  }) {
    final live = lookupLive(
      txn.db,
      namespace,
      key,
      txn.timeUs,
      txn.space.epoch,
    );
    final matches = expectedVersion == null
        ? live == null
        : live != null && live.version == expectedVersion;
    if (!matches) return null;
    return applySet(
      txn,
      namespace,
      key,
      encoded,
      expiresUs,
      kind: 'kv.cas',
      callId: callId,
    );
  }

  // standalone writes (own transaction each)

  /// `set` in its own transaction; publishes a watch wake on commit.
  KvEntry set(
    String namespace,
    String key,
    Object? value, {
    Duration? ttl,
    DateTime? expiresAt,
  }) {
    _ensureWritable();
    validateKvKey(key);
    validateTtl(ttl, expiresAt);
    final encoded = encodeKvValue(namespace, value);
    final entry = runWriteTxn(_db, (txn) {
      final expiresUs = resolveExpiresUs(txn.timeUs, ttl, expiresAt);
      return applySet(txn, namespace, key, encoded, expiresUs);
    });
    hub.publish();
    return entry;
  }

  /// `delete` in its own transaction.
  bool delete(String namespace, String key) {
    _ensureWritable();
    validateKvKey(key);
    final removed = runWriteTxn(
      _db,
      (txn) => applyDelete(txn, namespace, key),
    );
    hub.publish();
    return removed;
  }

  /// `compareAndSwap` in its own transaction; null on mismatch.
  KvEntry? compareAndSwap(
    String namespace,
    String key,
    KvVersion? expectedVersion,
    Object? newValue, {
    Duration? ttl,
    DateTime? expiresAt,
  }) {
    _ensureWritable();
    validateKvKey(key);
    validateTtl(ttl, expiresAt);
    final encoded = encodeKvValue(namespace, newValue);
    final entry = runWriteTxn(_db, (txn) {
      final expiresUs = resolveExpiresUs(txn.timeUs, ttl, expiresAt);
      return applyCas(txn, namespace, key, expectedVersion, encoded, expiresUs);
    });
    hub.publish();
    return entry;
  }

  /// Removes up to [limit] expired entries of [namespace] in one txn,
  /// one `kv.expired` event per entry. Returns the count removed.
  int sweepExpired(String namespace, {int limit = 100}) {
    _ensureWritable();
    validateKvNamespace(namespace);
    if (limit < 1 || limit > 10000) {
      throw ArgumentError.value(limit, 'limit', 'must be 1..10000');
    }
    final count = runWriteTxn(_db, (txn) {
      final List<String> keys;
      if (namespace == defaultKvNamespace) {
        keys = [
          for (final row in txn.db.select(
            'SELECT k.key AS key FROM kv_store k '
            'JOIN efs_kv_meta m ON m.key = k.key '
            'WHERE m.expires_us IS NOT NULL AND m.expires_us <= ? '
            'ORDER BY k.key COLLATE BINARY LIMIT ?',
            [txn.timeUs, limit],
          ))
            row['key']! as String,
        ];
      } else {
        keys = [
          for (final row in txn.db.select(
            'SELECT key FROM efs_kv_extra '
            'WHERE namespace = ? AND expires_us IS NOT NULL '
            'AND expires_us <= ? '
            'ORDER BY key COLLATE BINARY LIMIT ?',
            [namespace, txn.timeUs, limit],
          ))
            row['key']! as String,
        ];
      }
      if (keys.isEmpty) return 0;
      txn.bumpRevision();
      for (final key in keys) {
        if (namespace == defaultKvNamespace) {
          txn.db.execute('DELETE FROM kv_store WHERE key = ?', [key]);
        } else {
          txn.db.execute(
            'DELETE FROM efs_kv_extra WHERE namespace = ? AND key = ?',
            [namespace, key],
          );
        }
        txn.insertEvent(
          domain: ChangeDomain.kv,
          kind: 'kv.expired',
          subject: key,
        );
      }
      return keys.length;
    });
    if (count > 0) hub.publish();
    return count;
  }
}

/// Encodes a keyset cursor (opaque to callers): `k1.` + base64url(UTF-8 key).
String encodeKvCursor(String lastKey) =>
    'k1.${base64Url.encode(utf8.encode(lastKey))}';

/// Decodes a cursor from [encodeKvCursor]; malformed input is an
/// [ArgumentError] (programmer error, not resync — cursors are opaque
/// page positions, not durable feed positions).
String decodeKvCursor(String cursor) {
  const prefix = 'k1.';
  if (!cursor.startsWith(prefix)) {
    throw ArgumentError.value(cursor, 'cursor', 'invalid KV list cursor');
  }
  try {
    final key = utf8.decode(base64Url.decode(cursor.substring(prefix.length)));
    validateKvKey(key);
    return key;
  } on FormatException {
    throw ArgumentError.value(cursor, 'cursor', 'invalid KV list cursor');
  }
}

/// [KvNamespace] implementation bound to a [KvEngine], a watch
/// [EventFeed], and the owning workspace's capability check.
final class KvNamespaceImpl implements KvNamespace {
  /// Creates a namespace view. [_requireCapability] throws
  /// `permissionDenied` when the bound grant lacks a capability.
  new(
    this._engine,
    this._feed,
    this._name,
    this._requireCapability,
  ) {
    validateKvNamespace(_name);
  }

  final KvEngine _engine;
  final EventFeed _feed;
  final String _name;
  final void Function(Capability capability) _requireCapability;

  @override
  String get name => _name;

  @override
  Future<KvEntry?> get(String key) async {
    _requireCapability(Capability.read);
    return _engine.get(_name, key);
  }

  @override
  Future<KvEntry> set(String key, Object? value, {Duration? ttl}) async {
    _requireCapability(Capability.mutate);
    return _engine.set(_name, key, value, ttl: ttl);
  }

  @override
  Future<bool> delete(String key) async {
    _requireCapability(Capability.mutate);
    return _engine.delete(_name, key);
  }

  @override
  Future<int> sweepExpired({int limit = 100}) async {
    _requireCapability(Capability.mutate);
    return _engine.sweepExpired(_name, limit: limit);
  }

  @override
  Future<KvPage> list({String? prefix, String? cursor, int limit = 100}) async {
    _requireCapability(Capability.read);
    return _engine.list(_name, prefix: prefix, cursor: cursor, limit: limit);
  }

  @override
  Future<KvEntry?> compareAndSwap(
    String key,
    KvVersion? expectedVersion,
    Object? newValue, {
    Duration? ttl,
  }) async {
    _requireCapability(Capability.mutate);
    return _engine.compareAndSwap(
      _name,
      key,
      expectedVersion,
      newValue,
      ttl: ttl,
    );
  }

  @override
  Stream<ChangeEvent> watch({EventCursor? since}) {
    _requireCapability(Capability.read);
    return _feed.watchKv(since: since);
  }
}
