// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

/// Typed errors for the Efs public API.
///
/// Every failure that crosses the public API boundary is an [EfsException]
/// with a stable [EfsErrorCode]. Messages contain only the operation, the
/// *virtual* path (when safe), and a human-readable reason — never host
/// paths, raw SQL, credentials, or payloads.
library;

/// Stable error codes (plan §8).
///
/// The plan enumerates the filesystem/state codes; [unsupported] is an
/// additive scaffold code for operations whose phase has not landed yet
/// (recorded in docs/adr/0001-project-name-and-layout.md).
enum EfsErrorCode {
  /// The addressed virtual path (or bare-mode database file) does not exist.
  notFound,

  /// Exclusive creation found an existing entry (or init would overwrite).
  alreadyExists,

  /// A path component that must be a directory is not one.
  notDirectory,

  /// The addressed entry is a directory where a file was required.
  isDirectory,

  /// Directory removal was attempted on a non-empty directory.
  notEmpty,

  /// The virtual path is malformed or exceeds a limit.
  invalidPath,

  /// Symlink expansion exceeded the resolver bound.
  symlinkLoop,

  /// The workspace grant does not permit this operation.
  permissionDenied,

  /// A quota (logical bytes, handles, WAL headroom, …) would be exceeded.
  quotaExceeded,

  /// A precondition (revision, CAS version, …) no longer holds.
  conflict,

  /// The workspace is owned/held by another owner, or the database is locked.
  busy,

  /// The workspace was opened read-only.
  readOnly,

  /// A handle/outlive generation no longer refers to the addressed inode.
  staleHandle,

  /// A streaming read observed its inode revision change mid-stream.
  staleRead,

  /// An event cursor predates retention or belongs to another epoch.
  resyncRequired,

  /// The operation was cancelled by the caller.
  cancelled,

  /// A commit was sent but its outcome could not be confirmed; the caller
  /// must resolve via receipt/inspection instead of assuming success or
  /// failure (plan §6).
  outcomeUnknown,

  /// The file is not a recognized/supported Efs or spec-0.4 database.
  unsupportedFormat,

  /// The operation exists in the API contract but its roadmap phase has
  /// not landed yet. Scaffold-phase code; always names the phase.
  unsupported,

  /// The database failed integrity or semantic validation.
  corrupt,

  /// Underlying I/O (including SQLite) failure, sanitized of host detail.
  ioError,
}

/// The single exception type thrown across the Efs public API.
final class EfsException implements Exception {
  /// Creates an exception with an explicit [code] and [message].
  const EfsException(this.code, this.message, {this.path, this.cause});

  /// Creates an `unsupported` exception for a not-yet-landed phase surface.
  /// [message] must name the planned phase (e.g. "arrives in Phase 3").
  const EfsException.unsupported(this.message, {this.path})
    : code = EfsErrorCode.unsupported,
      cause = null;

  /// Stable machine-readable error code.
  final EfsErrorCode code;

  /// Human-readable, sanitized explanation.
  final String message;

  /// Virtual path involved in the failure, when safe to disclose.
  /// Never a host path.
  final String? path;

  /// Underlying cause (e.g. a `SqliteException`), retained for diagnostics
  /// but deliberately excluded from [toString] so SQL text and host detail
  /// cannot leak through logs that stringify the exception.
  final Object? cause;

  @override
  String toString() {
    final buffer = StringBuffer('EfsException(${code.name}): $message');
    if (path != null) buffer.write(' [$path]');
    return buffer.toString();
  }
}
