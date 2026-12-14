// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

/// `Workspace.commit` engine (plan §8): preconditions first, then
/// commands in order, all in one writer transaction — any failure rolls
/// back commands, revision bump, and events together.
///
/// Idempotency: with a request id, the batch fingerprint + result are
/// stored in `efs_request_receipt` in the same txn. Same id + same
/// fingerprint replays the stored [CommitResult]; same id + different
/// fingerprint is `conflict`; an expired receipt is replaced and the
/// batch re-executes (retry resolution is bounded, never exactly-once).
library;

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../audit/audit.dart';
import '../audit/engine.dart';
import '../db/database.dart';
import '../db/system_database.dart';
import '../db/txn.dart';
import '../errors.dart';
import '../fs/engine.dart';
import '../fs/path.dart';
import '../fs/resolver.dart';
import '../fs/types.dart';
import '../kv/engine.dart';
import '../kv/kv.dart';
import 'workspace.dart';

/// A command after pre-txn validation (encoding, keys, TTL shape), so
/// the applying transaction only does bound-parameter SQL.
sealed class _PreparedCommand {
  const _PreparedCommand();
}

final class _PreparedSet extends _PreparedCommand {
  const _PreparedSet(
    this.namespace,
    this.key,
    this.encoded,
    this.ttl,
    this.expiresAt,
    this.callId,
  );
  final String namespace;
  final String key;
  final EncodedKvValue encoded;
  final Duration? ttl;
  final DateTime? expiresAt;
  final String? callId;
}

final class _PreparedDelete extends _PreparedCommand {
  const _PreparedDelete(
    this.namespace,
    this.key,
    this.expectedVersion,
    this.callId,
  );
  final String namespace;
  final String key;
  final KvVersion? expectedVersion;
  final String? callId;
}

final class _PreparedCas extends _PreparedCommand {
  const _PreparedCas(
    this.namespace,
    this.key,
    this.expectedVersion,
    this.encoded,
    this.ttl,
    this.expiresAt,
    this.callId,
  );
  final String namespace;
  final String key;
  final KvVersion? expectedVersion;
  final EncodedKvValue encoded;
  final Duration? ttl;
  final DateTime? expiresAt;
  final String? callId;
}

final class _PreparedFsWrite extends _PreparedCommand {
  const _PreparedFsWrite(
    this.parsed,
    this.path,
    this.bytes,
    this.options,
    this.callId,
  );
  final VirtualPath parsed;
  final String path;
  final Uint8List bytes;
  final WriteFileOptions options;
  final String? callId;
}

final class _PreparedFsMkdir extends _PreparedCommand {
  const _PreparedFsMkdir(
    this.parsed,
    this.path,
    this.parents,
    this.mode,
    this.callId,
  );
  final VirtualPath parsed;
  final String path;
  final bool parents;
  final int mode;
  final String? callId;
}

final class _PreparedFsRemove extends _PreparedCommand {
  const _PreparedFsRemove(this.parsed, this.path, this.recursive, this.callId);
  final VirtualPath parsed;
  final String path;
  final bool recursive;
  final String? callId;
}

final class _PreparedFsRename extends _PreparedCommand {
  const _PreparedFsRename(
    this.src,
    this.dst,
    this.source,
    this.destination,
    this.callId,
  );
  final VirtualPath src;
  final VirtualPath dst;
  final String source;
  final String destination;
  final String? callId;
}

final class _PreparedFsCopy extends _PreparedCommand {
  const _PreparedFsCopy(
    this.src,
    this.dst,
    this.source,
    this.destination,
    this.recursive,
    this.callId,
  );
  final VirtualPath src;
  final VirtualPath dst;
  final String source;
  final String destination;
  final bool recursive;
  final String? callId;
}

final class _PreparedFsLink extends _PreparedCommand {
  const _PreparedFsLink(
    this.src,
    this.dst,
    this.source,
    this.destination,
    this.callId,
  );
  final VirtualPath src;
  final VirtualPath dst;
  final String source;
  final String destination;
  final String? callId;
}

final class _PreparedFsSymlink extends _PreparedCommand {
  const _PreparedFsSymlink(this.parsed, this.path, this.target, this.callId);
  final VirtualPath parsed;
  final String path;
  final String target;
  final String? callId;
}

