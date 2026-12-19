// Copyright 2026 the everestz

/// Component-at-a-time virtual path resolver.
///
/// The resolver runs *inside the using transaction* on a caller-supplied
/// connection: symlink expansion happens before later components are
/// interpreted (never lexical normalization of `link/../x`), `.` stays,
/// `..` follows the resolved parent stack (ascending above root fails),
/// and expansion/depth work is bounded. Three entry points share one
/// walk:
///
/// * [FsResolver.resolve] — existing entry, optionally following a final
/// symlink, optionally returning a typed "missing final component"
/// result for create-capable operations;
/// * [FsResolver.resolveEntry] — parent-resolution view for operations
/// that act on the entry itself (unlink, rename, link, readlink):
/// the final plain name is *not* expanded, and existence is reported
/// rather than thrown.
library;

import 'dart:collection';
import 'dart:convert';

import 'package:efs/src/db/schema.dart';
import 'package:efs/src/db/system_database.dart';
import 'package:efs/src/errors.dart';
import 'package:efs/src/fs/path.dart';
import 'package:efs/src/fs/types.dart';

/// POSIX type bits stored in `fs_inode.mode`.
const int fileTypeRegular = 0x8000; // 0100000

/// POSIX type bits for a directory inode.
const int fileTypeDirectory = 0x4000; // 0040000

/// POSIX type bits for a symbolic-link inode.
const int fileTypeSymlink = 0xA000; // 0120000

/// Mask selecting the file-type bits from `fs_inode.mode`.
const int fileTypeMask = 0xF000;

/// Permission bits honored from caller-supplied modes (incl. setuid/sticky
/// storage; enforcement policy is a separate concern).
const int permissionMask = 0x0FFF;

/// Maximum symlink expansions per resolution (loop bound).
const int maxSymlinkExpansions = 40;

/// [FileType] for a stored mode value.
FileType fileTypeOfMode(int mode) => switch (mode & fileTypeMask) {
  fileTypeRegular => FileType.regular,
  fileTypeDirectory => FileType.directory,
  fileTypeSymlink => FileType.symlink,
  _ => FileType.other,
};

/// Type bits for [type] (`0` for other).
int typeBitsOf(FileType type) => switch (type) {
  FileType.regular => fileTypeRegular,
  FileType.directory => fileTypeDirectory,
  FileType.symlink => fileTypeSymlink,
  FileType.other => 0,
};

DateTime _timeOf(int sec, int nsec) => DateTime.fromMicrosecondsSinceEpoch(
  sec * 1000000 + nsec ~/ 1000,
  isUtc: true,
);

int _intOf(Object? value, String column) {
  if (value is int) return value;
  throw EfsException(
    EfsErrorCode.corrupt,
    'fs_inode.$column has unexpected type',
  );
}

/// Loads the stat for [ino] on [db] (missing inode = `notFound`).
/// A missing `efs_inode_rev` row reads as revision 0 and is healed by the
/// next revision bump (managed databases created by this engine always
/// insert the row; tolerance here only matters for hand-built fixtures).
FileStat loadInodeStat(Database db, String generation, int ino) {
  final rows = db.select(
    'SELECT i.mode, i.nlink, i.uid, i.gid, i.size, '
    'i.atime, i.mtime, i.ctime, i.atime_nsec, i.mtime_nsec, i.ctime_nsec, '
    'r.rev AS rev '
    'FROM fs_inode i LEFT JOIN efs_inode_rev r ON r.ino = i.ino '
    'WHERE i.ino = ?',
    [ino],
  );
  if (rows.isEmpty) {
    throw EfsException(EfsErrorCode.notFound, 'inode $ino does not exist');
  }
  final row = rows.first;
  final mode = _intOf(row['mode'], 'mode');
  return FileStat(
    generation: generation,
    ino: ino,
    type: fileTypeOfMode(mode),
    mode: mode,
    uid: _intOf(row['uid'], 'uid'),
    gid: _intOf(row['gid'], 'gid'),
    linkCount: _intOf(row['nlink'], 'nlink'),
    size: _intOf(row['size'], 'size'),
    accessed: _timeOf(
      _intOf(row['atime'], 'atime'),
      _intOf(row['atime_nsec'], 'atime_nsec'),
    ),
    modified: _timeOf(
      _intOf(row['mtime'], 'mtime'),
      _intOf(row['mtime_nsec'], 'mtime_nsec'),
    ),
    changed: _timeOf(
      _intOf(row['ctime'], 'ctime'),
      _intOf(row['ctime_nsec'], 'ctime_nsec'),
    ),
    revision: row['rev'] is int ? row['rev']! as int : 0,
  );
}

