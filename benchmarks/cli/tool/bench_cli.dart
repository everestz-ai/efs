// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

/// CLI-to-CLI benchmark driver (plan §15).
///
/// Times per-invocation wall clock of two compiled CLIs over their
/// common surface:
///
/// * `efs` — this repo's `dart build cli` bundle binary, bare mode
///   (`--db FILE`), public CLI only.
/// * `agentfs` — the pinned upstream prebuilt release binary (direct
///   database-path form, no agent-id registry lookup).
///
/// Each repetition is a fresh process invocation, stdin fed / stdout
/// drained to a counting sink (bytes + SHA-256 verified where the
/// scenario has an expected payload), stderr counted. Repetitions
/// interleave the two sides so thermal/AV drift hits both equally.
/// Large seeded datasets (flat directories, 100k entries, multi-MiB
/// files) are built by direct inserts into the portable spec-0.4
/// tables after a CLI `init`, identically on both sides modulo each
/// engine's observed `nlink` convention; seeding is setup, never
/// timed. See benchmarks/cli/README.md for the full methodology and
/// the known asymmetries (argv-string write, ls scope, timeline
/// model) that bound what each scenario may conclude.
///
/// Usage (from the repo root; build both binaries first):
///
///     dart build cli -t packages/efs_cli/bin/efs.dart -o <bundle-out>
///     dart benchmarks/cli/tool/bench_cli.dart \
///       --efs <bundle-out>/bundle/bin/efs.exe \
///       --agentfs <path-to>/agentfs.exe \
///       [--preset quick|standard|large] [--only a,b] [--keep-work]
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

const _efs = 'efs';
const _agentfs = 'agentfs';

/// Incremental SHA-256 over the `crypto` package's chunked sink API
/// (there is no public incremental hasher class in crypto 3.0.x).
final class Sha256Accum {
  Sha256Accum() {
    _sink = sha256.startChunkedConversion(_capture);
  }

  // The sink is closed by finish() after hashing; close_sinks cannot
  // see that finish() satisfies the close obligation.
  // ignore: close_sinks
  final _DigestCapture _capture = _DigestCapture();
  late final ByteConversionSink _sink;

  void add(List<int> chunk) => _sink.add(chunk);

  String finish() {
    _sink.close();
    return _capture.value.toString();
  }
}

final class _DigestCapture implements Sink<Digest> {
  Digest? value;

  @override
  void add(Digest data) => value = data;

  @override
  void close() {}
}

const _dirMode = 16877; // 0o040755
const _fileMode = 33188; // 0o100644
const _fixedTs = 1700000000;

// ---------------------------------------------------------------------------
// Configuration
// ---------------------------------------------------------------------------

final class BenchConfig {
  const BenchConfig({
    required this.efsExe,
    required this.agentExe,
    required this.resultsDir,
    required this.workDir,
    required this.preset,
    required this.only,
    required this.keepWork,
  });

  final String efsExe;
  final String agentExe;
  final Directory resultsDir;
  final Directory workDir;
  final String preset;
  final Set<String>? only;
  final bool keepWork;

  bool wants(String scenario) => only == null || only!.contains(scenario);

  /// Repetition counts per scenario for a preset. Zero = skip.
  int repsFor(String scenario) {
    final quick = <String, int>{
      'version': 15,
      'open_empty': 15,
      'init': 5,
      'write_small_100': 15,
      'write_small_4096': 15,
      'cat_4096': 15,
      'cat_1mib': 10,
      'cat_64mib': 3,
      'cat_1gib': 0,
      'write_large_64mib': 0,
      'ls_flat_1000': 15,
      'tree_10k': 3,
      'ls_flat_100k_paginated': 1,
      'timeline_empty': 10,
    };
    final standard = <String, int>{
      ...quick,
      'version': 50,
      'open_empty': 50,
      'init': 20,
      'write_small_100': 50,
      'write_small_4096': 50,
      'cat_4096': 50,
      'cat_1mib': 30,
      'cat_64mib': 5,
      'cat_1gib': 3,
      'write_large_64mib': 3,
      'ls_flat_1000': 30,
      'tree_10k': 5,
      'ls_flat_100k_paginated': 2,
      'timeline_empty': 30,
    };
    final large = <String, int>{
      ...standard,
      'cat_1gib': 5,
      'write_large_64mib': 5,
    };
    return switch (preset) {
      'quick' => quick[scenario] ?? 0,
      'large' => large[scenario] ?? 0,
      _ => standard[scenario] ?? 0,
    };
  }
}