final class _PreparedFsSetMetadata extends _PreparedCommand {
  const _PreparedFsSetMetadata(
    this.parsed,
    this.path,
    this.update,
    this.callId,
  );
  final VirtualPath parsed;
  final String path;
  final MetadataUpdate update;
  final String? callId;
}

final class _PreparedAuditBeginRun extends _PreparedCommand {
  const _PreparedAuditBeginRun(
    this.id,
    this.agentId,
    this.sessionId,
    this.parentRunId,
  );
  final String id;
  final String agentId;
  final String sessionId;
  final String? parentRunId;
}

final class _PreparedAuditBeginCall extends _PreparedCommand {
  const _PreparedAuditBeginCall(
    this.id,
    this.runId,
    this.name,
    this.paramsJson,
    this.parentCallId,
  );
  final String id;
  final String runId;
  final String name;
  final String? paramsJson;
  final String? parentCallId;
}

final class _PreparedAuditFinishCall extends _PreparedCommand {
  const _PreparedAuditFinishCall(
    this.callId,
    this.status,
    this.resultJson,
    this.errorJson,
    this.elapsedUs,
  );
  final String callId;
  final AuditStatus status;
  final String? resultJson;
  final String? errorJson;
  final int? elapsedUs;
}

final class _PreparedAuditEndRun extends _PreparedCommand {
  const _PreparedAuditEndRun(this.runId, this.status, this.errorJson);
  final String runId;
  final AuditStatus status;
  final String? errorJson;
}

String _newAuditId() {
  final random = Random.secure();
  final buffer = StringBuffer();
  for (var i = 0; i < 16; i++) {
    buffer.write(random.nextInt(256).toRadixString(16).padLeft(2, '0'));
  }
  return buffer.toString();
}

void _validateCallId(String? callId) {
  if (callId != null) validateAuditId(callId, 'callId');
}

/// Executes [WriteBatch]es over one [ManagedDatabase] via the KV, FS,
/// and audit engines' txn-scoped `apply*` methods — one transaction
/// for the whole batch (FS + KV + audit + events + receipt).
final class BatchEngine {
  BatchEngine(this._database, this._kv, this._fs, this._audit);

  final ManagedDatabase _database;
  final KvEngine _kv;
  final FsEngine _fs;
  final AuditEngine _audit;

  Database get _db => _database.database;

  /// Applies [batch] atomically. Capability checks are the caller's
  /// (workspace impl); closed/read-only are enforced here.
  CommitResult commit(WriteBatch batch, {String? requestId}) {
    if (_database.isClosed) {
      throw const EfsException(
        EfsErrorCode.cancelled,
        'operation on a closed workspace',
      );
    }
    if (batch.commands.isNotEmpty && _database.info.readOnly) {
      throw const EfsException(
        EfsErrorCode.readOnly,
        'workspace was opened read-only',
      );
    }
    if (requestId != null && requestId.isEmpty) {
      throw ArgumentError.value(requestId, 'requestId', 'must not be empty');
    }
    final prepared = [for (final command in batch.commands) _prepare(command)];
    final fingerprint = requestId == null ? null : _fingerprint(batch);

    final result = runWriteTxn(_db, (txn) {
      if (requestId != null) {
        final replayed = _receiptReplay(txn, requestId, fingerprint!);
        if (replayed != null) return replayed;
      }
      _checkPreconditions(txn, batch.preconditions);
      for (final command in prepared) {
        _apply(txn, command);
      }
      final commit = CommitResult(
        txId: txn.txId,
        revision: txn.revision,
        lastEventSeq: txn.lastEventSeq,
      );
      if (requestId != null) {
        _storeReceipt(txn, requestId, fingerprint!, commit);
      }
      return commit;
    });
    _kv.hub.publish();
    return result;
  }

