// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

/// Virtual filesystem public types and the [VirtualFileSystem] /
/// [FileHandle] contracts (plan §4, §8).
///
/// The implementation is `src/fs/engine.dart` (Phases 3-4), running on
/// the Phase 2 connection until the writer-isolate actor lands.
library;

import 'dart:typed_data';

/// Kind of a virtual inode. Device/FIFO/socket inodes imported from
/// foreign databases are reported as [other] and never activated (§4).
enum FileType {
  /// Regular file (`0100000`).
  regular,

  /// Directory (`0040000`); directories cannot be hard-linked.
  directory,

  /// Symbolic link (`0120000`); the target is a virtual path string.
  symlink,

  /// Any other type (metadata-only inspection or explicit unsupported).
  other,
}

/// Default regular-file mode (`0644` octal).
const int defaultFileMode = 420;

/// Default directory mode (`0755` octal).
const int defaultDirectoryMode = 493;

/// Hard cap for `VirtualFileSystem.readFile` unless the caller passes a
/// smaller (or explicitly larger, bounded) `maxBytes`. Streaming via
/// `openRead` is the unbounded-size path (plan §4 bounded-everything).
const int maxReadFileBytes = 16 * 1024 * 1024;

/// Immutable metadata snapshot of one inode (`fs_inode` + revision).
///
/// [generation] + [ino] form the durable identity: inode numbers are
/// never reused within a generation, and a generation change (restore)
/// stales every handle and cursor.
final class FileStat {
  /// Creates a file stat snapshot.
  const FileStat({
    required this.generation,
    required this.ino,
    required this.type,
    required this.mode,
    required this.uid,
    required this.gid,
    required this.linkCount,
    required this.size,
    required this.accessed,
    required this.modified,
    required this.changed,
    required this.revision,
  });

  /// Workspace generation (epoch) this identity belongs to.
  final String generation;

  /// Inode number within [generation]. Root is 1.
  final int ino;

  /// Inode kind.
  final FileType type;

  /// Full POSIX mode including type bits (e.g. `0040755` octal = 16877).
  final int mode;

  /// Owner uid/gid (stored verbatim; enforced only via configured policy).
  final int uid;
  final int gid;

  /// Stored dentry count (`fs_inode.nlink`); root is 1.
  final int linkCount;

  /// Logical length in bytes (symlink: target byte length).
  final int size;

  /// Last access time (UTC). Reads do not update it under the default
  /// `noatime` policy.
  final DateTime accessed;

  /// Last content/metadata-content change (UTC).
  final DateTime modified;

  /// Last metadata change (UTC) — POSIX `ctime` semantics.
  final DateTime changed;

  /// Inode revision (`efs_inode_rev.rev`), bumped on every mutation of
  /// this inode. Used by streaming reads and CAS preconditions.
  final int revision;

  /// Whether this is a regular file.
  bool get isFile => type == FileType.regular;

  /// Whether this is a directory.
  bool get isDirectory => type == FileType.directory;

  /// Whether this is a symbolic link.
  bool get isSymbolicLink => type == FileType.symlink;

  @override
  bool operator ==(Object other) =>
      other is FileStat &&
      other.generation == generation &&
      other.ino == ino &&
      other.type == type &&
      other.mode == mode &&
      other.uid == uid &&
      other.gid == gid &&
      other.linkCount == linkCount &&
      other.size == size &&
      other.accessed == accessed &&
      other.modified == modified &&
      other.changed == changed &&
      other.revision == revision;

  @override
  int get hashCode => Object.hash(
    generation,
    ino,
    type,
    mode,
    uid,
    gid,
    linkCount,
    size,
    accessed,
    modified,
    changed,
    revision,
  );

  @override
  String toString() =>
      'FileStat($generation#$ino, ${type.name}, mode: $mode, size: $size, '
      'nlink: $linkCount, rev: $revision)';
}

/// One directory entry from a [DirectoryPage].
final class DirectoryEntry {
  /// Creates a directory entry.
  const DirectoryEntry({
    required this.name,
    required this.ino,
    required this.type,
  });

  /// Entry name (single virtual component, never `/`).
  final String name;

  /// Inode the dentry points at.
  final int ino;

  /// Kind of the target inode (final link not followed).
  final FileType type;

  @override
  bool operator ==(Object other) =>
      other is DirectoryEntry &&
      other.name == name &&
      other.ino == ino &&
      other.type == type;

  @override
  int get hashCode => Object.hash(name, ino, type);