BenchConfig parseArgs(List<String> args) {
  String? efsExe;
  String? agentExe;
  String? resultsRoot;
  String? workRoot;
  var preset = 'standard';
  Set<String>? only;
  var keepWork = false;

  void needValue(String flag, Iterator<String> it) {
    if (!it.moveNext()) {
      throw ArgumentError('missing value for $flag');
    }
  }

  final it = args.iterator;
  while (it.moveNext()) {
    final arg = it.current;
    switch (arg) {
      case '--efs':
        needValue(arg, it);
        efsExe = it.current;
      case '--agentfs':
        needValue(arg, it);
        agentExe = it.current;
      case '--results':
        needValue(arg, it);
        resultsRoot = it.current;
      case '--work':
        needValue(arg, it);
        workRoot = it.current;
      case '--preset':
        needValue(arg, it);
        preset = it.current;
      case '--only':
        needValue(arg, it);
        only = it.current.split(',').map((s) => s.trim()).toSet();
      case '--keep-work':
        keepWork = true;
      case '-h':
      case '--help':
        stdout.writeln(
          'usage: bench_cli.dart --efs <exe> --agentfs <exe> '
          '[--preset quick|standard|large] [--only a,b] '
          '[--results DIR] [--work DIR] [--keep-work]',
        );
        exit(64);
      default:
        throw ArgumentError('unknown argument: $arg');
    }
  }
  if (efsExe == null || agentExe == null) {
    throw ArgumentError('--efs and --agentfs are required');
  }
  if (!{'quick', 'standard', 'large'}.contains(preset)) {
    throw ArgumentError('unknown preset: $preset');
  }
  final resultsDir = Directory(
    resultsRoot ?? p.join('benchmarks', 'cli', 'results'),
  );
  final stamp = DateTime.now().toUtc().toIso8601String().replaceAll(':', '-');
  final runDir = Directory(p.join(resultsDir.path, 'run-$stamp'));
  final workDir = workRoot != null
      ? Directory(workRoot)
      : Directory(p.join(runDir.path, 'work'));
  return BenchConfig(
    efsExe: efsExe,
    agentExe: agentExe,
    resultsDir: runDir,
    workDir: workDir,
    preset: preset,
    only: only,
    keepWork: keepWork,
  );
}

// ---------------------------------------------------------------------------
// Process invocation + recording
// ---------------------------------------------------------------------------

final class RawRun {
  const RawRun({
    required this.wallUs,
    required this.exitCode,
    required this.stdoutBytes,
    required this.stdoutSha256,
    required this.stderrBytes,
    required this.stderrHead,
    this.capturedStdout,
  });

  final int wallUs;
  final int exitCode;
  final int stdoutBytes;
  final String stdoutSha256;
  final int stderrBytes;
  final String stderrHead;
  final List<int>? capturedStdout;
}

final class Recorder {
  Recorder(this._sink);

  final IOSink _sink;
  final List<Map<String, Object?>> records = <Map<String, Object?>>[];

  void add(
    String scenario,
    String side,
    int rep,
    RawRun run, {
    String group = '',
    Map<String, Object?> extra = const <String, Object?>{},
  }) {
    final record = <String, Object?>{
      'scenario': scenario,
      'side': side,
      'group': group,
      'rep': rep,
      'wall_ms': run.wallUs / 1000,
      'exit_code': run.exitCode,
      'stdout_bytes': run.stdoutBytes,
      'stdout_sha256': run.stdoutSha256,
      'stderr_bytes': run.stderrBytes,
      if (run.exitCode != 0 && run.stderrHead.isNotEmpty)
        'stderr_head': run.stderrHead,
      ...extra,
    };
    records.add(record);
    _sink.writeln(jsonEncode(record));
  }
}

final class Invoker {
  Invoker(this.config, this.recorder);

  final BenchConfig config;
  final Recorder recorder;

  String exeFor(String side) => side == _efs ? config.efsExe : config.agentExe;

  /// Runs one invocation, timing spawn → exit with streams drained.
  Future<RawRun> run(
    String side,
    List<String> args, {
    String? workingDirectory,
    List<int>? stdinBytes,
    File? stdinFile,
    bool captureStdout = false,
  }) async {
    final stopwatch = Stopwatch()..start();
    final proc = await Process.start(
      exeFor(side),
      args,
      workingDirectory: workingDirectory,
    );
    final hasher = Sha256Accum();
    var stdoutBytes = 0;
    List<int>? captured;
    if (captureStdout) captured = <int>[];
    final stdoutDone = proc.stdout.listen((chunk) {
      hasher.add(chunk);
      stdoutBytes += chunk.length;
      captured?.addAll(chunk);
    }).asFuture<void>();

    var stderrBytes = 0;
    final stderrHead = StringBuffer();
    final stderrDone = proc.stderr.listen((chunk) {
      stderrBytes += chunk.length;
      if (stderrHead.length < 8192) {
        stderrHead.write(utf8.decode(chunk, allowMalformed: true));
      }
    }).asFuture<void>();

    var stdinFuture = Future<void>.value();
    if (stdinBytes != null) {
      proc.stdin.add(stdinBytes);
      stdinFuture = proc.stdin.close();
    } else if (stdinFile != null) {
      stdinFuture = stdinFile.openRead().pipe(proc.stdin);
    } else {
      stdinFuture = proc.stdin.close();
    }

    final exitCode = await proc.exitCode;
    try {
      await stdinFuture;
    } catch (_) {
      // The process exited before consuming stdin (error path); the
      // exit code + stderr already recorded are the evidence.
    }
    await stdoutDone;
    await stderrDone;
    stopwatch.stop();
    return RawRun(
      wallUs: stopwatch.elapsedMicroseconds,
      exitCode: exitCode,
      stdoutBytes: stdoutBytes,
      stdoutSha256: hasher.finish(),
      stderrBytes: stderrBytes,
      stderrHead: stderrHead.toString(),
      capturedStdout: captured,
    );
  }