  _PreparedCommand _prepare(BatchCommand command) => switch (command) {
    KvSetCommand(
      :final namespace,
      :final key,
      :final value,
      :final ttl,
      :final expiresAt,
      :final callId,
    ) =>
      _preparedSet(namespace, key, value, ttl, expiresAt, callId),
    KvDeleteCommand(
      :final namespace,
      :final key,
      :final expectedVersion,
      :final callId,
    ) =>
      _preparedDelete(namespace, key, expectedVersion, callId),
    KvCompareAndSwapCommand(
      :final namespace,
      :final key,
      :final expectedVersion,
      :final newValue,
      :final ttl,
      :final expiresAt,
      :final callId,
    ) =>
      _preparedCas(
        namespace,
        key,
        expectedVersion,
        newValue,
        ttl,
        expiresAt,
        callId,
      ),
    FsWriteFileCommand(
      :final path,
      :final bytes,
      :final options,
      :final callId,
    ) =>
      _preparedFsWrite(path, bytes, options, callId),
    FsMkdirCommand(:final path, :final parents, :final mode, :final callId) =>
      _preparedFsMkdir(path, parents, mode, callId),
    FsRemoveCommand(:final path, :final recursive, :final callId) =>
      _preparedFsRemove(path, recursive, callId),
    FsRenameCommand(:final source, :final destination, :final callId) =>
      _preparedFsRename(source, destination, callId),
    FsCopyCommand(
      :final source,
      :final destination,
      :final recursive,
      :final callId,
    ) =>
      _preparedFsCopy(source, destination, recursive, callId),
    FsLinkCommand(:final source, :final destination, :final callId) =>
      _preparedFsLink(source, destination, callId),
    FsSymlinkCommand(:final target, :final path, :final callId) =>
      _preparedFsSymlink(target, path, callId),
    FsSetMetadataCommand(:final path, :final update, :final callId) =>
      _preparedFsSetMetadata(path, update, callId),
    AuditBeginRunCommand(
      :final id,
      :final agentId,
      :final sessionId,
      :final parentRunId,
    ) =>
      _preparedAuditBeginRun(id, agentId, sessionId, parentRunId),
    AuditBeginCallCommand(
      :final id,
      :final runId,
      :final name,
      :final parameters,
      :final parentCallId,
    ) =>
      _preparedAuditBeginCall(id, runId, name, parameters, parentCallId),
    AuditFinishCallCommand(
      :final callId,
      :final status,
      :final result,
      :final error,
      :final elapsed,
    ) =>
      _preparedAuditFinishCall(callId, status, result, error, elapsed),
    AuditEndRunCommand(:final runId, :final status, :final error) =>
      _preparedAuditEndRun(runId, status, error),
  };

  _PreparedCommand _preparedSet(
    String namespace,
    String key,
    Object? value,
    Duration? ttl,
    DateTime? expiresAt,
    String? callId,
  ) {
    validateKvNamespace(namespace);
    validateKvKey(key);
    validateTtl(ttl, expiresAt);
    _validateCallId(callId);
    return _PreparedSet(
      namespace,
      key,
      encodeKvValue(namespace, value),
      ttl,
      expiresAt,
      callId,
    );
  }

  _PreparedCommand _preparedDelete(
    String namespace,
    String key,
    KvVersion? expectedVersion,
    String? callId,
  ) {
    validateKvNamespace(namespace);
    validateKvKey(key);
    _validateCallId(callId);
    return _PreparedDelete(namespace, key, expectedVersion, callId);
  }

  _PreparedCommand _preparedCas(
    String namespace,
    String key,
    KvVersion? expectedVersion,
    Object? newValue,
    Duration? ttl,
    DateTime? expiresAt,
    String? callId,
  ) {
    validateKvNamespace(namespace);
    validateKvKey(key);
    validateTtl(ttl, expiresAt);
    _validateCallId(callId);
    return _PreparedCas(
      namespace,
      key,
      expectedVersion,
      encodeKvValue(namespace, newValue),
      ttl,
      expiresAt,
      callId,
    );
  }

  _PreparedCommand _preparedFsWrite(
    String path,
    List<int> bytes,
    WriteFileOptions options,
    String? callId,
  ) {
    _validateCallId(callId);
    if (bytes.length > maxFileSizeBytes) {
      throw const EfsException(
        EfsErrorCode.quotaExceeded,
        'file size limit exceeded',
      );
    }
    return _PreparedFsWrite(
      VirtualPath.parse(path),
      path,
      Uint8List.fromList(bytes),
      options,
      callId,
    );
  }