/// Looks up one dentry by (parent, name); null when absent.
({int id, int ino})? lookupDentry(Database db, int parentIno, String name) {
  final rows = db.select(
    'SELECT id, ino FROM fs_dentry WHERE parent_ino = ? AND name = ?',
    [parentIno, name],
  );
  if (rows.isEmpty) return null;
  final row = rows.first;
  return (id: _intOf(row['id'], 'id'), ino: _intOf(row['ino'], 'ino'));
}

/// Raw symlink target for [ino]; `corrupt` when the row is missing.
String symlinkTargetOf(Database db, int ino) {
  final rows = db.select('SELECT target FROM fs_symlink WHERE ino = ?', [ino]);
  if (rows.isEmpty) {
    throw EfsException(
      EfsErrorCode.corrupt,
      'symlink inode $ino has no fs_symlink row',
    );
  }
  final target = rows.first['target'];
  if (target is! String) {
    throw const EfsException(
      EfsErrorCode.corrupt,
      'fs_symlink.target is not text',
    );
  }
  return target;
}

/// `[ino, parentDir, ..., root]` by walking the unique directory dentry
/// chain upward. Bounded; a cycle or dangling parent is `corrupt`.
/// Used for rename descendant-cycle checks (directories have exactly one
/// dentry; root has none).
List<int> ancestorsOf(Database db, int ino) {
  const maxDepth = 10000;
  final chain = <int>[ino];
  final seen = <int>{ino};
  var current = ino;
  while (current != rootIno) {
    if (chain.length > maxDepth) {
      throw const EfsException(
        EfsErrorCode.corrupt,
        'directory ancestry exceeds depth bound',
      );
    }
    final rows = db.select(
      'SELECT parent_ino FROM fs_dentry WHERE ino = ?',
      [current],
    );
    if (rows.isEmpty) {
      throw EfsException(
        EfsErrorCode.corrupt,
        'inode $current has no dentry (expected a directory chain to root)',
      );
    }
    final parent = _intOf(rows.first['parent_ino'], 'parent_ino');
    if (!seen.add(parent)) {
      throw const EfsException(
        EfsErrorCode.corrupt,
        'cycle in directory ancestry',
      );
    }
    chain.add(parent);
    current = parent;
  }
  return chain;
}

/// Validates a symlink target supplied to `VirtualFileSystem.symlink`.
/// Targets may be absolute (from the virtual root) or relative (from the
/// containing directory) and may dangle; empty components (`//`) and
/// control characters are rejected. Throws `invalidPath`.
void validateSymlinkTarget(String target) {
  EfsException invalid(String reason) =>
      EfsException(EfsErrorCode.invalidPath, 'invalid symlink target: $reason');

  if (target.isEmpty) throw invalid('target must not be empty');
  if (utf8.encode(target).length > maxVirtualPathBytes) {
    throw invalid('target exceeds $maxVirtualPathBytes bytes');
  }
  for (var i = 0; i < target.length; i++) {
    final unit = target.codeUnitAt(i);
    if (unit < 0x20 || unit == 0x7F) {
      throw invalid('target contains a control character');
    }
    if (unit >= 0xD800 && unit <= 0xDBFF) {
      if (i + 1 >= target.length) throw invalid('target is not valid Unicode');
      final next = target.codeUnitAt(i + 1);
      if (next < 0xDC00 || next > 0xDFFF) {
        throw invalid('target is not valid Unicode');
      }
      i++;
    } else if (unit >= 0xDC00 && unit <= 0xDFFF) {
      throw invalid('target is not valid Unicode');
    }
  }
  if (target.contains('//')) {
    throw invalid('target contains an empty component (//)');
  }
}