  /// Setup invocation: must succeed, never recorded.
  Future<RawRun> runSetup(
    String side,
    List<String> args, {
    String? workingDirectory,
    List<int>? stdinBytes,
  }) async {
    final result = await run(
      side,
      args,
      workingDirectory: workingDirectory,
      stdinBytes: stdinBytes,
    );
    if (result.exitCode != 0) {
      throw StateError(
        'setup failed: $side ${args.join(' ')} exit=${result.exitCode} '
        'stderr=${result.stderrHead}',
      );
    }
    return result;
  }

  /// Interleaved repetitions on both sides; [body] returns the run
  /// for one side/rep, including any per-side argument construction.
  Future<void> interleave(
    String scenario,
    int reps,
    Future<RawRun> Function(String side, int rep) body, {
    String group = '',
    Map<String, Object?> Function(String side, int rep, RawRun run)? extraFor,
  }) async {
    for (var rep = 0; rep < reps; rep++) {
      for (final side in const [_efs, _agentfs]) {
        final run = await body(side, rep);
        recorder.add(
          scenario,
          side,
          rep,
          run,
          group: group,
          extra: extraFor?.call(side, rep, run) ?? const {},
        );
      }
    }
  }
}

// ---------------------------------------------------------------------------
// SQL seeding into the portable spec-0.4 tables (setup only, untimed)
// ---------------------------------------------------------------------------

/// Deterministic chunk content for seeded files: byte j of chunk i is
/// a pure function of (i, j), so expected hashes are reproducible.
List<int> patternChunk(int chunkIndex, int length) {
  final bytes = List<int>.filled(length, 0);
  for (var j = 0; j < length; j++) {
    bytes[j] = (chunkIndex * 131 + j * 17 + (j >> 6)) & 0xff;
  }
  return bytes;
}

final class SqlSeeder {
  factory SqlSeeder.open(String dbPath) {
    final db = sqlite3.open(dbPath);
    db.execute('BEGIN');
    return SqlSeeder._(
      db,
      db.prepare(
        'INSERT INTO fs_inode(ino,mode,nlink,uid,gid,size,atime,mtime, '
        'ctime,rdev,atime_nsec,mtime_nsec,ctime_nsec) '
        'VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)',
        persistent: true,
      ),
      db.prepare(
        'INSERT INTO fs_dentry(name,parent_ino,ino) VALUES(?,?,?)',
        persistent: true,
      ),
      db.prepare(
        'INSERT INTO fs_data(ino,chunk_index,data) VALUES(?,?,?)',
        persistent: true,
      ),
    );
  }

  SqlSeeder._(this._db, this._insInode, this._insDentry, this._insData);

  final Database _db;
  final PreparedStatement _insInode;
  final PreparedStatement _insDentry;
  final PreparedStatement _insData;
  int _nextIno = 100000;

  int allocIno() => _nextIno++;

  void addDir(int ino, int parentIno, String name, int nlink) {
    _insInode.execute(<Object?>[
      ino,
      _dirMode,
      nlink,
      0,
      0,
      0,
      _fixedTs,
      _fixedTs,
      _fixedTs,
      0,
      0,
      0,
      0,
    ]);
    _insDentry.execute(<Object?>[name, parentIno, ino]);
  }

  void addEmptyFile(int ino, int parentIno, String name) {
    _insInode.execute(<Object?>[
      ino,
      _fileMode,
      1,
      0,
      0,
      0,
      _fixedTs,
      _fixedTs,
      _fixedTs,
      0,
      0,
      0,
      0,
    ]);
    _insDentry.execute(<Object?>[name, parentIno, ino]);
  }

  /// Adds a file whose content is [patternChunk]s; returns the
  /// SHA-256 hex of the full payload for later verification.
  String addPatternFile(int ino, int parentIno, String name, int sizeBytes) {
    _insInode.execute(<Object?>[
      ino,
      _fileMode,
      1,
      0,
      0,
      sizeBytes,
      _fixedTs,
      _fixedTs,
      _fixedTs,
      0,
      0,
      0,
      0,
    ]);
    _insDentry.execute(<Object?>[name, parentIno, ino]);
    final hasher = Sha256Accum();
    var remaining = sizeBytes;
    var chunkIndex = 0;
    while (remaining > 0) {
      final len = math.min(4096, remaining);
      final chunk = patternChunk(chunkIndex, len);
      _insData.execute(<Object?>[ino, chunkIndex, chunk]);
      hasher.add(chunk);
      remaining -= len;
      chunkIndex++;
    }
    return hasher.finish();
  }

  void setNlink(int ino, int nlink) {
    _db.execute('UPDATE fs_inode SET nlink = ? WHERE ino = ?', <Object?>[
      nlink,
      ino,
    ]);
  }