  _PreparedCommand _preparedFsMkdir(
    String path,
    bool parents,
    int mode,
    String? callId,
  ) {
    _validateCallId(callId);
    return _PreparedFsMkdir(
      VirtualPath.parse(path),
      path,
      parents,
      mode,
      callId,
    );
  }

  _PreparedCommand _preparedFsRemove(
    String path,
    bool recursive,
    String? callId,
  ) {
    _validateCallId(callId);
    final parsed = VirtualPath.parse(path);
    if (!parsed.isRoot &&
        (parsed.components.last == '.' || parsed.components.last == '..')) {
      throw EfsException(
        EfsErrorCode.invalidPath,
        'cannot remove "." or ".."',
        path: path,
      );
    }
    return _PreparedFsRemove(parsed, path, recursive, callId);
  }

  _PreparedCommand _preparedFsRename(
    String source,
    String destination,
    String? callId,
  ) {
    _validateCallId(callId);
    final src = VirtualPath.parse(source);
    final dst = VirtualPath.parse(destination);
    for (final (p, raw) in [(src, source), (dst, destination)]) {
      if (!p.isRoot &&
          (p.components.last == '.' || p.components.last == '..')) {
        throw EfsException(
          EfsErrorCode.invalidPath,
          'cannot rename "." or ".."',
          path: raw,
        );
      }
    }
    return _PreparedFsRename(src, dst, source, destination, callId);
  }

  _PreparedCommand _preparedFsCopy(
    String source,
    String destination,
    bool recursive,
    String? callId,
  ) {
    _validateCallId(callId);
    return _PreparedFsCopy(
      VirtualPath.parse(source),
      VirtualPath.parse(destination),
      source,
      destination,
      recursive,
      callId,
    );
  }

  _PreparedCommand _preparedFsLink(
    String source,
    String destination,
    String? callId,
  ) {
    _validateCallId(callId);
    return _PreparedFsLink(
      VirtualPath.parse(source),
      VirtualPath.parse(destination),
      source,
      destination,
      callId,
    );
  }

  _PreparedCommand _preparedFsSymlink(
    String target,
    String path,
    String? callId,
  ) {
    _validateCallId(callId);
    validateSymlinkTarget(target);
    return _PreparedFsSymlink(VirtualPath.parse(path), path, target, callId);
  }

  _PreparedCommand _preparedFsSetMetadata(
    String path,
    MetadataUpdate update,
    String? callId,
  ) {
    _validateCallId(callId);
    if ((update.mode != null && update.mode! < 0) ||
        (update.uid != null && update.uid! < 0) ||
        (update.gid != null && update.gid! < 0)) {
      throw ArgumentError('mode/uid/gid must not be negative');
    }
    return _PreparedFsSetMetadata(
      VirtualPath.parse(path),
      path,
      update,
      callId,
    );
  }

  _PreparedCommand _preparedAuditBeginRun(
    String? id,
    String agentId,
    String sessionId,
    String? parentRunId,
  ) {
    validateAuditLabel(agentId, 'agentId');
    validateAuditLabel(sessionId, 'sessionId');
    if (id != null) validateAuditId(id, 'id');
    if (parentRunId != null) validateAuditId(parentRunId, 'parentRunId');
    return _PreparedAuditBeginRun(
      id ?? _newAuditId(),
      agentId,
      sessionId,
      parentRunId,
    );
  }

  _PreparedCommand _preparedAuditBeginCall(
    String? id,
    String runId,
    String name,
    Object? parameters,
    String? parentCallId,
  ) {
    validateAuditId(runId, 'runId');
    validateAuditLabel(name, 'name');
    if (id != null) validateAuditId(id, 'id');
    if (parentCallId != null) validateAuditId(parentCallId, 'parentCallId');
    return _PreparedAuditBeginCall(
      id ?? _newAuditId(),
      runId,
      name,
      _audit.encodePayload(parameters, isError: false),
      parentCallId,
    );
  }

  _PreparedCommand _preparedAuditFinishCall(
    String callId,
    AuditStatus status,
    Object? result,
    Object? error,
    Duration? elapsed,
  ) {
    validateAuditId(callId, 'callId');
    if (elapsed != null && elapsed.isNegative) {
      throw ArgumentError.value(elapsed, 'elapsed', 'must not be negative');
    }
    final payload = _audit.prepareCallTerminal(status, result, error);
    return _PreparedAuditFinishCall(
      callId,
      status,
      payload.resultJson,
      payload.errorJson,
      elapsed?.inMicroseconds,
    );
  }