  @override
  String toString() => 'DirectoryEntry($name -> $ino, ${type.name})';
}

/// One keyset-paginated directory listing page.
///
/// Pages are ordered by name (bytewise). A non-null [nextCursor] resumes
/// after the last entry; if the directory's revision changed since the
/// page was taken, a non-pinned cursor is invalidated (Phase 4).
final class DirectoryPage {
  /// Creates a page from [entries] (copied unmodifiable).
  DirectoryPage({
    required List<DirectoryEntry> entries,
    this.nextCursor,
    required this.revision,
  }) : entries = List.unmodifiable(entries);

  /// Entries in this page, ordered by name bytewise.
  final List<DirectoryEntry> entries;

  /// Opaque resume cursor, or null when the listing is exhausted.
  final String? nextCursor;

  /// Parent directory revision this page was read at.
  final int revision;

  /// Whether more entries remain after this page.
  bool get hasMore => nextCursor != null;
}

/// How a streaming read treats concurrent mutation (plan §4).
enum ReadConsistency {
  /// Read through one pinned revision (time-limited pinned read view).
  /// A mutation during the stream does not corrupt the output; the view
  /// is released on stream cancel/close or expiry.
  snapshot,

  /// Read the latest committed data; if the inode revision changes
  /// mid-stream the stream fails with `staleRead`.
  latest,
}

/// A byte range for ranged reads: [start] inclusive, [end] exclusive.
/// A null [end] means "to end of file".
final class ByteRange {
  /// Creates a range; throws [ArgumentError] on negative/out-of-order bounds.
  ByteRange({required this.start, this.end}) {
    if (start < 0) {
      throw ArgumentError.value(start, 'start', 'must be >= 0');
    }
    if (end != null && end! < start) {
      throw ArgumentError.value(end, 'end', 'must be >= start');
    }
  }

  /// Inclusive start offset.
  final int start;

  /// Exclusive end offset, or null for EOF.
  final int? end;

  /// Length when [end] is known.
  int? get length => end == null ? null : end! - start;
}

/// Options for whole-file writes.
final class WriteFileOptions {
  /// Creates write options.
  const WriteFileOptions({
    this.createParents = false,
    this.mode = defaultFileMode,
  });

  /// Create missing parent directories (atomically, within op budget).
  final bool createParents;

  /// Mode for a newly created inode (permission bits only are honored).
  final int mode;
}

/// Options for opening a [FileHandle].
final class OpenFileOptions {
  /// Creates open options.
  const OpenFileOptions({
    this.create = false,
    this.exclusive = false,
    this.append = false,
    this.truncate = false,
    this.noFollow = false,
    this.mode = defaultFileMode,
  });

  /// Create the file if missing.
  final bool create;

  /// With [create], fail if the entry already exists.
  final bool exclusive;

  /// Position writes at EOF, chosen inside the writer transaction.
  final bool append;

  /// Truncate to zero length at open.
  final bool truncate;

  /// Do not follow a final-component symlink.
  final bool noFollow;

  /// Mode for a newly created inode.
  final int mode;
}

/// Partial metadata update for `VirtualFileSystem.setMetadata`.
/// Null fields are left unchanged.
final class MetadataUpdate {
  /// Creates a metadata update.
  const MetadataUpdate({
    this.mode,
    this.uid,
    this.gid,
    this.accessed,
    this.modified,
  });

  /// New permission bits (type bits are ignored).
  final int? mode;

  /// New owner uid.
  final int? uid;

  /// New owner gid.
  final int? gid;

  /// New access time (UTC).
  final DateTime? accessed;

  /// New modification time (UTC).
  final DateTime? modified;
}

/// An open virtual file.
///
/// Handles pin the *inode*, never the pathname (plan §4): unlink removes
/// the dentry immediately while the inode stays alive through handles,
/// and rename/replacement never retargets an open handle. Position
/// operations are serialized per handle; [readAt]/[writeAt] do not move
/// the cursor. [close] is idempotent; use after close or after a
/// generation change throws `staleHandle`.
abstract interface class FileHandle {
  /// Current cursor position.
  int get position;

  /// Whether [close] has been called.
  bool get isOpen;

  /// Reads up to [maxBytes] (default 1 MiB window) at the cursor and
  /// advances it. Returns fewer bytes only at EOF for a pinned snapshot.
  Future<Uint8List> read([int maxBytes = 1024 * 1024]);