  void finish() {
    _db.execute('COMMIT');
    _insInode.close();
    _insDentry.close();
    _insData.close();
    _db.close();
  }
}

/// Observed conventions, probed against both CLIs: efs stores dir
/// nlink 1 (root included); upstream stores 2 + direct subdir count.
int dirNlink(String side, int directSubdirs) =>
    side == _efs ? 1 : 2 + directSubdirs;

// ---------------------------------------------------------------------------
// Benchmark driver
// ---------------------------------------------------------------------------

final class BenchDriver {
  BenchDriver(this.config, this.invoker, this.recorder);

  final BenchConfig config;
  final Invoker invoker;
  final Recorder recorder;
  final Map<String, String> _emptyDbs = <String, String>{};
  final Map<String, String> _seededDbs = <String, String>{};
  final Map<String, String> _seededHashes = <String, String>{};

  Directory sideDir(String label, String side) {
    final dir = Directory(p.join(config.workDir.path, label, side));
    dir.createSync(recursive: true);
    return dir;
  }

  /// CLI-init a fresh DB for [side] in a new directory; returns the
  /// absolute DB path. This is the form tracked scenarios time
  /// against directly (no agent-id indirection on either side).
  Future<String> initDb(String label, String side) async {
    final dir = sideDir(label, side);
    if (side == _efs) {
      final db = p.join(dir.path, 'agent.db');
      await invoker.runSetup(side, <String>['--db', db, 'init']);
      return db;
    } else {
      await invoker.runSetup(side, <String>[
        'init',
        'bench',
      ], workingDirectory: dir.path);
      return p.join(dir.path, '.agentfs', 'bench.db');
    }
  }

  Future<String> emptyDb(String label, String side) async {
    final key = '$label/$side';
    return _emptyDbs[key] ??= await initDb(label, side);
  }

  Future<String> seededDb(
    String label,
    String side,
    void Function(SqlSeeder seeder, String side) seed,
  ) async {
    final key = '$label/$side';
    final existing = _seededDbs[key];
    if (existing != null) return existing;
    final db = await initDb(label, side);
    final seeder = SqlSeeder.open(db);
    try {
      seed(seeder, side);
    } finally {
      seeder.finish();
    }
    return _seededDbs[key] = db;
  }

  Map<String, Object?> dbSizes(String dbPath) {
    int len(String suffix) {
      final f = File('$dbPath$suffix');
      return f.existsSync() ? f.lengthSync() : 0;
    }

    return <String, Object?>{
      'db_bytes': len(''),
      'wal_bytes': len('-wal'),
      'shm_bytes': len('-shm'),
    };
  }

  // -- Scenarios -------------------------------------------------------------

  Future<void> scenarioVersion() async {
    await invoker.interleave(
      'version',
      config.repsFor('version'),
      (side, rep) => invoker.run(side, <String>['--version']),
    );
  }

  Future<void> scenarioOpenEmpty() async {
    final dbs = <String, String>{
      _efs: await emptyDb('open-empty', _efs),
      _agentfs: await emptyDb('open-empty', _agentfs),
    };
    await invoker.interleave('open_empty', config.repsFor('open_empty'), (
      side,
      rep,
    ) {
      return side == _efs
          ? invoker.run(side, <String>['--db', dbs[side]!, 'inspect'])
          : invoker.run(side, <String>['fs', dbs[side]!, 'ls', '/']);
    });
  }

  Future<void> scenarioInit() async {
    final reps = config.repsFor('init');
    for (var rep = 0; rep < reps; rep++) {
      for (final side in const [_efs, _agentfs]) {
        final dir = sideDir('init-$rep', side);
        final RawRun run;
        final String dbPath;
        if (side == _efs) {
          dbPath = p.join(dir.path, 'agent.db');
          run = await invoker.run(side, <String>['--db', dbPath, 'init']);
        } else {
          dbPath = p.join(dir.path, '.agentfs', 'bench.db');
          run = await invoker.run(side, <String>[
            'init',
            'bench',
          ], workingDirectory: dir.path);
        }
        recorder.add('init', side, rep, run, extra: dbSizes(dbPath));
      }
    }
  }

