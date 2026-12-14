// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

/// Workspace verification ("doctor", plan §6): cheap `quick_check` tier
/// plus the deep tier (SQLite `integrity_check` + `foreign_key_check`)
/// and the semantic checks the portable profile relies on the engine to
/// enforce (plan §5.1): rooted acyclic tree, link counts, dense
/// contiguous chunks ending at the exact logical size, symlink rows,
/// valid JSON in KV/audit projections, and `efs_space` logical-byte
/// accounting.
///
/// Doctor is strictly read-only: it never writes, bumps revisions, or
/// sweeps. Findings carry stable codes and sanitized messages (inode
/// numbers only — no host paths, SQL, keys, or payloads). The semantic
/// checks here are shared groundwork for Phase 8 import validation;
/// import must additionally *reject* on findings, never repair silently.
library;

import 'dart:convert';

import 'schema.dart';
import 'system_database.dart';

/// How much checking [runDoctor] performs.
enum DoctorMode {
  /// `PRAGMA quick_check` + semantic checks (fast, b-tree level).
  quick,

  /// Full `integrity_check` + `foreign_key_check` + semantic checks.
  deep,
}

/// Severity of a [DoctorFinding]: errors fail the report
/// ([DoctorReport.ok] is false); warnings describe states that can be
/// legitimate in a live workspace (e.g. an inode pinned by an open
/// handle reads as an unlinked orphan from SQL alone).
enum DoctorSeverity { error, warning }

/// One verification finding. [code] is a stable machine-readable
/// identifier; [message] is human-readable and sanitized.
final class DoctorFinding {
  /// Creates a finding.
  const DoctorFinding({
    required this.severity,
    required this.code,
    required this.message,
  });

  /// Error or warning.
  final DoctorSeverity severity;

  /// Stable finding code (e.g. `chunk-density`).
  final String code;

  /// Sanitized description (never SQL, host paths, or payloads).
  final String message;

  @override
  String toString() => '${severity.name} $code: $message';
}

/// Result of one [runDoctor] pass.
final class DoctorReport {
  /// Creates a report. [findings] is copied unmodifiable.
  DoctorReport({
    required this.mode,
    required List<DoctorFinding> findings,
    required this.truncated,
    required this.inodesChecked,
    required this.dentriesChecked,
    required this.chunksChecked,
  }) : findings = List.unmodifiable(findings);

  /// Tier that ran.
  final DoctorMode mode;

  /// Findings in check order (capped; see [truncated]).
  final List<DoctorFinding> findings;

  /// Whether findings beyond the cap were dropped.
  final bool truncated;

  /// Inodes examined by the semantic checks.
  final int inodesChecked;

  /// Dentries examined.
  final int dentriesChecked;

  /// Data chunks examined.
  final int chunksChecked;

  /// True when no error-severity finding was recorded.
  bool get ok => !findings.any((f) => f.severity == DoctorSeverity.error);
}

/// Maximum retained findings; further findings only set
/// [DoctorReport.truncated] so a badly damaged workspace cannot flood
/// callers with unbounded output.
const int maxDoctorFindings = 100;

/// POSIX type bits (mirrors `src/fs/types.dart` mode constants).
const int _typeMask = 0xF000;
const int _typeDirectory = 0x4000;
const int _typeRegular = 0x8000;
const int _typeSymlink = 0xA000;

int _typeOf(int mode) => mode & _typeMask;

final class _Findings {
  final List<DoctorFinding> _items = [];
  bool truncated = false;

  void error(String code, String message) =>
      _add(DoctorSeverity.error, code, message);

  void warning(String code, String message) =>
      _add(DoctorSeverity.warning, code, message);

  void _add(DoctorSeverity severity, String code, String message) {
    if (_items.length >= maxDoctorFindings) {
      truncated = true;
      return;
    }
    _items.add(
      DoctorFinding(severity: severity, code: code, message: message),
    );
  }
}