  /// Reads at an absolute [offset] without moving the cursor.
  Future<Uint8List> readAt(int offset, int length);

  /// Writes at the cursor (or at EOF when append-mode) and advances it.
  Future<void> write(Uint8List bytes);

  /// Writes at an absolute [offset] without moving the cursor.
  Future<void> writeAt(int offset, Uint8List bytes);

  /// Appends at the EOF chosen inside the writer transaction; each call
  /// is atomic. Returns the offset the data was appended at.
  Future<int> append(Uint8List bytes);

  /// Resizes the file; extension reads as zeros (dense mode).
  Future<void> truncate(int length);

  /// Metadata of the pinned inode.
  Future<FileStat> stat();

  /// Waits for preceding writes and reports the configured durability.
  /// In a reduced-durability workspace this is *not* a power-loss
  /// guarantee (plan §6/§9).
  Future<void> flush();

  /// Releases the inode pin. Safe to call repeatedly.
  Future<void> close();
}

/// The virtual filesystem surface of a [Workspace] (plan §8).
///
/// All paths are absolute virtual paths (`/`-rooted, `/`-separated);
/// host paths are never accepted here. Every mutation is one SQLite
/// transaction including its `efs_event` rows (Phase 3+).
abstract interface class VirtualFileSystem {
  /// Metadata of the entry at [path], following a final symlink.
  Future<FileStat> stat(String path);

  /// Metadata without following a final symlink.
  Future<FileStat> lstat(String path);

  /// Whether [path] resolves. False only for absence; permission,
  /// corruption, and invalid-path errors still throw.
  Future<bool> exists(String path);

  /// Keyset-paginated listing of directory [path] (default limit 100).
  Future<DirectoryPage> list(String path, {String? cursor, int limit = 100});

  /// Whole-file read, hard-capped at [maxBytes] (default
  /// [maxReadFileBytes]). Prefer [openRead] for large files.
  Future<Uint8List> readFile(String path, {int maxBytes = maxReadFileBytes});

  /// Bounded-window streaming read. Windows are at most 1 MiB.
  Stream<Uint8List> openRead(
    String path, {
    ByteRange? range,
    ReadConsistency consistency = ReadConsistency.snapshot,
  });

  /// Atomically writes [bytes] into the inode named by [path],
  /// preserving hard-link identity on existing files.
  Future<void> writeFile(
    String path,
    Uint8List bytes, {
    WriteFileOptions options = const WriteFileOptions(),
  });

  /// Stages [bytes], then atomically swaps the final named dentry.
  /// Existing handles and other hard links keep the old inode.
  Future<void> replaceFileStream(
    String path,
    Stream<Uint8List> bytes, {
    WriteFileOptions options = const WriteFileOptions(),
  });

  /// Opens a [FileHandle] pinning the inode at [path].
  Future<FileHandle> openFile(
    String path, [
    OpenFileOptions options = const OpenFileOptions(),
  ]);

  /// Creates a directory; with [parents], creates missing ancestors
  /// atomically within the operation budget.
  Future<void> mkdir(
    String path, {
    bool parents = false,
    int mode = defaultDirectoryMode,
  });

  /// Removes a file/symlink, an empty directory, or (with [recursive])
  /// a tree up to the documented atomic limits.
  Future<void> remove(String path, {bool recursive = false});

  /// Copies a file (or tree with [recursive]) in bounded windows.
  /// Symlinks are not recursed by default.
  Future<void> copy(
    String source,
    String destination, {
    bool recursive = false,
  });

  /// One-transaction move: both resolutions, type checks, descendant
  /// cycle check, target replacement, metadata, and event are atomic.
  Future<void> rename(String source, String destination);

  /// Creates a hard link at [destination] to the regular file/symlink
  /// named by [source] (final link not followed for the source entry).
  Future<void> link(String source, String destination);

  /// Creates a symlink at [path] with virtual [target] (may dangle).
  Future<void> symlink(String target, String path);

  /// Reads the target of the symlink at [path] without following it.
  Future<String> readLink(String path);

  /// Creates an exclusively-owned temp file; returns its virtual path.
  Future<String> createTempFile({String? directory, String prefix = '.tmp-'});

  /// Creates an exclusively-owned temp directory; returns its virtual path.
  Future<String> createTempDirectory({
    String? directory,
    String prefix = '.tmp-',
  });

  /// Applies a partial [MetadataUpdate] (bumps ctime/revision atomically).
  Future<void> setMetadata(String path, MetadataUpdate update);
}