  _PreparedCommand _preparedAuditEndRun(
    String runId,
    AuditStatus status,
    Object? error,
  ) {
    validateAuditId(runId, 'runId');
    return _PreparedAuditEndRun(
      runId,
      status,
      _audit.prepareRunError(status, error),
    );
  }

  void _checkPreconditions(
    WriteTxn txn,
    List<BatchPrecondition> preconditions,
  ) {
    for (final precondition in preconditions) {
      switch (precondition) {
        case RevisionPrecondition(:final revision):
          if (txn.space.revision != revision) {
            throw const EfsException(
              EfsErrorCode.conflict,
              'workspace revision precondition failed',
            );
          }
        case KvVersionPrecondition(
          :final namespace,
          :final key,
          :final expectedVersion,
        ):
          validateKvNamespace(namespace);
          validateKvKey(key);
          final live = _kv.lookupLive(
            txn.db,
            namespace,
            key,
            txn.timeUs,
            txn.space.epoch,
          );
          final matches = expectedVersion == null
              ? live == null
              : live != null && live.version == expectedVersion;
          if (!matches) {
            throw EfsException(
              EfsErrorCode.conflict,
              'KV version precondition failed',
              path: key,
            );
          }
      }
    }
  }

  void _apply(WriteTxn txn, _PreparedCommand command) {
    switch (command) {
      case _PreparedSet(
        :final namespace,
        :final key,
        :final encoded,
        :final ttl,
        :final expiresAt,
        :final callId,
      ):
        _kv.applySet(
          txn,
          namespace,
          key,
          encoded,
          resolveExpiresUs(txn.timeUs, ttl, expiresAt),
          callId: callId,
        );
      case _PreparedDelete(
        :final namespace,
        :final key,
        :final expectedVersion,
        :final callId,
      ):
        if (expectedVersion != null) {
          final live = _kv.lookupLive(
            txn.db,
            namespace,
            key,
            txn.timeUs,
            txn.space.epoch,
          );
          if (live == null || live.version != expectedVersion) {
            throw EfsException(
              EfsErrorCode.conflict,
              'KV version precondition failed',
              path: key,
            );
          }
        }
        _kv.applyDelete(txn, namespace, key, callId: callId);
      case _PreparedCas(
        :final namespace,
        :final key,
        :final expectedVersion,
        :final encoded,
        :final ttl,
        :final expiresAt,
        :final callId,
      ):
        final written = _kv.applyCas(
          txn,
          namespace,
          key,
          expectedVersion,
          encoded,
          resolveExpiresUs(txn.timeUs, ttl, expiresAt),
          callId: callId,
        );
        if (written == null) {
          throw EfsException(
            EfsErrorCode.conflict,
            'KV compare-and-swap precondition failed',
            path: key,
          );
        }
      case _PreparedFsWrite(
        :final parsed,
        :final path,
        :final bytes,
        :final options,
        :final callId,
      ):
        _fs.applyWriteFile(
          txn,
          parsed,
          path,
          bytes,
          options: options,
          callId: callId,
        );
      case _PreparedFsMkdir(
        :final parsed,
        :final path,
        :final parents,
        :final mode,
        :final callId,
      ):
        _fs.applyMkdir(
          txn,
          parsed,
          path,
          parents: parents,
          mode: mode,
          callId: callId,
        );
      case _PreparedFsRemove(
        :final parsed,
        :final path,
        :final recursive,
        :final callId,
      ):
        _fs.applyRemove(
          txn,
          parsed,
          path,
          recursive: recursive,
          callId: callId,
        );
      case _PreparedFsRename(
        :final src,
        :final dst,
        :final source,
        :final destination,
        :final callId,
      ):
        _fs.applyRename(txn, src, dst, source, destination, callId: callId);
      case _PreparedFsCopy(
        :final src,
        :final dst,
        :final source,
        :final destination,
        :final recursive,
        :final callId,
      ):
        _fs.applyCopy(
          txn,
          src,
          dst,
          source,
          destination,
          recursive: recursive,
          callId: callId,
        );
      case _PreparedFsLink(
        :final src,
        :final dst,
        :final source,
        :final destination,
        :final callId,
      ):
        _fs.applyLink(txn, src, dst, source, destination, callId: callId);
      case _PreparedFsSymlink(
        :final parsed,
        :final path,
        :final target,
        :final callId,
      ):
        _fs.applySymlink(txn, parsed, path, target, callId: callId);
      case _PreparedFsSetMetadata(
        :final parsed,
        :final path,
        :final update,
        :final callId,
      ):
        _fs.applySetMetadata(txn, parsed, path, update, callId: callId);
      case _PreparedAuditBeginRun(
        :final id,
        :final agentId,
        :final sessionId,
        :final parentRunId,
      ):
        _audit.applyBeginRun(
          txn,
          id: id,
          agentId: agentId,
          sessionId: sessionId,
          parentRunId: parentRunId,
        );
      case _PreparedAuditBeginCall(
        :final id,
        :final runId,
        :final name,
        :final paramsJson,
        :final parentCallId,
      ):
        _audit.applyBeginCall(
          txn,
          id: id,
          runId: runId,
          name: name,
          paramsJson: paramsJson,
          parentCallId: parentCallId,
        );
      case _PreparedAuditFinishCall(
        :final callId,
        :final status,
        :final resultJson,
        :final errorJson,
        :final elapsedUs,
      ):
        _audit.applyFinishCall(
          txn,
          callId: callId,
          status: status,
          resultJson: resultJson,
          errorJson: errorJson,
          elapsedUs: elapsedUs,
        );
      case _PreparedAuditEndRun(:final runId, :final status, :final errorJson):
        _audit.applyEndRun(
          txn,
          runId: runId,
          status: status,
          errorJson: errorJson,
        );
    }
  }