/// Runs verification over [db]. With [managed] false the database is
/// treated as a portable `spec-0.4` source (import validation): the
/// `efs_*`-only checks (stages, KV metadata/extended rows, space
/// accounting, event floor) are skipped, everything portable-profile
///semantic is still enforced. The caller owns any transaction; this
/// function only reads.
DoctorReport runDoctor(
  Database db, {
  DoctorMode mode = DoctorMode.deep,
  bool managed = true,
  bool allowSparseChunks = false,
  bool cow = false,
}) {
  final findings = _Findings();
  var inodesChecked = 0;
  var dentriesChecked = 0;
  var chunksChecked = 0;

  void guarded(String code, void Function() body) {
    try {
      body();
    } on SqliteException {
      findings.error(code, 'a verification query failed');
    }
  }

  // ---- SQLite-level tiers ---------------------------------------------

  guarded('quick-check', () {
    final pragma = mode == DoctorMode.quick ? 'quick_check' : 'integrity_check';
    for (final row in db.select('PRAGMA $pragma')) {
      final text = row.values.isEmpty ? '' : '${row.values.first}';
      if (text != 'ok') {
        findings.error(
          mode == DoctorMode.quick ? 'quick-check' : 'integrity',
          'SQLite ${mode == DoctorMode.quick ? 'quick_check' : 'integrity_check'} '
          'reported a problem',
        );
      }
    }
  });

  if (mode == DoctorMode.deep) {
    guarded('foreign-keys', () {
      for (final _ in db.select('PRAGMA foreign_key_check')) {
        findings.error(
          'foreign-keys',
          'a foreign key reference is violated',
        );
      }
    });
  }

  // ---- fs_config + root -------------------------------------------------

  int? rootType;
  guarded('root', () {
    final config = <String, String>{};
    for (final row in db.select('SELECT key, value FROM fs_config')) {
      config['${row['key']}'] = '${row['value']}';
    }
    if (config['schema_version'] != portableSchemaVersion) {
      findings.error('schema-version', 'unsupported portable schema_version');
    }
    final chunkSize = int.tryParse(config['chunk_size'] ?? '');
    if (chunkSize == null ||
        chunkSize < 512 ||
        chunkSize > 1048576 ||
        (managed && chunkSize != defaultChunkSize)) {
      findings.error('chunk-size', 'unsupported chunk_size');
    }
    final rows = db.select(
      'SELECT mode, nlink FROM fs_inode WHERE ino = ?',
      [rootIno],
    );
    if (rows.isEmpty) {
      findings.error('root-missing', 'root inode 1 is missing');
      return;
    }
    rootType = rows.first['mode'] as int;
    if (rootType != rootMode) {
      findings.error('root-mode', 'root inode 1 is not mode 040755');
    }
    if ((rows.first['nlink'] as int) != 1) {
      findings.error('root-nlink', 'root inode 1 does not have nlink 1');
    }
    final rootDentries = db.select(
      'SELECT COUNT(*) AS n FROM fs_dentry WHERE ino = ?',
      [rootIno],
    );
    if ((rootDentries.first['n'] as int) != 0) {
      findings.error('root-dentry', 'root inode 1 must have no dentry');
    }
  });

  // ---- inodes, dentries, tree shape ------------------------------------

  final inodes = <int, ({int type, int nlink, int size})>{};
  guarded('inodes', () {
    for (final row in db.select(
      'SELECT ino, mode, nlink, size FROM fs_inode',
    )) {
      final ino = row['ino'] as int;
      inodes[ino] = (
        type: _typeOf(row['mode'] as int),
        nlink: row['nlink'] as int,
        size: row['size'] as int,
      );
    }
    inodesChecked = inodes.length;
    final badTime = db.select(
      'SELECT COUNT(*) AS n FROM fs_inode WHERE '
      'atime_nsec NOT BETWEEN 0 AND 999999999 OR '
      'mtime_nsec NOT BETWEEN 0 AND 999999999 OR '
      'ctime_nsec NOT BETWEEN 0 AND 999999999 OR '
      'atime < 0 OR mtime < 0 OR ctime < 0',
    );
    if ((badTime.first['n'] as int) > 0) {
      findings.error(
        'timestamps',
        'an inode carries an out-of-range timestamp fraction',
      );
    }
  });

  final stagedRoots = <int>{};
  if (managed) {
    guarded('stages', () {
      for (final row in db.select('SELECT root_ino FROM efs_stage')) {
        stagedRoots.add(row['root_ino'] as int);
      }
    });
  }

  final dentryCount = <int, int>{};
  final children = <int, List<int>>{};
  guarded('dentries', () {
    for (final row in db.select(
      'SELECT name, parent_ino, ino FROM fs_dentry',
    )) {
      dentriesChecked++;
      final name = row['name'] as String;
      final parent = row['parent_ino'] as int;
      final ino = row['ino'] as int;
      dentryCount[ino] = (dentryCount[ino] ?? 0) + 1;
      (children[parent] ??= []).add(ino);
      if (name.isEmpty ||
          name == '.' ||
          name == '..' ||
          name.contains('/') ||
          name.contains('\u0000')) {
        findings.error('dentry-name', 'a dentry name is not a valid component');
      }
      final parentInfo = inodes[parent];
      if (parentInfo == null) {
        findings.error('dentry-parent', 'a dentry parent inode is missing');
      } else if (parentInfo.type != _typeDirectory) {
        findings.error(
          'dentry-parent',
          'a dentry parent is not a directory (ino $parent)',
        );
      }
      if (!inodes.containsKey(ino)) {
        findings.error(
          'dentry-target',
          'a dentry points at a missing inode (ino $ino)',
        );
      }
    }
  });

  // Link counts + reachability (BFS cannot loop: visited set).
  guarded('nlink', () {
    for (final entry in inodes.entries) {
      final ino = entry.key;
      final info = entry.value;
      final count = dentryCount[ino] ?? 0;
      if (info.type == _typeDirectory) {
        final expected = ino == rootIno ? 0 : 1;
        if (count != expected || info.nlink != 1) {
          findings.error(
            'nlink',
            'directory ino $ino has inconsistent link count',
          );
        }
      } else if (stagedRoots.contains(ino)) {
        if (count != 0 || info.nlink != 0) {
          findings.error(
            'nlink',
            'staged ino $ino must be unlinked with nlink 0',
          );
        }
      } else if (count > 0) {
        if (info.nlink != count) {
          findings.error(
            'nlink',
            'ino $ino has nlink ${info.nlink} but $count dentries',
          );
        }
      } else if (info.nlink == 0) {
        findings.warning(
          'orphan',
          'ino $ino is unlinked (pinned by an open handle, or awaiting '
              'the next owner sweep)',
        );
      } else {
        findings.error('nlink', 'ino $ino has dentries but no links');
      }
    }
  });

  guarded('reachability', () {
    if (rootType == null) return;
    final reached = <int>{};
    final stack = <int>[rootIno, ...stagedRoots];
    while (stack.isNotEmpty) {
      final ino = stack.removeLast();
      if (!reached.add(ino)) continue;
      final info = inodes[ino];
      if (info != null && info.type == _typeDirectory) {
        stack.addAll(children[ino] ?? const []);
      }
    }
    for (final ino in inodes.keys) {
      if (!reached.contains(ino) && (dentryCount[ino] ?? 0) > 0) {
        findings.error(
          'unreachable',
          'ino $ino is not reachable from the root or a stage',
        );
      }
    }
  });

  // ---- symlinks -----------------------------------------------------------

  guarded('symlinks', () {
    final symlinkRows = <int>{};
    for (final row in db.select('SELECT ino FROM fs_symlink')) {
      symlinkRows.add(row['ino'] as int);
    }
    for (final entry in inodes.entries) {
      final isSymlink = entry.value.type == _typeSymlink;
      if (isSymlink && !symlinkRows.contains(entry.key)) {
        findings.error(
          'symlink-target',
          'symlink ino ${entry.key} has no target row',
        );
      }
      if (!isSymlink && symlinkRows.contains(entry.key)) {
        findings.error(
          'symlink-target',
          'non-symlink ino ${entry.key} has a target row',
        );
      }
    }
    for (final ino in symlinkRows) {
      if (!inodes.containsKey(ino)) {
        findings.error('symlink-target', 'a symlink row names a missing ino');
      }
    }
    final empty = db.select(
      "SELECT COUNT(*) AS n FROM fs_symlink WHERE target = ''",
    );
    if ((empty.first['n'] as int) > 0) {
      findings.error('symlink-target', 'a symlink target is empty');
    }
  });

  // ---- chunks ---------------------------------------------------------------

  guarded('chunks', () {
    chunksChecked =
        (db.select('SELECT COUNT(*) AS n FROM fs_data').first['n'] as int);
    // COW: inherited ranges live in the base artifact, so local
    // density is meaningless for ref'd inodes. Those are skipped
    // here (one explicit warning); flattened artifacts are fully
    // density-checked. Local rows of ref'd inodes still get the
    // length check below via the NOT IN exclusion when cow.
    final refInos = <int>{};
    if (cow && managed) {
      for (final row in db.select('SELECT ino FROM efs_content_ref')) {
        refInos.add(row['ino'] as int);
      }
      if (refInos.isNotEmpty) {
        findings.warning(
          'cow-chunks',
          'inherited chunk density not verified in live COW workspace',
        );
      }
    }
    final orphanData = db.select(
      'SELECT COUNT(*) AS n FROM fs_data d '
      'WHERE NOT EXISTS (SELECT 1 FROM fs_inode i WHERE i.ino = d.ino)',
    );
    if ((orphanData.first['n'] as int) > 0) {
      findings.error('chunk-orphan', 'data chunks exist for a missing inode');
    }
    final nonRegular = db.select(
      'SELECT COUNT(*) AS n FROM fs_data d JOIN fs_inode i ON i.ino = d.ino '
      'WHERE (i.mode & $_typeMask) != $_typeRegular',
    );
    if ((nonRegular.first['n'] as int) > 0) {
      findings.error(
        'chunk-density',
        'a non-regular inode carries data chunks',
      );
    }
    final csRows = db.select(
      "SELECT value FROM fs_config WHERE key = 'chunk_size'",
    );
    final parsedCs = csRows.isEmpty
        ? null
        : int.tryParse('${csRows.first['value']}');
    final cs = (parsedCs != null && parsedCs > 0) ? parsedCs : defaultChunkSize;
    for (final row in db.select(
      'SELECT i.ino AS ino, i.size AS size, COUNT(d.chunk_index) AS cnt, '
      'MIN(d.chunk_index) AS lo, MAX(d.chunk_index) AS hi '
      'FROM fs_inode i LEFT JOIN fs_data d ON d.ino = i.ino '
      'WHERE (i.mode & $_typeMask) = $_typeRegular '
      'GROUP BY i.ino, i.size',
    )) {
      final ino = row['ino'] as int;
      if (refInos.contains(ino)) continue;
      final size = row['size'] as int;
      final expected = size == 0 ? 0 : (size + cs - 1) ~/ cs;
      final cnt = row['cnt'] as int;
      if (cnt != expected) {
        if (allowSparseChunks && cnt < expected) {
          // Recognized sparse dialect: import materializes zeros.
          findings.warning(
            'chunk-sparse',
            'ino $ino is sparse ($cnt of $expected chunks present)',
          );
        } else {
          findings.error(
            'chunk-density',
            'ino $ino has $cnt chunks but size $size needs $expected',
          );
        }
        continue;
      }
      if (cnt > 0 &&
          ((row['lo'] as int) != 0 || (row['hi'] as int) != cnt - 1)) {
        findings.error(
          'chunk-density',
          'ino $ino chunks are not dense from index 0',
        );
      }
    }
    final badLength = db.select(
      'SELECT COUNT(*) AS n FROM fs_data d JOIN fs_inode i ON i.ino = d.ino '
      'WHERE (i.mode & $_typeMask) = $_typeRegular '
      '${cow && managed ? 'AND i.ino NOT IN (SELECT ino FROM efs_content_ref) ' : ''}'
      'AND length(d.data) != '
      'CASE WHEN (i.size + ${cs - 1}) / $cs - 1 > d.chunk_index THEN $cs '
      'ELSE i.size - d.chunk_index * $cs END',
    );
    if ((badLength.first['n'] as int) > 0) {
      findings.error(
        'chunk-density',
        'a chunk length does not match its logical position',
      );
    }
  });

  // ---- KV + audit projections ----------------------------------------------

  guarded('kv', () {
    for (final row in db.select('SELECT value FROM kv_store')) {
      final value = row['value'];
      if (value is! String) {
        findings.error('kv-json', 'a kv_store value is not text');
        continue;
      }
      try {
        jsonDecode(value);
      } on FormatException {
        findings.error('kv-json', 'a kv_store value is not valid JSON');
      }
    }
    if (managed) {
      final orphanMeta = db.select(
        'SELECT COUNT(*) AS n FROM efs_kv_meta m '
        'WHERE NOT EXISTS (SELECT 1 FROM kv_store k WHERE k.key = m.key)',
      );
      if ((orphanMeta.first['n'] as int) > 0) {
        findings.error('kv-meta', 'KV metadata exists without a value row');
      }
      for (final row in db.select(
        "SELECT encoding, value FROM efs_kv_extra WHERE encoding = 'json'",
      )) {
        try {
          jsonDecode(utf8.decode(row['value'] as List<int>));
        } on FormatException {
          findings.error('kv-json', 'an extended KV value is not valid JSON');
        }
      }
    }
  });

  guarded('audit', () {
    for (final row in db.select(
      'SELECT parameters, result, error, duration_ms FROM tool_calls',
    )) {
      if ((row['duration_ms'] as int) < 0) {
        findings.error('tool-calls', 'a tool_calls duration is negative');
      }
      if (row['result'] != null && row['error'] != null) {
        findings.error(
          'tool-calls',
          'a tool_calls row has both result and error',
        );
      }
      for (final column in ['parameters', 'result', 'error']) {
        final value = row[column];
        if (value == null) continue;
        if (value is! String) {
          findings.error('tool-calls', 'a tool_calls payload is not text');
          continue;
        }
        try {
          jsonDecode(value);
        } on FormatException {
          findings.error(
            'tool-calls',
            'a tool_calls payload is not valid JSON',
          );
        }
      }
    }
  });

  // ---- accounting -------------------------------------------------------------

  if (managed) {
    guarded('accounting', () {
      final recomputed = db.select(
        'SELECT COALESCE(SUM(size), 0) AS n FROM fs_inode '
        'WHERE (mode & $_typeMask) = $_typeRegular AND nlink > 0',
      );
      final stored = db.select(
        'SELECT logical_bytes FROM efs_space WHERE singleton = 1',
      );
      if (stored.isNotEmpty &&
          (stored.first['logical_bytes'] as int) !=
              (recomputed.first['n'] as int)) {
        findings.error(
          'logical-bytes',
          'stored logical_bytes does not match reachable file sizes',
        );
      }
      final belowFloor = db.select(
        'SELECT COUNT(*) AS n FROM efs_event e JOIN efs_space s '
        'WHERE s.singleton = 1 AND e.seq <= s.event_floor',
      );
      if ((belowFloor.first['n'] as int) > 0) {
        findings.error(
          'event-floor',
          'retained events exist at or below event_floor',
        );
      }
    });
  }

  return DoctorReport(
    mode: mode,
    findings: findings._items,
    truncated: findings.truncated,
    inodesChecked: inodesChecked,
    dentriesChecked: dentriesChecked,
    chunksChecked: chunksChecked,
  );
}