/// Outcome of a resolution walk.
final class ResolvedEntry {
  /// Creates the outcome of a resolution walk.
  const new({
    required this.found,
    required this.parentIno,
    required this.canonicalPath,
    this.ino,
    this.stat,
    this.name,
    this.dentryId,
  });

  /// Whether the addressed entry exists.
  final bool found;

  /// Target inode when [found].
  final int? ino;

  /// Stat of the target inode when [found].
  final FileStat? stat;

  /// Resolved parent directory inode (for root: root itself).
  final int parentIno;

  /// Final plain component name, or null for root / dot-entry results.
  final String? name;

  /// Dentry id of the final entry when it has one.
  final int? dentryId;

  /// Resolved canonical virtual path (`/`-joined descended names; no
  /// trailing slash). Used for event subjects/destinations only.
  final String canonicalPath;
}

/// Splits a stored symlink target into (absolute, components, trailing).
({bool absolute, List<String> components, bool trailingSlash})
parseSymlinkTarget(String target) {
  final absolute = target.startsWith('/');
  var body = absolute ? target.substring(1) : target;
  var trailing = false;
  if (body.endsWith('/') && body.length > 1) {
    trailing = true;
    body = body.substring(0, body.length - 1);
  } else if (body == '/') {
    body = '';
  }
  if (body.isEmpty) {
    return (absolute: absolute, components: const [], trailingSlash: trailing);
  }
  // Tolerate empty components in foreign rows by skipping them; targets
  // this engine creates never contain any (validated at creation).
  final components = [
    for (final part in body.split('/'))
      if (part.isNotEmpty) part,
  ];
  return (absolute: absolute, components: components, trailingSlash: trailing);
}

/// Resolver bound to one connection (and the generation epoch read for
/// stat snapshots). All queries are static SQL with bound parameters.
final class FsResolver {
  /// Creates a resolver over one managed connection.
  new(this._db, {required this.generation});

  final Database _db;

  /// Workspace epoch stamped into returned [FileStat]s.
  final String generation;

  FileStat _stat(int ino) => loadInodeStat(_db, generation, ino);

  /// Resolves [path] to an existing entry.
  ///
  /// With [followFinal] false a final symlink is returned as itself
  /// (`lstat` semantics); with [missingFinalOk] a missing final plain
  /// component returns `found == false` (parent + name set) instead of
  /// throwing `notFound` — including when the final component arrived
  /// via symlink expansion to a missing target. A trailing slash
  /// requires a directory result on existing entries.
  ResolvedEntry resolve(
    VirtualPath path, {
    bool followFinal = true,
    bool missingFinalOk = false,
  }) => _walk(path, followFinal: followFinal, missingFinalOk: missingFinalOk);

  /// Parent-resolution view: resolves the parent (following intermediate
  /// symlinks) and reports the final entry without following it.
  /// Missing final entries return `found == false`. Root returns the
  /// root stat with `name == null`.
  ResolvedEntry resolveEntry(VirtualPath path) {
    if (path.isRoot) {
      final stat = _stat(rootIno);
      return ResolvedEntry(
        found: true,
        ino: rootIno,
        stat: stat,
        parentIno: rootIno,
        canonicalPath: '/',
      );
    }
    return _walk(path, followFinal: false, stopBeforeFinalName: true);
  }

  ResolvedEntry _missing(
    int parentIno,
    String name,
    List<String> nameStack,
  ) => ResolvedEntry(
    found: false,
    parentIno: parentIno,
    name: name,
    canonicalPath: '/${[...nameStack, name].join('/')}',
  );

