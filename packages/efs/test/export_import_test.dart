// Copyright 2026 the everestz

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:efs/efs.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

/// Portable export/import: strict portable
/// projection with loss gating, validated reconstruction import
/// (rechunking + sparse normalization + SDK-dialect pending skip).
void main() {
  late Directory dir;
  late String dbPath;
  late String exportPath;
  late String importPath;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('efs_export_test_');
    dbPath = '${dir.path}/work.db';
    exportPath = '${dir.path}/export.db';
    importPath = '${dir.path}/imported.db';
  });

  tearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  Workspace admin(Efs efs) => efs.workspace(
    WorkspaceGrant(
      workspaceId: efs.info.workspaceId,
      capabilities: {Capability.admin},
    ),
  );

  Future<Efs> seedRich() async {
    final efs = await Efs.open(dbPath, const OpenOptions(create: true));
    final ws = admin(efs);
    await ws.fs.mkdir('/d');
    await ws.fs.writeFile(
      '/d/file.bin',
      Uint8List.fromList(List.generate(9000, (i) => i % 251)),
    );
    await ws.fs.symlink('/d/file.bin', '/d/link');
    await ws.fs.link('/d/file.bin', '/d/hard.bin');
    await ws.kv.set('plain', {'v': 1});
    await ws.namespace('extra').set('named', 'x');
    await ws.namespace('bin').set('blob', Uint8List.fromList([9, 9]));
    await ws.kv.set('withttl', 'gone-soon', ttl: const Duration(hours: 1));
    final run = await ws.audit.beginRun(agentId: 'a', sessionId: 's');
    final done = await ws.audit.beginCall(run, name: 'ok.tool');
    await ws.audit.finishCall(
      done,
      status: AuditStatus.succeeded,
      result: 'yes',
    );
    final cancelled = await ws.audit.beginCall(run, name: 'no.tool');
    await ws.audit.finishCall(cancelled, status: AuditStatus.cancelled);
    final pending = await ws.audit.beginCall(run, name: 'later.tool');
    expect(pending, isNotEmpty);
    return efs;
  }

  test('lossy inventory gates export; lossy export is portable-only', () async {
    final efs = await seedRich();
    addTearDown(efs.close);
    final ws = admin(efs);

    await expectLater(
      ws.snapshots.exportToFile(exportPath),
      throwsA(
        isA<EfsException>().having(
          (e) => e.code,
          'code',
          EfsErrorCode.unsupportedFormat,
        ),
      ),
    );
    expect(File(exportPath).existsSync(), isFalse);

    final report = await ws.snapshots.exportToFile(exportPath, lossy: true);
    expect(report.profile, ExportProfile.spec04);
    expect(report.digest, hasLength(64));
    expect(report.omitted['named-kv-entries'], 2); // extra + bin
    expect(report.omitted['binary-kv-entries'], 1);
    expect(report.omitted['kv-ttl-entries'], 1);
    expect(report.omitted['pending-calls'], 1);
    expect(report.omitted['non-projected-terminals'], 1);

    // The artifact carries portable tables only.
    final raw = sqlite3.open(exportPath, mode: OpenMode.readOnly);
    addTearDown(raw.close);
    final tables = {
      for (final row in raw.select(
        "SELECT name FROM sqlite_master WHERE type = 'table'",
      ))
        row['name'] as String,
    };
    expect(tables, isNot(contains('efs_space')));
    expect(tables, containsAll(['fs_inode', 'fs_data', 'tool_calls']));
    final calls = raw.select('SELECT name FROM tool_calls');
    expect(calls.map((r) => r['name']), ['ok.tool']);
  });

  test('lossless export needs no lossy flag', () async {
    final efs = await Efs.open(dbPath, const OpenOptions(create: true));
    addTearDown(efs.close);
    final ws = admin(efs);
    await ws.fs.writeFile('/a.txt', utf8.encode('clean'));
    await ws.kv.set('k', 1);
    final report = await ws.snapshots.exportToFile(exportPath);
    expect(report.omitted, isEmpty);
  });

  test('round-trip: export then import rebuilds the workspace', () async {
    final efs = await seedRich();
    final ws = admin(efs);
    await ws.snapshots.exportToFile(exportPath, lossy: true);
    await efs.close();

    final (efs: imported, report: importReport) = await Efs.importDatabase(
      exportPath,
      importPath,
    );
    addTearDown(imported.close);
    expect(importReport.sourceChunkSize, 4096);
    expect(importReport.kvEntriesImported, 2); // plain + withttl
    expect(importReport.auditRowsImported, 1);
    expect(importReport.auditRowsSkippedPending, 0);

    final ws2 = admin(imported);
    final bytes = await ws2.fs.readFile('/d/file.bin');
    expect(bytes, Uint8List.fromList(List.generate(9000, (i) => i % 251)));
    expect(await ws2.fs.readLink('/d/link'), '/d/file.bin');
    final hardStat = await ws2.fs.stat('/d/hard.bin');
    final fileStat = await ws2.fs.stat('/d/file.bin');
    expect(hardStat.ino, fileStat.ino);
    expect((await ws2.kv.get('plain'))!.value, {'v': 1});
    expect(await ws2.kv.get('withttl'), isNotNull); // TTL dropped, value kept
    expect(await ws2.namespace('extra').get('named'), isNull);
    final doctor = await ws2.doctor();
    expect(doctor.ok, isTrue, reason: '${doctor.findings}');
  });

  /// Builds a raw portable source DB by hand (test fixture in code).
  void buildPortableSource({
    required int chunkSize,
    bool sparse = false,
    bool sdkDialect = false,
    bool overlay = false,
  }) {
    final raw = sqlite3.open(exportPath);
    [
      'CREATE TABLE fs_config (key TEXT PRIMARY KEY, value TEXT NOT NULL)',
      '''
CREATE TABLE fs_inode (
  ino INTEGER PRIMARY KEY AUTOINCREMENT,
  mode INTEGER NOT NULL,
  nlink INTEGER NOT NULL DEFAULT 0,
  uid INTEGER NOT NULL DEFAULT 0,
  gid INTEGER NOT NULL DEFAULT 0,
  size INTEGER NOT NULL DEFAULT 0,
  atime INTEGER NOT NULL,
  mtime INTEGER NOT NULL,
  ctime INTEGER NOT NULL,
  rdev INTEGER NOT NULL DEFAULT 0,
  atime_nsec INTEGER NOT NULL DEFAULT 0,
  mtime_nsec INTEGER NOT NULL DEFAULT 0,
  ctime_nsec INTEGER NOT NULL DEFAULT 0
)''',
      '''
CREATE TABLE fs_dentry (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  name TEXT NOT NULL,
  parent_ino INTEGER NOT NULL,
  ino INTEGER NOT NULL,
  UNIQUE (parent_ino, name)
)''',
      '''
CREATE TABLE fs_data (
  ino INTEGER NOT NULL,
  chunk_index INTEGER NOT NULL,
  data BLOB NOT NULL,
  PRIMARY KEY (ino, chunk_index)
)''',
      'CREATE TABLE fs_symlink (ino INTEGER PRIMARY KEY, target TEXT NOT NULL)',
      '''
CREATE TABLE kv_store (
  key TEXT PRIMARY KEY,
  value TEXT NOT NULL,
  created_at INTEGER DEFAULT (unixepoch()),
  updated_at INTEGER DEFAULT (unixepoch())
)''',
      if (sdkDialect)
        '''
CREATE TABLE tool_calls (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  name TEXT NOT NULL,
  parameters TEXT,
  result TEXT,
  error TEXT,
  started_at INTEGER NOT NULL,
  completed_at INTEGER NOT NULL,
  duration_ms INTEGER NOT NULL,
  status TEXT
)'''
      else
        '''
CREATE TABLE tool_calls (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  name TEXT NOT NULL,
  parameters TEXT,
  result TEXT,
  error TEXT,
  started_at INTEGER NOT NULL,
  completed_at INTEGER NOT NULL,
  duration_ms INTEGER NOT NULL
)''',
      if (overlay)
        '''
CREATE TABLE fs_whiteout (
  path TEXT PRIMARY KEY,
  parent_path TEXT NOT NULL,
  created_at INTEGER NOT NULL
)''',
    ].forEach(raw.execute);
    raw.execute(
      "INSERT INTO fs_config VALUES ('schema_version','0.4'),('chunk_size',?)",
      ['$chunkSize'],
    );
    const now = 1700000000;
    raw.execute(
      'INSERT INTO fs_inode VALUES (1, 16877, 1, 0, 0, 0, ?, ?, ?, 0, 0, 0, 0)',
      [now, now, now],
    );
    final payload = Uint8List.fromList(List.generate(9000, (i) => i % 241));
    raw
      ..execute(
        'INSERT INTO fs_inode '
        'VALUES (2, 33188, 1, 0, 0, 9000, ?, ?, ?, 0, 0, 0, 0)',
        [now, now, now],
      )
      ..execute(
        "INSERT INTO fs_dentry(name, parent_ino, ino) VALUES ('big.bin', 1, 2)",
      );
    final chunkCount = (9000 + chunkSize - 1) ~/ chunkSize;
    for (var i = 0; i < chunkCount; i++) {
      if (sparse && i == 1) continue; // hole: zeros on import
      final start = i * chunkSize;
      final end = start + chunkSize > 9000 ? 9000 : start + chunkSize;
      raw.execute('INSERT INTO fs_data VALUES (2, ?, ?)', [
        i,
        Uint8List.sublistView(payload, start, end),
      ]);
    }
    raw.execute("INSERT INTO kv_store(key, value) VALUES ('k', '42')");
    if (sdkDialect) {
      raw
        ..execute(
          'INSERT INTO tool_calls(name, parameters, result, error, '
          'started_at, completed_at, duration_ms, status) '
          "VALUES ('done.tool', NULL, '\"r\"', NULL, ?, ?, 5, 'completed')",
          [now, now],
        )
        ..execute(
          'INSERT INTO tool_calls(name, parameters, result, error, '
          'started_at, completed_at, duration_ms, status) '
          "VALUES ('pending.tool', NULL, NULL, NULL, ?, ?, 0, 'pending')",
          [now, now],
        );
    } else {
      raw.execute(
        'INSERT INTO tool_calls(name, parameters, result, error, '
        'started_at, completed_at, duration_ms) '
        "VALUES ('done.tool', NULL, '\"r\"', NULL, ?, ?, 5)",
        [now, now],
      );
    }
    if (overlay) {
      raw.execute(
        "INSERT INTO fs_whiteout VALUES ('/gone', '/', ?)",
        [now],
      );
    }
    raw.close();
  }

  test('import rechunks foreign chunk sizes (8192 -> 4096)', () async {
    buildPortableSource(chunkSize: 8192);
    final (efs: imported, :report) = await Efs.importDatabase(
      exportPath,
      importPath,
    );
    addTearDown(imported.close);
    expect(report.sourceChunkSize, 8192);
    expect(report.chunksWritten, 3); // ceil(9000/4096)
    final bytes = await admin(imported).fs.readFile('/big.bin');
    expect(bytes, Uint8List.fromList(List.generate(9000, (i) => i % 241)));
  });

  test('import materializes sparse holes as zeros', () async {
    buildPortableSource(chunkSize: 4096, sparse: true);
    final (efs: imported, :report) = await Efs.importDatabase(
      exportPath,
      importPath,
    );
    addTearDown(imported.close);
    expect(report.sparseHolesFilled, 1);
    final bytes = await admin(imported).fs.readFile('/big.bin');
    final expected = Uint8List.fromList(List.generate(9000, (i) => i % 241));
    expect(bytes.sublist(0, 4096), expected.sublist(0, 4096));
    expect(bytes.sublist(4096, 8192), Uint8List(4096)); // the hole
    expect(bytes.sublist(8192), expected.sublist(8192));
  });

  test('SDK-dialect pending rows are skipped and reported', () async {
    buildPortableSource(chunkSize: 4096, sdkDialect: true);
    final (efs: imported, :report) = await Efs.importDatabase(
      exportPath,
      importPath,
    );
    addTearDown(imported.close);
    expect(report.auditRowsImported, 1);
    expect(report.auditRowsSkippedPending, 1);
  });

  test('overlay sources are refused (base file required)', () async {
    buildPortableSource(chunkSize: 4096, overlay: true);
    await expectLater(
      Efs.importDatabase(exportPath, importPath),
      throwsA(
        isA<EfsException>().having(
          (e) => e.code,
          'code',
          EfsErrorCode.unsupportedFormat,
        ),
      ),
    );
    expect(File(importPath).existsSync(), isFalse);
  });

  test('non-database and existing-destination sources are refused', () async {
    File(exportPath).writeAsStringSync('this is not sqlite at all');
    await expectLater(
      Efs.importDatabase(exportPath, importPath),
      throwsA(
        isA<EfsException>().having(
          (e) => e.code,
          'code',
          EfsErrorCode.unsupportedFormat,
        ),
      ),
    );
    File(exportPath).deleteSync();
    buildPortableSource(chunkSize: 4096);
    File(importPath).writeAsStringSync('occupied');
    await expectLater(
      Efs.importDatabase(exportPath, importPath),
      throwsA(
        isA<EfsException>().having(
          (e) => e.code,
          'code',
          EfsErrorCode.alreadyExists,
        ),
      ),
    );
  });

  test('upstream-sdk export profile is not fixture-qualified yet', () async {
    final efs = await Efs.open(dbPath, const OpenOptions(create: true));
    addTearDown(efs.close);
    await expectLater(
      admin(efs).snapshots.exportToFile(
        exportPath,
        profile: ExportProfile.upstreamSdk04,
      ),
      throwsA(
        isA<EfsException>().having(
          (e) => e.code,
          'code',
          EfsErrorCode.unsupported,
        ),
      ),
    );
  });
}