  Future<void> scenarioWriteSmall(int sizeBytes) async {
    final scenario = 'write_small_$sizeBytes';
    final reps = config.repsFor(scenario);
    if (reps == 0) return;
    final payload = List<int>.generate(
      sizeBytes,
      (i) => 97 + (i % 26), // 'a'..'z', no spaces or shell metachars
    );
    final expectedSha = sha256.convert(payload).toString();
    final contentArg = utf8.decode(payload);
    final dbs = <String, String>{
      _efs: await emptyDb('write-$sizeBytes', _efs),
      _agentfs: await emptyDb('write-$sizeBytes', _agentfs),
    };
    await invoker.interleave(scenario, reps, (side, rep) {
      return side == _efs
          ? invoker.run(side, <String>[
              '--db',
              dbs[side]!,
              'write',
              '/bench.txt',
            ], stdinBytes: payload)
          : invoker.run(side, <String>[
              'fs',
              dbs[side]!,
              'write',
              '/bench.txt',
              contentArg,
            ]);
    });
    // Untimed verification: final content must be the payload.
    for (final side in const [_efs, _agentfs]) {
      final run = side == _efs
          ? await invoker.run(side, <String>[
              '--db',
              dbs[side]!,
              'cat',
              '/bench.txt',
            ])
          : await invoker.run(side, <String>[
              'fs',
              dbs[side]!,
              'cat',
              '/bench.txt',
            ]);
      if (run.stdoutSha256 != expectedSha || run.exitCode != 0) {
        throw StateError(
          'write_small_$sizeBytes verification failed for $side: '
          'sha=${run.stdoutSha256} expected=$expectedSha '
          'exit=${run.exitCode}',
        );
      }
    }
    stdout.writeln('  $scenario verified (sha256 match, both sides)');
  }

  /// Creates (once per side) [0] a DB whose /big.bin has the given
  /// size; returns {side: (dbPath, expectedSha256)}.
  Future<Map<String, (String, String)>> bigFileDbs(int sizeBytes) async {
    final label = 'big-$sizeBytes';
    final out = <String, (String, String)>{};
    for (final side in const [_efs, _agentfs]) {
      final key = '$label/$side';
      var entry = _seededDbs[key] == null
          ? null
          : (_seededDbs[key]!, _seededHashes[key]!);
      if (entry == null) {
        late String sha;
        final db = await seededDb(label, side, (seeder, s) {
          sha = seeder.addPatternFile(
            seeder.allocIno(),
            1,
            'big.bin',
            sizeBytes,
          );
        });
        _seededHashes[key] = sha;
        entry = (db, sha);
      }
      out[side] = entry;
    }
    return out;
  }

  Future<void> scenarioCat(int sizeBytes, String label) async {
    final scenario = 'cat_$label';
    final reps = config.repsFor(scenario);
    if (reps == 0) return;
    final dbs = await bigFileDbs(sizeBytes);
    await invoker.interleave(
      scenario,
      reps,
      (side, rep) {
        final db = dbs[side]!.$1;
        return side == _efs
            ? invoker.run(side, <String>['--db', db, 'cat', '/big.bin'])
            : invoker.run(side, <String>['fs', db, 'cat', '/big.bin']);
      },
      extraFor: (side, rep, run) => <String, Object?>{
        'expected_match': run.stdoutSha256 == dbs[side]!.$2,
      },
    );
  }

  Future<void> scenarioWriteLarge(int sizeBytes) async {
    const scenario = 'write_large_64mib';
    final reps = config.repsFor(scenario);
    if (reps == 0) return;
    // Host payload file, streamed on stdin (the only channel the
    // upstream CLI has for large/binary writes is absent: its write
    // takes CONTENT as one argv string — recorded as not applicable).
    final payloadDir = sideDir('write-large-payload', _efs);
    final payloadFile = File(p.join(payloadDir.path, 'payload.bin'));
    if (!payloadFile.existsSync()) {
      final sink = payloadFile.openWrite();
      var remaining = sizeBytes;
      var chunkIndex = 0;
      while (remaining > 0) {
        final len = math.min(4096, remaining);
        sink.add(patternChunk(chunkIndex, len));
        remaining -= len;
        chunkIndex++;
      }
      await sink.close();
    }
    final db = await emptyDb('write-large', _efs);
    for (var rep = 0; rep < reps; rep++) {
      final run = await invoker.run(_efs, <String>[
        '--db',
        db,
        'write',
        '/bigwrite.bin',
      ], stdinFile: payloadFile);
      recorder.add(scenario, _efs, rep, run);
    }
    stdout.writeln(
      '  $scenario: agentfs N/A via CLI (write CONTENT is an argv '
      'string; no stdin/file channel)',
    );
  }

  Future<String> flatDb(String label, String side, int fileCount) {
    return seededDb(label, side, (seeder, s) {
      final dirIno = seeder.allocIno();
      seeder.addDir(dirIno, 1, 'flat', dirNlink(s, 0));
      if (s == _agentfs) {
        seeder.setNlink(1, dirNlink(s, 1));
      }
      for (var i = 0; i < fileCount; i++) {
        seeder.addEmptyFile(
          seeder.allocIno(),
          dirIno,
          'f${i.toString().padLeft(6, '0')}',
        );
      }
    });
  }

  Future<void> scenarioLsFlat1000() async {
    const scenario = 'ls_flat_1000';
    final reps = config.repsFor(scenario);
    if (reps == 0) return;
    final dbs = <String, String>{
      _efs: await flatDb('flat1000', _efs, 1000),
      _agentfs: await flatDb('flat1000', _agentfs, 1000),
    };
    await invoker.interleave(scenario, reps, (side, rep) {
      // Scope note: upstream `ls` only supports `/` (recursively);
      // on this DB that is exactly the /flat tree. efs lists /flat
      // directly with a page covering all 1000 entries.
      return side == _efs
          ? invoker.run(side, <String>[
              '--db',
              dbs[side]!,
              'ls',
              '/flat',
              '--limit',
              '1000',
            ])
          : invoker.run(side, <String>['fs', dbs[side]!, 'ls', '/']);
    });
  }

