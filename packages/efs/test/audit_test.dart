// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

import 'dart:convert';
import 'dart:io';

import 'package:efs/efs.dart';
import 'package:efs/src/db/system_database.dart' as system_sqlite;
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

const canary1 = 'CANARY-SECRET-1-do-not-store';
const canary2 = 'CANARY-SECRET-2-do-not-store';
const canary3 = 'CANARY-SECRET-3-do-not-store';

Workspace grantWorkspace(
  Efs efs, {
  Set<Capability> capabilities = const {Capability.admin},
}) => efs.workspace(
  WorkspaceGrant(
    workspaceId: efs.info.workspaceId,
    capabilities: capabilities,
  ),
);

Matcher codeIs(EfsErrorCode code) => throwsA(
  isA<EfsException>().having((e) => e.code, 'code', code),
);

/// Every persisted audit payload text in [dbPath], for canary scans.
String allAuditPayloads(String dbPath) {
  final raw = sqlite3.open(dbPath);
  addTearDown(raw.close);
  final parts = <String>[];
  for (final table in [
    ('efs_call', 'params_json'),
    ('efs_call_end', 'result_json'),
    ('efs_call_end', 'error_json'),
    ('efs_run_end', 'error_json'),
  ]) {
    for (final row in raw.select(
      'SELECT ${table.$2} AS v FROM ${table.$1} WHERE ${table.$2} IS NOT NULL',
    )) {
      parts.add(row['v'] as String);
    }
  }
  for (final row in raw.select(
    'SELECT parameters, result, error FROM tool_calls',
  )) {
    for (final col in ['parameters', 'result', 'error']) {
      final value = row[col];
      if (value is String) parts.add(value);
    }
  }
  return parts.join('\n');
}