  // ---- receipts ---------------------------------------------------------

  /// Returns the replayed result when a live receipt matches, deletes an
  /// expired receipt, and throws `conflict` on fingerprint mismatch.
  CommitResult? _receiptReplay(
    WriteTxn txn,
    String requestId,
    String fingerprint,
  ) {
    final rows = txn.db.select(
      'SELECT fingerprint, result_json, expires_us FROM efs_request_receipt '
      'WHERE client_id = ? AND request_id = ?',
      [txn.space.workspaceId, requestId],
    );
    if (rows.isEmpty) return null;
    final row = rows.first;
    final expiresUs = row['expires_us'] as int;
    if (expiresUs <= txn.timeUs) {
      txn.db.execute(
        'DELETE FROM efs_request_receipt WHERE client_id = ? AND request_id = ?',
        [txn.space.workspaceId, requestId],
      );
      return null;
    }
    if (row['fingerprint'] != fingerprint) {
      throw const EfsException(
        EfsErrorCode.conflict,
        'request id was already used with a different batch',
      );
    }
    final resultJson = row['result_json'];
    if (resultJson is! String) {
      throw const EfsException(
        EfsErrorCode.corrupt,
        'request receipt has unexpected result_json type',
      );
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(resultJson);
    } on FormatException {
      throw const EfsException(
        EfsErrorCode.corrupt,
        'request receipt result_json is not valid JSON',
      );
    }
    if (decoded is! Map<String, dynamic>) {
      throw const EfsException(
        EfsErrorCode.corrupt,
        'request receipt result_json is not an object',
      );
    }
    final txId = decoded['txId'];
    final revision = decoded['revision'];
    final lastEventSeq = decoded['lastEventSeq'];
    if (txId is! String || revision is! int || lastEventSeq is! int) {
      throw const EfsException(
        EfsErrorCode.corrupt,
        'request receipt result_json has unexpected fields',
      );
    }
    return CommitResult(
      txId: txId,
      revision: revision,
      lastEventSeq: lastEventSeq,
      replayed: true,
    );
  }