  Future<void> scenarioTree10k() async {
    const scenario = 'tree_10k';
    final reps = config.repsFor(scenario);
    if (reps == 0) return;
    Future<String> build(String side) {
      return seededDb('tree10k', side, (seeder, s) {
        const dirs = 10;
        const perDir = 1000;
        if (s == _agentfs) {
          seeder.setNlink(1, dirNlink(s, dirs));
        }
        for (var d = 0; d < dirs; d++) {
          final dirIno = seeder.allocIno();
          seeder.addDir(
            dirIno,
            1,
            'd${d.toString().padLeft(2, '0')}',
            dirNlink(s, 0),
          );
          for (var i = 0; i < perDir; i++) {
            seeder.addEmptyFile(
              seeder.allocIno(),
              dirIno,
              'f${i.toString().padLeft(6, '0')}',
            );
          }
        }
      });
    }

    final dbs = <String, String>{
      _efs: await build(_efs),
      _agentfs: await build(_agentfs),
    };
    await invoker.interleave(scenario, reps, (side, rep) {
      // Scope-equivalent recursive listing: efs `tree /` vs
      // upstream `fs ls /` (which is recursive).
      return side == _efs
          ? invoker.run(side, <String>['--db', dbs[side]!, 'tree', '/'])
          : invoker.run(side, <String>['fs', dbs[side]!, 'ls', '/']);
    });
  }

  Future<void> scenarioLsFlat100kPaginated() async {
    const scenario = 'ls_flat_100k_paginated';
    final reps = config.repsFor(scenario);
    if (reps == 0) return;
    final efsDb = await flatDb('flat100k', _efs, 100000);
    final agentDb = await flatDb('flat100k', _agentfs, 100000);

    for (var rep = 0; rep < reps; rep++) {
      // efs: cursor-paginated loop at the engine clamp (10,000).
      var cursor = '';
      var page = 0;
      final totalStopwatch = Stopwatch()..start();
      var totBytes = 0;
      var allOk = true;
      String? lastCursor;
      while (true) {
        final run = await invoker.run(_efs, <String>[
          '--json',
          '--db',
          efsDb,
          'ls',
          '/flat',
          '--limit',
          '10000',
          if (cursor.isNotEmpty) ...<String>['--cursor', cursor],
        ], captureStdout: true);
        recorder.add(
          scenario,
          _efs,
          rep,
          run,
          group: 'page',
          extra: <String, Object?>{'page': page},
        );
        totBytes += run.stdoutBytes;
        if (run.exitCode != 0) {
          allOk = false;
          break;
        }
        final decoded = jsonDecode(utf8.decode(run.capturedStdout!));
        final next = (decoded as Map<String, Object?>)['nextCursor'];
        lastCursor = next as String?;
        page++;
        if (lastCursor == null) break;
        cursor = lastCursor;
      }
      totalStopwatch.stop();
      recorder.add(
        scenario,
        _efs,
        rep,
        RawRun(
          wallUs: totalStopwatch.elapsedMicroseconds,
          exitCode: allOk ? 0 : 1,
          stdoutBytes: totBytes,
          stdoutSha256: '',
          stderrBytes: 0,
          stderrHead: '',
        ),
        group: 'total',
        extra: <String, Object?>{'pages': page},
      );

      // agentfs: one recursive invocation (its only ls form).
      final run = await invoker.run(_agentfs, <String>[
        'fs',
        agentDb,
        'ls',
        '/',
      ]);
      recorder.add(scenario, _agentfs, rep, run);
    }
  }

  Future<void> scenarioTimelineEmpty() async {
    final dbs = <String, String>{
      _efs: await emptyDb('timeline', _efs),
      _agentfs: await emptyDb('timeline', _agentfs),
    };
    await invoker.interleave(
      'timeline_empty',
      config.repsFor('timeline_empty'),
      (side, rep) {
        // Empty-timeline cost only. Populated timelines are not
        // equivalent workloads: the audit models differ (efs
        // lifecycle projection vs upstream pending/status rows).
        return side == _efs
            ? invoker.run(side, <String>['--db', dbs[side]!, 'timeline'])
            : invoker.run(side, <String>['timeline', dbs[side]!]);
      },
    );
  }