void main() {
  late Directory dir;
  late String dbPath;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('efs_audit_test_');
    dbPath = p.join(dir.path, 'work.db');
  });

  tearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  group('lifecycle + projection', () {
    test('succeeded call projects a spec-0.4 tool_calls row', () async {
      final efs = await Efs.open(dbPath, const OpenOptions(create: true));
      addTearDown(efs.close);
      final ws = grantWorkspace(efs);

      final runId = await ws.audit.beginRun(
        agentId: 'agent-1',
        sessionId: 'sess-1',
      );
      final callId = await ws.audit.beginCall(
        runId,
        name: 'fs.write',
        parameters: {'path': '/a.txt', 'api_key': canary1},
      );
      await ws.audit.finishCall(
        callId,
        status: AuditStatus.succeeded,
        result: {'bytes': 3, 'token': canary2},
        elapsed: const Duration(microseconds: 123456),
      );
      await ws.audit.endRun(runId, status: AuditStatus.succeeded);

      final raw = sqlite3.open(dbPath);
      addTearDown(raw.close);
      final calls = raw.select('SELECT * FROM tool_calls');
      expect(calls, hasLength(1));
      final row = calls.first;
      expect(row['name'], 'fs.write');
      expect(jsonDecode(row['parameters'] as String), {
        'path': '/a.txt',
        'api_key': '[redacted]',
      });
      expect(row['error'], isNull);
      expect(jsonDecode(row['result'] as String), {
        'bytes': 3,
        'token': '[redacted]',
      });
      final started = row['started_at'] as int;
      final completed = row['completed_at'] as int;
      expect(completed, greaterThanOrEqualTo(started));
      expect(
        row['duration_ms'],
        (completed - started) * 1000,
        reason: 'upstream second formula (plan §7)',
      );
      // Actual monotonic elapsed preserved in the extension row.
      final end = raw.select('SELECT * FROM efs_call_end');
      expect(end, hasLength(1));
      expect(end.first['elapsed_us'], 123456);
      expect(end.first['portable_id'], row['id']);
      expect(end.first['status'], 'succeeded');

      expect(allAuditPayloads(dbPath), isNot(contains(canary1)));
      expect(allAuditPayloads(dbPath), isNot(contains(canary2)));
    });

    test('failed call projects redacted textual error, elapsed kept', () async {
      final efs = await Efs.open(dbPath, const OpenOptions(create: true));
      addTearDown(efs.close);
      final ws = grantWorkspace(efs);

      final runId = await ws.audit.beginRun(agentId: 'a', sessionId: 's');
      final callId = await ws.audit.beginCall(runId, name: 'net.fetch');
      await ws.audit.finishCall(
        callId,
        status: AuditStatus.failed,
        error: {'message': 'connection refused', 'password': canary3},
        elapsed: const Duration(seconds: 2),
      );

      final raw = sqlite3.open(dbPath);
      addTearDown(raw.close);
      final calls = raw.select('SELECT * FROM tool_calls');
      expect(calls, hasLength(1));
      expect(calls.first['result'], isNull);
      expect(
        calls.first['error'],
        'connection refused',
        reason: 'portable error is the redacted message text',
      );
      final end = raw.select('SELECT elapsed_us, error_json FROM efs_call_end');
      expect(end.first['elapsed_us'], 2000000);
      expect(end.first['error_json'] as String, contains('[redacted]'));
      expect(allAuditPayloads(dbPath), isNot(contains(canary3)));

      await ws.audit.endRun(
        runId,
        status: AuditStatus.failed,
        error: 'agent aborted',
      );
      final runEnd = raw.select('SELECT error_json FROM efs_run_end');
      expect(jsonDecode(runEnd.first['error_json'] as String), {
        'message': 'agent aborted',
      });
    });

    test(
      'succeeded without result projects JSON null; cancelled none',
      () async {
        final efs = await Efs.open(dbPath, const OpenOptions(create: true));
        addTearDown(efs.close);
        final ws = grantWorkspace(efs);
        final runId = await ws.audit.beginRun(agentId: 'a', sessionId: 's');

        final c1 = await ws.audit.beginCall(runId, name: 'noop');
        await ws.audit.finishCall(c1, status: AuditStatus.succeeded);
        final c2 = await ws.audit.beginCall(runId, name: 'slow');
        await ws.audit.finishCall(
          c2,
          status: AuditStatus.cancelled,
          error: 'user aborted',
        );

        final raw = sqlite3.open(dbPath);
        addTearDown(raw.close);
        final calls = raw.select('SELECT name, result, error FROM tool_calls');
        expect(calls, hasLength(1), reason: 'cancelled is not projected');
        expect(calls.first['name'], 'noop');
        expect(calls.first['result'], 'null');
        expect(calls.first['error'], isNull);
        final ends = raw.select(
          'SELECT call_id, status, portable_id FROM efs_call_end ORDER BY seq',
        );
        expect(ends[0]['portable_id'], isNotNull);
        expect(ends[1]['status'], 'cancelled');
        expect(ends[1]['portable_id'], isNull);
      },
    );

    test(
      'wall clock going backwards clamps the projected completion',
      () async {
        final efs = await Efs.open(dbPath, const OpenOptions(create: true));
        addTearDown(efs.close);
        final ws = grantWorkspace(efs);
        final runId = await ws.audit.beginRun(agentId: 'a', sessionId: 's');
        final callId = await ws.audit.beginCall(runId, name: 'clock.skew');

        // Simulate the wall clock jumping backwards after beginCall.
        // Use the engine's SQLite library while Efs owns the live WAL.
        final writer = system_sqlite.Database.open(
          dbPath,
          mode: system_sqlite.OpenMode.readWrite,
        );
        try {
          writer.execute(
            'UPDATE efs_call SET started_us = started_us + 3600000000 '
            'WHERE id = ?',
            [callId],
          );
        } finally {
          writer.close();
        }

        await ws.audit.finishCall(
          callId,
          status: AuditStatus.succeeded,
          result: 1,
          elapsed: const Duration(seconds: 5),
        );
        await efs.close();

        final raw = sqlite3.open(dbPath);
        addTearDown(raw.close);
        final row = raw.select('SELECT * FROM tool_calls').single;
        expect(
          row['completed_at'],
          row['started_at'],
          reason: 'completion clamped to start',
        );
        expect(row['duration_ms'], 0);
        final end = raw.select('SELECT elapsed_us FROM efs_call_end').single;
        expect(
          end['elapsed_us'],
          5000000,
          reason: 'actual elapsed preserved in the extension',
        );
      },
    );

    test('nested runs and parent calls are accepted', () async {
      final efs = await Efs.open(':memory:', const OpenOptions(create: true));
      addTearDown(efs.close);
      final ws = grantWorkspace(efs);
      final parent = await ws.audit.beginRun(agentId: 'a', sessionId: 's');
      final childRun = await ws.audit.beginRun(
        agentId: 'a',
        sessionId: 's',
        parentRunId: parent,
      );
      final c1 = await ws.audit.beginCall(childRun, name: 'outer');
      final c2 = await ws.audit.beginCall(
        childRun,
        name: 'inner',
        parentCallId: c1,
      );
      expect(c2, isNot(c1));
      await ws.audit.finishCall(c2, status: AuditStatus.succeeded);
      await ws.audit.finishCall(c1, status: AuditStatus.succeeded);
      await ws.audit.endRun(childRun, status: AuditStatus.succeeded);
      await ws.audit.endRun(parent, status: AuditStatus.succeeded);
      expect((await ws.audit.timeline()).entries, hasLength(8));
    });
  });

  group('exactly-once terminals and validation', () {
    late Efs efs;
    late Workspace ws;
    late String runId;
    late String callId;

    setUp(() async {
      efs = await Efs.open(':memory:', const OpenOptions(create: true));
      ws = grantWorkspace(efs);
      runId = await ws.audit.beginRun(agentId: 'a', sessionId: 's');
      callId = await ws.audit.beginCall(runId, name: 'tool');
      addTearDown(efs.close);
    });

    test('second finish / second end are conflicts', () async {
      await ws.audit.finishCall(callId, status: AuditStatus.succeeded);
      await expectLater(
        ws.audit.finishCall(callId, status: AuditStatus.succeeded),
        codeIs(EfsErrorCode.conflict),
      );
      await ws.audit.endRun(runId, status: AuditStatus.succeeded);
      await expectLater(
        ws.audit.endRun(runId, status: AuditStatus.failed),
        codeIs(EfsErrorCode.conflict),
      );
    });

    test('unknown ids are notFound', () async {
      await expectLater(
        ws.audit.finishCall('missing', status: AuditStatus.succeeded),
        codeIs(EfsErrorCode.notFound),
      );
      await expectLater(
        ws.audit.endRun('missing', status: AuditStatus.succeeded),
        codeIs(EfsErrorCode.notFound),
      );
      await expectLater(
        ws.audit.beginCall('missing', name: 'x'),
        codeIs(EfsErrorCode.notFound),
      );
      await expectLater(
        ws.audit.beginRun(
          agentId: 'a',
          sessionId: 's',
          parentRunId: 'missing',
        ),
        codeIs(EfsErrorCode.notFound),
      );
      await expectLater(
        ws.audit.beginCall(runId, name: 'x', parentCallId: 'missing'),
        codeIs(EfsErrorCode.notFound),
      );
    });

    test('status payload validation', () async {
      await expectLater(
        ws.audit.finishCall(
          callId,
          status: AuditStatus.succeeded,
          error: 'boom',
        ),
        throwsArgumentError,
      );
      await expectLater(
        ws.audit.finishCall(
          callId,
          status: AuditStatus.failed,
          result: 1,
        ),
        throwsArgumentError,
      );
      await expectLater(
        ws.audit.finishCall(
          callId,
          status: AuditStatus.succeeded,
          elapsed: const Duration(seconds: -1),
        ),
        throwsArgumentError,
      );
      await expectLater(
        ws.audit.endRun(
          runId,
          status: AuditStatus.succeeded,
          error: 'boom',
        ),
        throwsArgumentError,
      );
      // Nothing was recorded by the rejected attempts.
      final page = await ws.audit.timeline();
      expect(page.entries, hasLength(2), reason: 'only the two starts');
    });

    test('beginCall after run end is a conflict', () async {
      await ws.audit.endRun(runId, status: AuditStatus.succeeded);
      await expectLater(
        ws.audit.beginCall(runId, name: 'late'),
        codeIs(EfsErrorCode.conflict),
      );
    });

    test('parent call in another run is rejected', () async {
      final other = await ws.audit.beginRun(agentId: 'b', sessionId: 's');
      await expectLater(
        ws.audit.beginCall(other, name: 'x', parentCallId: callId),
        throwsArgumentError,
      );
    });
  });

  group('timeline pagination + high-water', () {
    test(
      'seek pages are stable; terminals after high-water excluded',
      () async {
        final efs = await Efs.open(':memory:', const OpenOptions(create: true));
        addTearDown(efs.close);
        final ws = grantWorkspace(efs);
        final runId = await ws.audit.beginRun(agentId: 'a', sessionId: 's');
        final c1 = await ws.audit.beginCall(runId, name: 'one');
        final c2 = await ws.audit.beginCall(runId, name: 'two');
        await ws.audit.finishCall(c1, status: AuditStatus.succeeded);
        // seqs: 1 runStarted, 2 c1 start, 3 c2 start, 4 c1 end.

        final first = await ws.audit.timeline(limit: 2);
        expect(first.highWaterSeq, 4);
        expect(first.entries.map((e) => e.seq), [1, 2]);
        expect(first.hasMore, isTrue);

        // Terminals arriving mid-pagination must not leak into this session.
        await ws.audit.finishCall(c2, status: AuditStatus.succeeded);
        await ws.audit.endRun(runId, status: AuditStatus.succeeded);

        final second = await ws.audit.timeline(
          cursor: first.nextCursor,
          limit: 2,
        );
        expect(second.highWaterSeq, 4, reason: 'session high-water captured');
        expect(second.entries.map((e) => e.seq), [3, 4]);
        expect(second.hasMore, isFalse);

        final fresh = await ws.audit.timeline(limit: 100);
        expect(fresh.highWaterSeq, 6);
        expect(fresh.entries.map((e) => e.seq), [1, 2, 3, 4, 5, 6]);
        // Pending-as-of-high-water: fresh view resolves c2's terminal.
        expect(
          fresh.entries.where((e) => e.kind == TimelineKind.callEnded),
          hasLength(2),
        );
      },
    );

    test('filters by run, name, and status', () async {
      final efs = await Efs.open(':memory:', const OpenOptions(create: true));
      addTearDown(efs.close);
      final ws = grantWorkspace(efs);
      final r1 = await ws.audit.beginRun(agentId: 'a', sessionId: 's');
      final r2 = await ws.audit.beginRun(agentId: 'a', sessionId: 's');
      final c1 = await ws.audit.beginCall(r1, name: 'alpha');
      await ws.audit.beginCall(r2, name: 'beta');
      await ws.audit.finishCall(c1, status: AuditStatus.failed, error: 'no');

      final byRun = await ws.audit.timeline(runId: r1);
      expect(byRun.entries.every((e) => e.runId == r1), isTrue);
      expect(byRun.entries, hasLength(3));

      final byName = await ws.audit.timeline(name: 'beta');
      expect(byName.entries, hasLength(1));
      expect(byName.entries.single.kind, TimelineKind.callStarted);

      final byStatus = await ws.audit.timeline(status: AuditStatus.failed);
      expect(byStatus.entries, hasLength(1));
      expect(byStatus.entries.single.kind, TimelineKind.callEnded);
      expect(byStatus.entries.single.status, AuditStatus.failed);
    });

    test('limit and cursor validation', () async {
      final efs = await Efs.open(':memory:', const OpenOptions(create: true));
      addTearDown(efs.close);
      final ws = grantWorkspace(efs);
      await expectLater(ws.audit.timeline(limit: 0), throwsArgumentError);
      await expectLater(
        ws.audit.timeline(limit: 1001),
        throwsArgumentError,
      );
      await expectLater(
        ws.audit.timeline(cursor: 'garbage'),
        throwsArgumentError,
      );
    });
  });

  group('export', () {
    test('versioned NDJSON with redacted payloads and afterSeq', () async {
      final efs = await Efs.open(':memory:', const OpenOptions(create: true));
      addTearDown(efs.close);
      final ws = grantWorkspace(efs);
      final runId = await ws.audit.beginRun(agentId: 'a', sessionId: 's');
      final callId = await ws.audit.beginCall(
        runId,
        name: 'tool',
        parameters: {'secret': canary1, 'ok': 1},
      );
      await ws.audit.finishCall(
        callId,
        status: AuditStatus.succeeded,
        result: {'v': 2},
      );
      await ws.audit.endRun(runId, status: AuditStatus.succeeded);

      final lines = await ws.audit.export().toList();
      final decoded = [
        for (final line in lines) jsonDecode(line) as Map<String, dynamic>,
      ];
      expect(decoded.first, {
        'v': 1,
        'type': 'header',
        'highWaterSeq': '4',
      });
      expect(lines.join('\n'), isNot(contains(canary1)));
      final records = decoded.sublist(1);
      expect(records.map((r) => r['kind']), [
        'runStarted',
        'callStarted',
        'callEnded',
        'runEnded',
      ]);
      expect(records[0]['agentId'], 'a');
      expect(records[1]['parameters'], {
        'secret': '[redacted]',
        'ok': 1,
      });
      expect(records[2]['status'], 'succeeded');
      expect(records[2]['result'], {'v': 2});
      expect(records[2]['seq'], '3', reason: 'counters are strings');

      final tail = await ws.audit.export(afterSeq: 2).toList();
      expect(tail, hasLength(3), reason: 'header + seqs 3..4');

      await expectLater(
        ws.audit.export(afterSeq: -1).toList(),
        throwsArgumentError,
      );
    });
  });

  group('capabilities + read-only + policy', () {
    test('audit capability gates writes; read gates timeline', () async {
      final efs = await Efs.open(':memory:', const OpenOptions(create: true));
      addTearDown(efs.close);
      final reader = grantWorkspace(efs, capabilities: {Capability.read});
      final auditor = grantWorkspace(
        efs,
        capabilities: {Capability.audit},
      );

      await expectLater(
        reader.audit.beginRun(agentId: 'a', sessionId: 's'),
        codeIs(EfsErrorCode.permissionDenied),
      );
      final runId = await auditor.audit.beginRun(
        agentId: 'a',
        sessionId: 's',
      );
      await expectLater(
        auditor.audit.timeline(),
        codeIs(EfsErrorCode.permissionDenied),
      );
      expect(
        (await reader.audit.timeline(runId: runId)).entries,
        hasLength(1),
      );
    });

    test('read-only open rejects lifecycle writes', () async {
      var efs = await Efs.open(dbPath, const OpenOptions(create: true));
      final runId = await grantWorkspace(
        efs,
      ).audit.beginRun(agentId: 'a', sessionId: 's');
      await efs.close();

      efs = await Efs.open(dbPath, const OpenOptions(readOnly: true));
      addTearDown(efs.close);
      final ws = grantWorkspace(efs);
      await expectLater(
        ws.audit.beginRun(agentId: 'a', sessionId: 's'),
        codeIs(EfsErrorCode.readOnly),
      );
      await expectLater(
        ws.audit.finishCall(runId, status: AuditStatus.succeeded),
        codeIs(EfsErrorCode.readOnly),
      );
      // Reads still work; pending run NOT interrupted by a read-only open.
      final page = await ws.audit.timeline();
      expect(page.entries.map((e) => e.kind), [TimelineKind.runStarted]);
    });

    test('custom policy replaces keys and caps payload size', () async {
      final efs = await Efs.open(
        dbPath,
        const OpenOptions(
          create: true,
          auditRedaction: AuditRedactionPolicy(
            redactedKeys: {'ssn'},
            maxPayloadBytes: 48,
          ),
        ),
      );
      addTearDown(efs.close);
      final ws = grantWorkspace(efs);
      final runId = await ws.audit.beginRun(agentId: 'a', sessionId: 's');
      final callId = await ws.audit.beginCall(
        runId,
        name: 'tool',
        parameters: {'password': 'visible', 'ssn': 'hidden-value'},
      );
      await ws.audit.finishCall(
        callId,
        status: AuditStatus.succeeded,
        result: 'x' * 200,
      );

      final raw = sqlite3.open(dbPath);
      addTearDown(raw.close);
      final params =
          raw.select('SELECT params_json FROM efs_call').single['params_json']
              as String;
      expect(params, contains('visible'));
      expect(params, isNot(contains('hidden-value')));
      final result =
          raw
                  .select('SELECT result_json FROM efs_call_end')
                  .single['result_json']
              as String;
      expect(result, contains('omitted'));
      final projected = raw.select('SELECT result FROM tool_calls').single;
      expect(projected['result'] as String, contains('omitted'));
    });
  });

  group('dead-owner recovery', () {
    test('pending run/call interrupted on reopen (clean close too)', () async {
      var efs = await Efs.open(dbPath, const OpenOptions(create: true));
      final ws = grantWorkspace(efs);
      final runId = await ws.audit.beginRun(agentId: 'a', sessionId: 's');
      await ws.audit.beginCall(runId, name: 'tool');
      await efs.close();

      efs = await Efs.open(dbPath);
      final page = await grantWorkspace(efs).audit.timeline();
      expect(page.entries.map((e) => e.kind), [
        TimelineKind.runStarted,
        TimelineKind.callStarted,
        TimelineKind.callEnded,
        TimelineKind.runEnded,
      ]);
      expect(page.entries[2].status, AuditStatus.interrupted);
      expect(page.entries[3].status, AuditStatus.interrupted);
      await efs.close();

      // Recovery is idempotent: a second reopen adds nothing.
      efs = await Efs.open(dbPath);
      addTearDown(efs.close);
      final again = await grantWorkspace(efs).audit.timeline();
      expect(again.entries, hasLength(4));
    });

    test('finished records are untouched by recovery', () async {
      var efs = await Efs.open(dbPath, const OpenOptions(create: true));
      final ws = grantWorkspace(efs);
      final runId = await ws.audit.beginRun(agentId: 'a', sessionId: 's');
      final callId = await ws.audit.beginCall(runId, name: 'tool');
      await ws.audit.finishCall(
        callId,
        status: AuditStatus.succeeded,
        result: 1,
      );
      await ws.audit.endRun(runId, status: AuditStatus.succeeded);
      await efs.close();

      efs = await Efs.open(dbPath);
      addTearDown(efs.close);
      final page = await grantWorkspace(efs).audit.timeline();
      expect(page.entries, hasLength(4));
      expect(page.entries[2].status, AuditStatus.succeeded);
      expect(page.entries[3].status, AuditStatus.succeeded);
    });
  });
}