  void _storeReceipt(
    WriteTxn txn,
    String requestId,
    String fingerprint,
    CommitResult commit,
  ) {
    txn.db.execute(
      'INSERT INTO efs_request_receipt'
      '(client_id, request_id, fingerprint, result_json, expires_us) '
      'VALUES (?, ?, ?, ?, ?)',
      [
        txn.space.workspaceId,
        requestId,
        fingerprint,
        jsonEncode({
          'txId': commit.txId,
          'revision': commit.revision,
          'lastEventSeq': commit.lastEventSeq,
        }),
        txn.timeUs + requestReceiptTtl.inMicroseconds,
      ],
    );
  }

  /// SHA-256 over a canonical encoding of preconditions + commands
  /// (map keys sorted, so insertion-order-equal batches replay).
  String _fingerprint(WriteBatch batch) {
    final buffer = StringBuffer();
    for (final precondition in batch.preconditions) {
      switch (precondition) {
        case RevisionPrecondition(:final revision):
          buffer.write('rev:$revision;');
        case KvVersionPrecondition(
          :final namespace,
          :final key,
          :final expectedVersion,
        ):
          buffer
            ..write('kvver:')
            ..write(jsonEncode(namespace))
            ..write(':')
            ..write(jsonEncode(key))
            ..write(':')
            ..write(expectedVersion == null ? '-' : expectedVersion.toString())
            ..write(';');
      }
    }
    for (final command in batch.commands) {
      switch (command) {
        case KvSetCommand(
          :final namespace,
          :final key,
          :final value,
          :final ttl,
          :final expiresAt,
          :final callId,
        ):
          buffer
            ..write('set:')
            ..write(jsonEncode(namespace))
            ..write(':')
            ..write(jsonEncode(key))
            ..write(':')
            ..write(_canonicalValue(value))
            ..write(':')
            ..write(_expiryShape(ttl, expiresAt))
            ..write(':')
            ..write(callId ?? '-')
            ..write(';');
        case KvDeleteCommand(
          :final namespace,
          :final key,
          :final expectedVersion,
          :final callId,
        ):
          buffer
            ..write('del:')
            ..write(jsonEncode(namespace))
            ..write(':')
            ..write(jsonEncode(key))
            ..write(':')
            ..write(expectedVersion?.toString() ?? '-')
            ..write(':')
            ..write(callId ?? '-')
            ..write(';');
        case KvCompareAndSwapCommand(
          :final namespace,
          :final key,
          :final expectedVersion,
          :final newValue,
          :final ttl,
          :final expiresAt,
          :final callId,
        ):
          buffer
            ..write('cas:')
            ..write(jsonEncode(namespace))
            ..write(':')
            ..write(jsonEncode(key))
            ..write(':')
            ..write(expectedVersion?.toString() ?? '-')
            ..write(':')
            ..write(_canonicalValue(newValue))
            ..write(':')
            ..write(_expiryShape(ttl, expiresAt))
            ..write(':')
            ..write(callId ?? '-')
            ..write(';');
        case FsWriteFileCommand(
          :final path,
          :final bytes,
          :final options,
          :final callId,
        ):
          buffer
            ..write('fswrite:')
            ..write(jsonEncode(path))
            ..write(':')
            ..write(sha256.convert(bytes).toString())
            ..write(':')
            ..write(options.createParents)
            ..write(':')
            ..write(options.mode)
            ..write(':')
            ..write(callId ?? '-')
            ..write(';');
        case FsMkdirCommand(
          :final path,
          :final parents,
          :final mode,
          :final callId,
        ):
          buffer
            ..write('fsmkdir:')
            ..write(jsonEncode(path))
            ..write(':')
            ..write(parents)
            ..write(':')
            ..write(mode)
            ..write(':')
            ..write(callId ?? '-')
            ..write(';');
        case FsRemoveCommand(:final path, :final recursive, :final callId):
          buffer
            ..write('fsrm:')
            ..write(jsonEncode(path))
            ..write(':')
            ..write(recursive)
            ..write(':')
            ..write(callId ?? '-')
            ..write(';');
        case FsRenameCommand(:final source, :final destination, :final callId):
          buffer
            ..write('fsmv:')
            ..write(jsonEncode(source))
            ..write(':')
            ..write(jsonEncode(destination))
            ..write(':')
            ..write(callId ?? '-')
            ..write(';');
        case FsCopyCommand(
          :final source,
          :final destination,
          :final recursive,
          :final callId,
        ):
          buffer
            ..write('fscp:')
            ..write(jsonEncode(source))
            ..write(':')
            ..write(jsonEncode(destination))
            ..write(':')
            ..write(recursive)
            ..write(':')
            ..write(callId ?? '-')
            ..write(';');
        case FsLinkCommand(:final source, :final destination, :final callId):
          buffer
            ..write('fsln:')
            ..write(jsonEncode(source))
            ..write(':')
            ..write(jsonEncode(destination))
            ..write(':')
            ..write(callId ?? '-')
            ..write(';');
        case FsSymlinkCommand(:final target, :final path, :final callId):
          buffer
            ..write('fslink:')
            ..write(jsonEncode(target))
            ..write(':')
            ..write(jsonEncode(path))
            ..write(':')
            ..write(callId ?? '-')
            ..write(';');
        case FsSetMetadataCommand(:final path, :final update, :final callId):
          buffer
            ..write('fsmeta:')
            ..write(jsonEncode(path))
            ..write(':')
            ..write(update.mode)
            ..write(':')
            ..write(update.uid)
            ..write(':')
            ..write(update.gid)
            ..write(':')
            ..write(update.accessed?.toUtc().microsecondsSinceEpoch)
            ..write(':')
            ..write(update.modified?.toUtc().microsecondsSinceEpoch)
            ..write(':')
            ..write(callId ?? '-')
            ..write(';');
        case AuditBeginRunCommand(
          :final id,
          :final agentId,
          :final sessionId,
          :final parentRunId,
        ):
          buffer
            ..write('audrun:')
            ..write(id ?? '-')
            ..write(':')
            ..write(jsonEncode(agentId))
            ..write(':')
            ..write(jsonEncode(sessionId))
            ..write(':')
            ..write(parentRunId ?? '-')
            ..write(';');
        case AuditBeginCallCommand(
          :final id,
          :final runId,
          :final name,
          :final parameters,
          :final parentCallId,
        ):
          buffer
            ..write('audcall:')
            ..write(id ?? '-')
            ..write(':')
            ..write(jsonEncode(runId))
            ..write(':')
            ..write(jsonEncode(name))
            ..write(':')
            ..write(_canonicalValue(parameters))
            ..write(':')
            ..write(parentCallId ?? '-')
            ..write(';');
        case AuditFinishCallCommand(
          :final callId,
          :final status,
          :final result,
          :final error,
          :final elapsed,
        ):
          buffer
            ..write('audfin:')
            ..write(jsonEncode(callId))
            ..write(':')
            ..write(status.name)
            ..write(':')
            ..write(_canonicalValue(result))
            ..write(':')
            ..write(_canonicalValue(error))
            ..write(':')
            ..write(elapsed?.inMicroseconds)
            ..write(';');
        case AuditEndRunCommand(:final runId, :final status, :final error):
          buffer
            ..write('audend:')
            ..write(jsonEncode(runId))
            ..write(':')
            ..write(status.name)
            ..write(':')
            ..write(_canonicalValue(error))
            ..write(';');
      }
    }
    return sha256.convert(utf8.encode(buffer.toString())).toString();
  }

  String _expiryShape(Duration? ttl, DateTime? expiresAt) {
    if (ttl != null) return 'ttl:${ttl.inMicroseconds}';
    if (expiresAt != null) {
      return 'at:${expiresAt.toUtc().microsecondsSinceEpoch}';
    }
    return '-';
  }

  String _canonicalValue(Object? value) {
    // Binary entries must not fingerprint-collide with JSON arrays
    // holding the same ints.
    if (value is Uint8List) return 'bin:${base64Encode(value)}';
    return _canonicalJson(value);
  }

  String _canonicalJson(Object? value) {
    switch (value) {
      case null:
        return 'null';
      case bool() || int() || double() || String():
        return jsonEncode(value);
      case List():
        return '[${value.map(_canonicalJson).join(',')}]';
      case Map():
        final keys = value.keys.map((k) => '$k').toList()..sort();
        return '{${keys.map((k) => '${jsonEncode(k)}:${_canonicalJson(value[k])}').join(',')}}';
      default:
        // Pre-txn validation rejects non-JSON shapes before fingerprint
        // matters for execution; encode a stable placeholder here.
        return jsonEncode('$value');
    }
  }
}