  ResolvedEntry _walk(
    VirtualPath path, {
    required bool followFinal,
    bool missingFinalOk = false,
    bool stopBeforeFinalName = false,
  }) {
    final pending = ListQueue<String>.of(path.components);
    var dirStack = <int>[rootIno];
    var nameStack = <String>[];
    var current = rootIno;
    var expansions = 0;
    var requireDirectory = path.trailingSlash;

    ResolvedEntry finishFound(
      FileStat stat,
      int parent,
      String? name,
      int? dentryId,
      String canonical,
    ) {
      if (requireDirectory && stat.type != FileType.directory) {
        throw EfsException(
          EfsErrorCode.notDirectory,
          'trailing slash requires a directory',
          path: path.value,
        );
      }
      return ResolvedEntry(
        found: true,
        ino: stat.ino,
        stat: stat,
        parentIno: parent,
        name: name,
        dentryId: dentryId,
        canonicalPath: canonical.isEmpty ? '/' : canonical,
      );
    }

    while (pending.isNotEmpty) {
      final component = pending.first;

      if (stopBeforeFinalName &&
          pending.length == 1 &&
          component != '.' &&
          component != '..') {
        pending.removeFirst();
        final hit = lookupDentry(_db, current, component);
        if (hit == null) return _missing(current, component, nameStack);
        final stat = _stat(hit.ino);
        final canonical = '/${[...nameStack, component].join('/')}';
        return finishFound(stat, current, component, hit.id, canonical);
      }

      pending.removeFirst();
      final isLast = pending.isEmpty;

      if (component == '.') continue;
      if (component == '..') {
        if (dirStack.length == 1) {
          throw EfsException(
            EfsErrorCode.invalidPath,
            '".." ascends above the virtual root',
            path: path.value,
          );
        }
        dirStack.removeLast();
        nameStack.removeLast();
        current = dirStack.last;
        continue;
      }

      final hit = lookupDentry(_db, current, component);
      if (hit == null) {
        if (isLast && missingFinalOk) {
          return _missing(current, component, nameStack);
        }
        throw EfsException(
          EfsErrorCode.notFound,
          'no such virtual path',
          path: path.value,
        );
      }

      final stat = _stat(hit.ino);

      if (stat.type == FileType.symlink && (!isLast || followFinal)) {
        expansions++;
        if (expansions > maxSymlinkExpansions) {
          throw EfsException(
            EfsErrorCode.symlinkLoop,
            'symlink expansion limit ($maxSymlinkExpansions) exceeded',
            path: path.value,
          );
        }
        final target = parseSymlinkTarget(symlinkTargetOf(_db, hit.ino));
        if (target.trailingSlash && isLast && pending.isEmpty) {
          requireDirectory = true;
        }
        if (target.absolute) {
          dirStack = [rootIno];
          nameStack = [];
          current = rootIno;
        }
        // Relative targets keep `current` (the containing directory).
        for (var i = target.components.length - 1; i >= 0; i--) {
          pending.addFirst(target.components[i]);
        }
        continue;
      }

      if (!isLast) {
        if (stat.type != FileType.directory) {
          throw EfsException(
            EfsErrorCode.notDirectory,
            'path component is not a directory',
            path: path.value,
          );
        }
        dirStack.add(stat.ino);
        nameStack.add(component);
        current = stat.ino;
        continue;
      }

      // Final plain entry (regular/dir/other, or unfollowed symlink).
      final canonical = '/${[...nameStack, component].join('/')}';
      return finishFound(stat, current, component, hit.id, canonical);
    }

    // Walk exhausted: the result is the current directory (root, or via
    // trailing `.`/`..`/symlink-to-directory expansion).
    final stat = _stat(current);
    final name = nameStack.isEmpty ? null : nameStack.last;
    final parent = dirStack.length >= 2
        ? dirStack[dirStack.length - 2]
        : rootIno;
    final dentryId = name == null ? null : lookupDentry(_db, parent, name)?.id;
    final canonical = nameStack.isEmpty ? '/' : '/${nameStack.join('/')}';
    return finishFound(stat, parent, name, dentryId, canonical);
  }
}