  Future<void> runAll() async {
    final steps = <String, Future<void> Function()>{
      'version': scenarioVersion,
      'open_empty': scenarioOpenEmpty,
      'init': scenarioInit,
      'write_small_100': () => scenarioWriteSmall(100),
      'write_small_4096': () => scenarioWriteSmall(4096),
      'cat_4096': () => scenarioCat(4096, '4096'),
      'cat_1mib': () => scenarioCat(1024 * 1024, '1mib'),
      'cat_64mib': () => scenarioCat(64 * 1024 * 1024, '64mib'),
      'cat_1gib': () => scenarioCat(1024 * 1024 * 1024, '1gib'),
      'write_large_64mib': () => scenarioWriteLarge(64 * 1024 * 1024),
      'ls_flat_1000': scenarioLsFlat1000,
      'tree_10k': scenarioTree10k,
      'ls_flat_100k_paginated': scenarioLsFlat100kPaginated,
      'timeline_empty': scenarioTimelineEmpty,
    };
    for (final entry in steps.entries) {
      if (!config.wants(entry.key)) continue;
      if (config.repsFor(entry.key) == 0) {
        stdout.writeln('skip ${entry.key} (preset ${config.preset})');
        continue;
      }
      stdout.writeln(
        'running ${entry.key} (reps=${config.repsFor(entry.key)})',
      );
      await entry.value();
    }
  }
}

// ---------------------------------------------------------------------------
// Summary statistics + report
// ---------------------------------------------------------------------------

double _percentile(List<double> sortedAsc, double p) {
  if (sortedAsc.isEmpty) return 0;
  final idx = (p / 100 * sortedAsc.length).ceil() - 1;
  return sortedAsc[idx.clamp(0, sortedAsc.length - 1)];
}

double _median(List<double> values) {
  if (values.isEmpty) return 0;
  final s = <double>[...values]..sort();
  return _percentile(s, 50);
}

String _fmtMs(double ms) => ms.toStringAsFixed(2);

Future<String> _fileSha256(File f) async {
  final hasher = Sha256Accum();
  await f.openRead().forEach(hasher.add);
  return hasher.finish();
}

String buildSummary(
  BenchConfig config,
  List<Map<String, Object?>> records,
  Map<String, String> env, {
  required String efsVersion,
  required String agentVersion,
}) {
  final groups = <String, List<Map<String, Object?>>>{};
  final order = <String>[];
  for (final r in records) {
    final key = '${r['scenario']}|${r['side']}|${r['group'] ?? ''}';
    if (!groups.containsKey(key)) order.add(key);
    groups.putIfAbsent(key, () => <Map<String, Object?>>[]).add(r);
  }

  final p50ByKey = <String, double>{};
  final rows = <String>[];
  for (final key in order) {
    final recs = groups[key]!;
    final walls = recs.map((r) => (r['wall_ms']! as num).toDouble()).toList()
      ..sort();
    final p50 = _percentile(walls, 50);
    p50ByKey[key] = p50;
    final mean = walls.reduce((a, b) => a + b) / walls.length;
    final stdoutMed = _median(
      recs.map((r) => (r['stdout_bytes']! as num).toDouble()).toList(),
    );
    final mibsValues = <double>[
      for (final r in recs)
        if ((r['stdout_bytes']! as num) > 0 && (r['wall_ms']! as num) > 0)
          ((r['stdout_bytes']! as num) / (1024 * 1024)) /
              ((r['wall_ms']! as num) / 1000),
    ];
    final mibs = (mibsValues.isEmpty || stdoutMed < 4096)
        ? '-'
        : _median(mibsValues).toStringAsFixed(1);
    final failures = recs.where((r) => r['exit_code'] != 0).length;
    final parts = key.split('|');
    rows.add(
      '| ${parts[0]} | ${parts[1]} | ${parts[2]} | ${recs.length} | '
      '${_fmtMs(p50)} | ${_fmtMs(_percentile(walls, 95))} | '
      '${_fmtMs(_percentile(walls, 99))} | ${_fmtMs(mean)} | '
      '${stdoutMed.toStringAsFixed(0)} | $mibs | $failures |',
    );
  }

  final b = StringBuffer()
    ..writeln('# CLI benchmark summary')
    ..writeln()
    ..writeln(
      'Preset: `${config.preset}` · generated '
      '${DateTime.now().toUtc().toIso8601String()} (UTC)',
    )
    ..writeln()
    ..writeln('| Item | Value |')
    ..writeln('|---|---|');
  for (final e in env.entries) {
    b.writeln('| ${e.key} | ${e.value} |');
  }
  b
    ..writeln('| efs version | $efsVersion |')
    ..writeln('| agentfs version | $agentVersion |')
    ..writeln()
    ..writeln('## Per-invocation wall time (ms)')
    ..writeln()
    ..writeln(
      '| Scenario | Side | Group | n | p50 | p95 | p99 | mean | '
      'stdout bytes (median) | stdout MiB/s (median) | failures |',
    )
    ..writeln('|---|---|---|---:|---:|---:|---:|---:|---:|---:|---:|')
    ..writeln(rows.join('\n'))
    ..writeln()
    ..writeln('## Startup floor (--version p50, ms)')
    ..writeln()
    ..writeln(
      'Per-invocation totals for small operations are dominated by '
      'process spawn + runtime init + DB open. Compare each small-op '
      "p50 against its side's floor here: differences at/below the "
      'floor are within startup noise and must not be read as engine '
      'cost (subtraction was tried and produced negative costs on '
      'Windows, where spawn+AV variance is several ms).',
    )
    ..writeln()
    ..writeln('| Side | --version p50 | open-empty p50 |')
    ..writeln('|---|---:|---:|');
  for (final side in const [_efs, _agentfs]) {
    final versionP50 = p50ByKey['version|$side|'];
    final openP50 = p50ByKey['open_empty|$side|'];
    b.writeln(
      '| $side | ${versionP50 == null ? '-' : _fmtMs(versionP50)} | '
      '${openP50 == null ? '-' : _fmtMs(openP50)} |',
    );
  }
  b
    ..writeln()
    ..writeln('## Known asymmetries (read before quoting)')
    ..writeln()
    ..writeln(
      '- `write_large_64mib` is efs-only: upstream CLI write takes '
      'CONTENT as a single argv string (text, argv-length-limited); '
      'there is no stdin/file channel to compare at 64 MiB/binary.',
    )
    ..writeln(
      '- `ls_flat_1000`/`tree_10k` scope: upstream `fs ls` only '
      'supports `/` and is recursive; efs `ls` is one directory page '
      '(limit ≤ 10,000) and `tree` is the recursive form. Scenarios '
      'pair scope-equivalent outputs; stdout bytes differ by format.',
    )
    ..writeln(
      '- `ls_flat_100k_paginated`: efs has no single-invocation '
      'form (10 × 10,000-entry JSON pages; `total` group sums them); '
      'upstream is one recursive invocation.',
    )
    ..writeln(
      '- `timeline_empty` measures empty-timeline cost on both. '
      'Populated timelines are not equivalent workloads (different '
      'audit models) and are excluded.',
    )
    ..writeln(
      '- Seeded datasets bypass both engines (spec-0.4 SQL '
      'inserts after a CLI init); `doctor` on a seeded efs DB reports '
      'the bypassed accounting mismatch. Read paths are unaffected.',
    )
    ..writeln(
      '- Durability: efs defaults to WAL + synchronous=FULL; '
      'upstream binary defaults are its own (Turso engine). Totals '
      "include each side's commit path; no matched-durability claim.",
    )
    ..writeln();
  return b.toString();
}

// ---------------------------------------------------------------------------
// main
// ---------------------------------------------------------------------------

Future<void> main(List<String> args) async {
  final BenchConfig config;
  try {
    config = parseArgs(args);
  }
  // parseArgs throws ArgumentError only for invalid user input;
  // catching it here deliberately maps that to a usage exit (64).
  // ignore: avoid_catching_errors
  on ArgumentError catch (e) {
    stderr.writeln('bench_cli: ${e.message}');
    exitCode = 64;
    return;
  }

  for (final exe in <String>[config.efsExe, config.agentExe]) {
    if (!File(exe).existsSync()) {
      stderr.writeln('bench_cli: executable not found: $exe');
      exitCode = 66;
      return;
    }
  }

  config.resultsDir.createSync(recursive: true);
  config.workDir.createSync(recursive: true);
  final jsonl = File(p.join(config.resultsDir.path, 'runs.jsonl'));
  final sink = jsonl.openWrite();
  final recorder = Recorder(sink);
  final invoker = Invoker(config, recorder);
  final driver = BenchDriver(config, invoker, recorder);

  var efsVersion = '';
  var agentVersion = '';
  try {
    // Warmup (AV/JIT-load skew) + version capture; never recorded.
    for (var i = 0; i < 3; i++) {
      final e = await invoker.run(_efs, <String>[
        '--version',
      ], captureStdout: true);
      efsVersion = utf8.decode(e.capturedStdout ?? const <int>[]).trim();
      final a = await invoker.run(_agentfs, <String>[
        '--version',
      ], captureStdout: true);
      agentVersion = utf8.decode(a.capturedStdout ?? const <int>[]).trim();
    }

    await driver.runAll();
  } finally {
    await sink.close();
  }

  final env = <String, String>{
    'os': Platform.operatingSystem,
    'os version': Platform.operatingSystemVersion,
    'cpus': '${Platform.numberOfProcessors}',
    'driver dart': Platform.version,
    'sqlite3 (driver/seeder)': sqlite3.version.libVersion,
    'sqlite3 source id': sqlite3.version.sourceId,
    'efs exe': config.efsExe,
    'efs exe sha256': await _fileSha256(File(config.efsExe)),
    'efs exe bytes': '${File(config.efsExe).lengthSync()}',
    'agentfs exe': config.agentExe,
    'agentfs exe sha256': await _fileSha256(File(config.agentExe)),
    'agentfs exe bytes': '${File(config.agentExe).lengthSync()}',
  };
  final summary = buildSummary(
    config,
    recorder.records,
    env,
    efsVersion: efsVersion,
    agentVersion: agentVersion,
  );
  final summaryFile = File(p.join(config.resultsDir.path, 'summary.md'));
  await summaryFile.writeAsString(summary);
  stdout.writeln(summary);
  stdout.writeln('results: ${config.resultsDir.path}');

  if (!config.keepWork) {
    config.workDir.deleteSync(recursive: true);
    stdout.writeln('work dir removed (pass --keep-work to retain)');
  } else {
    stdout.writeln('work dir kept: ${config.workDir.path}');
  }
}
