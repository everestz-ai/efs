// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

/// CLI commands (plan §8).
///
/// Implemented: `init`, `inspect`, the FS group
/// (`ls/mkdir/cat/write/rm/tree/stat/cp/mv/ln/readlink`), the `kv`
/// group, `timeline`, `doctor` (Phase 7), and the snapshot group
/// (`snapshot`/`fork`/`diff`/`gc` managed, `export`/`import`
/// portable — Phase 8). Only `mount`/`unmount` remain
/// [PlannedCommand] stubs (exit 78, Phase 11). Managed selection
/// is `--workspace NAME --repo DIR`;
/// until then `--workspace` is an explicit unsupported error, never a
/// silent fallback. `--workspace` XOR `--db` is enforced everywhere.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:args/command_runner.dart';
import 'package:efs/efs.dart';

import 'exit_codes.dart';
import 'output.dart';

/// Base class wiring a command to the shared [CliOutput] and the
/// runner's global options (`--json`, `--db`, `--workspace`, `--repo`).
abstract class EfsCommand extends Command<int> {
  /// Creates a command writing to [output].
  EfsCommand(this.output);

  /// Shared output sink.
  final CliOutput output;

  /// Syncs `output.json` from the global `--json` flag.
  void syncJsonMode() {
    output.json = globalResults?.flag('json') ?? false;
  }

  /// Global `--db` value, if given.
  String? get dbOption => globalResults?.option('db');

  /// Global `--workspace` value, if given.
  String? get workspaceOption => globalResults?.option('workspace');

  /// Global `--repo` value, if given.
  String? get repoOption => globalResults?.option('repo');

  /// Enforces `--workspace` XOR `--db` (usage error, exit 64).
  void requireUnambiguousTarget() {
    if (workspaceOption != null && dbOption != null) {
      throw UsageException(
        '--workspace and --db are mutually exclusive',
        usage,
      );
    }
  }

  /// Returns the bare-mode `--db` file for this scaffold.
  ///
  /// Throws [UsageException] when neither selector is given, and an
  /// `unsupported` [EfsException] (exit 78) for managed `--workspace`
  /// selection, which arrives in Phase 8.
  String requireDbPath() {
    requireUnambiguousTarget();
    final db = dbOption;
    if (db != null) return db;
    if (workspaceOption != null) {
      throw const EfsException.unsupported(
        'managed workspaces (--workspace/--repo) arrive in Phase 8; '
        'this scaffold supports bare-mode --db FILE',
      );
    }
    throw UsageException(
      'missing target: pass --db FILE '
      '(managed --workspace selection arrives in Phase 8)',
      usage,
    );
  }

  /// Opens the bare-mode workspace for a command with an admin grant;
  /// the caller must close `efs` (try/finally). The CLI is a trusted
  /// host process, so it issues itself full capabilities (plan §12).
  Future<({Efs efs, Workspace workspace})> openForCommand({
    bool readOnly = false,
  }) async {
    final dbPath = requireDbPath();
    final efs = await Efs.open(dbPath, OpenOptions(readOnly: readOnly));
    return (
      efs: efs,
      workspace: efs.workspace(
        WorkspaceGrant(
          workspaceId: efs.info.workspaceId,
          capabilities: {Capability.admin},
        ),
      ),
    );
  }

  /// Requires exactly [expected] positional arguments (usage error 64).
  void requireArgs(List<String> args, int expected, String form) {
    if (args.length != expected) {
      throw UsageException('usage: $form', usage);
    }
  }

  /// Raw byte streams and `--json` envelopes are mutually exclusive
  /// (plan §8): `cat`/`write` refuse machine mode.
  void refuseJsonForStream() {
    if (output.json) {
      throw UsageException(
        '--json cannot be combined with raw byte streaming',
        usage,
      );
    }
  }

  /// Whether either managed selector was given.
  bool get managedSelected => workspaceOption != null || repoOption != null;

  /// Requires a complete managed selection (`--workspace` + `--repo`).
  /// Bare mode (only `--db`, or nothing) is an `unsupported` error
  /// naming the managed requirement (exit 78), matching the planned
  /// surface contract for catalog-only operations.
  ({String repo, String name}) requireManagedSelection() {
    requireUnambiguousTarget();
    final repo = repoOption;
    final workspaceName = workspaceOption;
    if (repo == null && workspaceName == null) {
      throw EfsException.unsupported(
        '$name requires a managed workspace '
        '(--workspace NAME --repo DIR)',
      );
    }
    if (repo == null || workspaceName == null) {
      throw UsageException(
        '--workspace and --repo must be given together',
        usage,
      );
    }
    return (repo: repo, name: workspaceName);
  }

  /// Opens the selected workspace: managed (`--workspace`/`--repo`)
  /// when selected, otherwise bare-mode `--db`. Caller closes `efs`.
  Future<({Efs efs, Workspace workspace})> openSelected({
    bool create = false,
    bool readOnly = false,
  }) async {
    if (managedSelected) {
      final selection = requireManagedSelection();
      final efs = await Efs.openWorkspace(
        selection.repo,
        selection.name,
        OpenOptions(create: create, readOnly: readOnly),
      );
      return (
        efs: efs,
        workspace: efs.workspace(
          WorkspaceGrant(
            workspaceId: efs.info.workspaceId,
            capabilities: {Capability.admin},
          ),
        ),
      );
    }
    final dbPath = requireDbPath();
    final efs = await Efs.open(
      dbPath,
      OpenOptions(create: create, readOnly: readOnly),
    );
    return (
      efs: efs,
      workspace: efs.workspace(
        WorkspaceGrant(
          workspaceId: efs.info.workspaceId,
          capabilities: {Capability.admin},
        ),
      ),
    );
  }

  /// Parses a positive-integer command option (usage error 64).
  int parsePositiveOption(String? raw, int fallback, String flag) {
    if (raw == null) return fallback;
    final value = int.tryParse(raw);
    if (value == null || value <= 0) {
      throw UsageException('$flag must be a positive integer', usage);
    }
    return value;
  }

  /// Structured JSON view of an opened workspace. 64-bit-capable values
  /// (revision, chunk size) are decimal strings per the JSON DTO rule
  /// (plan §5): `revision`/`chunkSize` here are small today but the
  /// encoding is pinned now.
  Map<String, Object?> workspaceJson(Efs efs) {
    final info = efs.info;
    return {
      'schemaVersion': 1,
      'db': info.path,
      'workspaceId': info.workspaceId,
      'epoch': info.epoch,
      'revision': '${info.revision}',
      'chunkSize': '${info.chunkSize}',
      'portableSchemaVersion': info.schemaVersion,
      'profile': info.profile,
      'readOnly': info.readOnly,
    };
  }

  /// Human-readable view of an opened workspace.
  void writeWorkspaceText(Efs efs) {
    final info = efs.info;
    output
      ..data('database: ${info.path}')
      ..data('workspace: ${info.workspaceId}')
      ..data('epoch: ${info.epoch}')
      ..data('revision: ${info.revision}')
      ..data('chunk_size: ${info.chunkSize}')
      ..data('schema_version: ${info.schemaVersion}')
      ..data('profile: ${info.profile}')
      ..data('read_only: ${info.readOnly}');
  }
}

/// `efs init --db FILE | --workspace NAME --repo DIR` — creates a new
/// workspace (bare file or managed repository entry). Never
/// overwrites (`alreadyExists`, exit 73).
final class InitCommand extends EfsCommand {
  /// Creates the init command.
  InitCommand(super.output);

  @override
  String get name => 'init';

  @override
  String get description =>
      'Create a new workspace (--db FILE, or --workspace NAME --repo DIR). '
      'Refuses to overwrite.';

  @override
  bool get takesArguments => false;

  @override
  Future<int> run() async {
    syncJsonMode();
    requireUnambiguousTarget();
    if (managedSelected) {
      final selection = requireManagedSelection();
      // No-overwrite: an existing workspace resolves without create.
      try {
        final existing = await Efs.openWorkspace(
          selection.repo,
          selection.name,
          const OpenOptions(readOnly: true),
        );
        await existing.close();
        throw const EfsException(
          EfsErrorCode.alreadyExists,
          'init will not overwrite an existing workspace',
        );
      } on EfsException catch (error) {
        if (error.code != EfsErrorCode.notFound) rethrow;
      }
      final efs = await Efs.openWorkspace(
        selection.repo,
        selection.name,
        const OpenOptions(create: true),
      );
      try {
        if (output.json) {
          output.jsonObject(workspaceJson(efs));
        } else {
          output.data('initialized: ${selection.name}');
          writeWorkspaceText(efs);
        }
        return exitOk;
      } finally {
        await efs.close();
      }
    }
    final dbPath = requireDbPath();
    if (File(dbPath).existsSync()) {
      throw const EfsException(
        EfsErrorCode.alreadyExists,
        'init will not overwrite an existing file',
      );
    }
    final efs = await Efs.open(dbPath, const OpenOptions(create: true));
    try {
      if (output.json) {
        output.jsonObject(workspaceJson(efs));
      } else {
        output.data('initialized: $dbPath');
        writeWorkspaceText(efs);
      }
      return exitOk;
    } finally {
      await efs.close();
    }
  }
}

/// `efs inspect --db FILE | --workspace NAME --repo DIR` — prints
/// workspace identity/configuration. Read-only in effect.
final class InspectCommand extends EfsCommand {
  /// Creates the inspect command.
  InspectCommand(super.output);

  @override
  String get name => 'inspect';

  @override
  String get description =>
      'Inspect a workspace (--db FILE, or --workspace NAME --repo DIR).';

  @override
  bool get takesArguments => false;

  @override
  Future<int> run() async {
    syncJsonMode();
    final opened = await openSelected(readOnly: true);
    try {
      if (output.json) {
        output.jsonObject(workspaceJson(opened.efs));
      } else {
        writeWorkspaceText(opened.efs);
      }
      return exitOk;
    } finally {
      await opened.efs.close();
    }
  }
}

/// `efs kv get|set|delete|list|cas` — Phase 5 KV operations on the
/// bare-mode database (`--db FILE`).
///
/// Values: `set`/`cas` take a literal string value by default, or a
/// JSON document with `--json-value`. `get` prints the JSON encoding
/// of the value (base64 for binary entries in named namespaces).
/// Missing keys exit 66; CAS mismatches exit 75 (see `exit_codes.dart`).
/// `--json` emits structured envelopes with string-encoded counters.
final class KvCommand extends EfsCommand {
  /// Creates the kv command.
  KvCommand(super.output) {
    argParser
      ..addOption(
        'namespace',
        valueHelp: 'NAME',
        help: 'KV namespace (default: the portable default namespace).',
      )
      ..addOption(
        'prefix',
        valueHelp: 'PREFIX',
        help: 'List only keys with this prefix.',
      )
      ..addOption(
        'limit',
        valueHelp: 'N',
        help: 'Max list entries (default 100).',
      )
      ..addOption('cursor', valueHelp: 'CURSOR', help: 'List resume cursor.')
      ..addOption(
        'ttl-ms',
        valueHelp: 'MS',
        help: 'Time-to-live in milliseconds (set/cas).',
      )
      ..addFlag(
        'json-value',
        help: 'Parse the VALUE argument as JSON (set/cas).',
      )
      ..addFlag('expected-absent', help: 'CAS: assert the key is absent (cas).')
      ..addOption(
        'expected-epoch',
        valueHelp: 'EPOCH',
        help: 'CAS: expected version epoch.',
      )
      ..addOption(
        'expected-revision',
        valueHelp: 'N',
        help: 'CAS: expected version revision (with --expected-epoch).',
      );
  }

  @override
  String get name => 'kv';

  @override
  String get description =>
      'Key/value operations: kv get|set|delete|list|cas KEY [VALUE].';

  @override
  Future<int> run() async {
    syncJsonMode();
    final rest = argResults!.rest;
    if (rest.isEmpty) {
      throw UsageException(
        'missing kv subcommand: get|set|delete|list|cas',
        usage,
      );
    }
    final subcommand = rest.first;
    final args = rest.sublist(1);
    final dbPath = requireDbPath();
    final efs = await Efs.open(dbPath);
    try {
      final workspace = efs.workspace(
        WorkspaceGrant(
          workspaceId: efs.info.workspaceId,
          capabilities: {Capability.admin},
        ),
      );
      final namespace = workspace.namespace(
        argResults!.option('namespace') ?? defaultKvNamespace,
      );
      final code = switch (subcommand) {
        'get' => await _get(namespace, args),
        'set' => await _set(namespace, args),
        'delete' => await _delete(namespace, args),
        'list' => await _list(namespace, args),
        'cas' => await _cas(namespace, args),
        _ => throw UsageException('unknown kv subcommand: $subcommand', usage),
      };
      return code;
    } finally {
      await efs.close();
    }
  }

  Duration? _ttl() {
    final raw = argResults!.option('ttl-ms');
    if (raw == null) return null;
    final ms = int.tryParse(raw);
    if (ms == null || ms <= 0) {
      throw UsageException('--ttl-ms must be a positive integer', usage);
    }
    return Duration(milliseconds: ms);
  }

  Object? _typedValue(String raw) {
    if (!argResults!.flag('json-value')) return raw;
    try {
      return jsonDecode(raw);
    } on FormatException {
      throw UsageException('--json-value requires a valid JSON VALUE', usage);
    }
  }

  void _requireArity(List<String> args, int expected, String form) {
    if (args.length != expected) {
      throw UsageException('usage: kv $form', usage);
    }
  }

  /// JSON-safe view of an entry value (binary entries become base64).
  Object? _jsonValue(KvEntry entry) {
    final value = entry.value;
    if (value is Uint8List) {
      return {'\$binaryBase64': base64Encode(value)};
    }
    return value;
  }

  void _writeEntryText(KvEntry entry) {
    final value = entry.value;
    final rendered = value is Uint8List
        ? base64Encode(value)
        : jsonEncode(value);
    output.data(rendered);
  }

  Map<String, Object?> _entryJson(KvEntry entry) => {
    'key': entry.key,
    'value': _jsonValue(entry),
    'epoch': entry.version.epoch,
    'revision': '${entry.version.revision}',
    if (entry.expiresAt != null)
      'expiresAt': entry.expiresAt!.toUtc().toIso8601String(),
  };

  Future<int> _get(KvNamespace namespace, List<String> args) async {
    _requireArity(args, 1, 'get KEY');
    final entry = await namespace.get(args.single);
    if (entry == null) {
      throw EfsException(
        EfsErrorCode.notFound,
        'key not found',
        path: args.single,
      );
    }
    if (output.json) {
      output.jsonObject(_entryJson(entry));
    } else {
      _writeEntryText(entry);
    }
    return exitOk;
  }

  Future<int> _set(KvNamespace namespace, List<String> args) async {
    _requireArity(args, 2, 'set KEY VALUE');
    final entry = await namespace.set(
      args[0],
      _typedValue(args[1]),
      ttl: _ttl(),
    );
    if (output.json) {
      output.jsonObject(_entryJson(entry));
    } else {
      output.data('set\t${entry.key}\t${entry.version}');
    }
    return exitOk;
  }

  Future<int> _delete(KvNamespace namespace, List<String> args) async {
    _requireArity(args, 1, 'delete KEY');
    final removed = await namespace.delete(args.single);
    if (!removed) {
      throw EfsException(
        EfsErrorCode.notFound,
        'key not found',
        path: args.single,
      );
    }
    if (output.json) {
      output.jsonObject({'key': args.single, 'deleted': true});
    } else {
      output.data('deleted\t${args.single}');
    }
    return exitOk;
  }

  Future<int> _list(KvNamespace namespace, List<String> args) async {
    _requireArity(args, 0, 'list');
    final rawLimit = argResults!.option('limit');
    final limit = rawLimit == null ? 100 : int.tryParse(rawLimit);
    if (limit == null || limit < 1) {
      throw UsageException('--limit must be a positive integer', usage);
    }
    final page = await namespace.list(
      prefix: argResults!.option('prefix'),
      cursor: argResults!.option('cursor'),
      limit: limit,
    );
    if (output.json) {
      output.jsonObject({
        'entries': [for (final entry in page.entries) _entryJson(entry)],
        'nextCursor': page.nextCursor,
      });
    } else {
      for (final entry in page.entries) {
        final value = entry.value;
        final rendered = value is Uint8List
            ? base64Encode(value)
            : jsonEncode(value);
        output.data('${entry.key}\t$rendered');
      }
      if (page.nextCursor != null) {
        output.data('cursor:\t${page.nextCursor}');
      }
    }
    return exitOk;
  }

  Future<int> _cas(KvNamespace namespace, List<String> args) async {
    _requireArity(args, 2, 'cas KEY VALUE');
    final absent = argResults!.flag('expected-absent');
    final epoch = argResults!.option('expected-epoch');
    final revisionRaw = argResults!.option('expected-revision');
    final KvVersion? expected;
    if (absent && (epoch != null || revisionRaw != null)) {
      throw UsageException(
        '--expected-absent cannot combine with --expected-epoch/--expected-revision',
        usage,
      );
    } else if (absent) {
      expected = null;
    } else if (epoch != null && revisionRaw != null) {
      final revision = int.tryParse(revisionRaw);
      if (revision == null || revision < 0) {
        throw UsageException(
          '--expected-revision must be a non-negative integer',
          usage,
        );
      }
      expected = KvVersion(epoch: epoch, revision: revision);
    } else {
      throw UsageException(
        'cas requires --expected-absent or --expected-epoch + --expected-revision',
        usage,
      );
    }
    final entry = await namespace.compareAndSwap(
      args[0],
      expected,
      _typedValue(args[1]),
      ttl: _ttl(),
    );
    if (entry == null) {
      throw EfsException(
        EfsErrorCode.conflict,
        'KV version precondition failed',
        path: args[0],
      );
    }
    if (output.json) {
      output.jsonObject(_entryJson(entry));
    } else {
      output.data('set\t${entry.key}\t${entry.version}');
    }
    return exitOk;
  }
}

String _permOctal(int mode) =>
    '0${(mode & 0x1FF).toRadixString(8).padLeft(3, '0')}';

Map<String, Object?> _statJson(String path, FileStat stat) => {
  'path': path,
  'type': stat.type.name,
  'ino': '${stat.ino}',
  'generation': stat.generation,
  'mode': stat.mode & 0x1FF,
  'modeOctal': _permOctal(stat.mode),
  'links': '${stat.linkCount}',
  'size': '${stat.size}',
  'uid': stat.uid,
  'gid': stat.gid,
  'accessed': stat.accessed.toUtc().toIso8601String(),
  'modified': stat.modified.toUtc().toIso8601String(),
  'changed': stat.changed.toUtc().toIso8601String(),
  'revision': '${stat.revision}',
};

void _writeStatText(CliOutput output, String path, FileStat stat) {
  output
    ..data('path:\t$path')
    ..data('type:\t${stat.type.name}')
    ..data('inode:\t${stat.ino}')
    ..data('mode:\t${_permOctal(stat.mode)}')
    ..data('links:\t${stat.linkCount}')
    ..data('size:\t${stat.size}')
    ..data('uid:\t${stat.uid}')
    ..data('gid:\t${stat.gid}')
    ..data('accessed:\t${stat.accessed.toUtc().toIso8601String()}')
    ..data('modified:\t${stat.modified.toUtc().toIso8601String()}')
    ..data('changed:\t${stat.changed.toUtc().toIso8601String()}')
    ..data('revision:\t${stat.revision}');
}

/// `efs ls [PATH]` — list a virtual directory (default `/`).
final class LsCommand extends EfsCommand {
  /// Creates the ls command.
  LsCommand(super.output) {
    argParser
      ..addOption('cursor', valueHelp: 'CURSOR', help: 'List resume cursor.')
      ..addOption(
        'limit',
        valueHelp: 'N',
        help: 'Max entries per page (default 100).',
      );
  }

  @override
  String get name => 'ls';

  @override
  String get description => 'List a virtual directory (default /).';

  @override
  Future<int> run() async {
    syncJsonMode();
    final rest = argResults!.rest;
    if (rest.length > 1) {
      throw UsageException('usage: ls [PATH]', usage);
    }
    final path = rest.isEmpty ? '/' : rest.single;
    final limit = parsePositiveOption(
      argResults!.option('limit'),
      100,
      '--limit',
    );
    final opened = await openForCommand(readOnly: true);
    try {
      final page = await opened.workspace.fs.list(
        path,
        cursor: argResults!.option('cursor'),
        limit: limit,
      );
      if (output.json) {
        output.jsonObject({
          'path': path,
          'entries': [
            for (final entry in page.entries)
              {
                'name': entry.name,
                // 64-bit-capable counters are decimal strings (§5).
                'ino': '${entry.ino}',
                'type': entry.type.name,
              },
          ],
          'nextCursor': page.nextCursor,
          'revision': '${page.revision}',
        });
      } else {
        for (final entry in page.entries) {
          output.data(entry.name);
        }
        if (page.nextCursor != null) {
          output.data('cursor:\t${page.nextCursor}');
        }
      }
      return exitOk;
    } finally {
      await opened.efs.close();
    }
  }
}

/// `efs mkdir [-p] PATH` — create a virtual directory.
final class MkdirCommand extends EfsCommand {
  /// Creates the mkdir command.
  MkdirCommand(super.output) {
    argParser.addFlag(
      'parents',
      abbr: 'p',
      help: 'Create missing ancestors (atomic with the mkdir).',
    );
  }

  @override
  String get name => 'mkdir';

  @override
  String get description => 'Create a virtual directory.';

  @override
  Future<int> run() async {
    syncJsonMode();
    final rest = argResults!.rest;
    requireArgs(rest, 1, 'mkdir [-p] PATH');
    final opened = await openForCommand();
    try {
      await opened.workspace.fs.mkdir(
        rest.single,
        parents: argResults!.flag('parents'),
      );
      if (output.json) {
        output.jsonObject({'path': rest.single, 'created': true});
      } else {
        output.data('mkdir\t${rest.single}');
      }
      return exitOk;
    } finally {
      await opened.efs.close();
    }
  }
}

/// `efs cat PATH` — stream a virtual file's raw bytes to stdout.
final class CatCommand extends EfsCommand {
  /// Creates the cat command.
  CatCommand(super.output);

  @override
  String get name => 'cat';

  @override
  String get description =>
      'Stream a virtual file to stdout as raw bytes (no --json).';

  @override
  Future<int> run() async {
    syncJsonMode();
    refuseJsonForStream();
    final rest = argResults!.rest;
    requireArgs(rest, 1, 'cat PATH');
    final opened = await openForCommand(readOnly: true);
    try {
      await for (final chunk in opened.workspace.fs.openRead(rest.single)) {
        output.bytes(chunk);
      }
      return exitOk;
    } finally {
      await opened.efs.close();
    }
  }
}

/// `efs write [-p] PATH` — stream stdin into a virtual file.
///
/// Publication is the engine's staged atomic replace (new inode;
/// existing handles/other hard links keep the old content). `--json`
/// is refused: the input is a raw byte stream (plan §8).
final class WriteCommand extends EfsCommand {
  /// Creates the write command.
  WriteCommand(super.output) {
    argParser.addFlag(
      'parents',
      abbr: 'p',
      help: 'Create missing parent directories.',
    );
  }

  @override
  String get name => 'write';

  @override
  String get description =>
      'Write stdin (raw bytes) to a virtual file, atomically staged.';

  @override
  Future<int> run() async {
    syncJsonMode();
    refuseJsonForStream();
    final rest = argResults!.rest;
    requireArgs(rest, 1, 'write [-p] PATH');
    final opened = await openForCommand();
    try {
      await opened.workspace.fs.replaceFileStream(
        rest.single,
        output.stdinBytes,
        options: WriteFileOptions(
          createParents: argResults!.flag('parents'),
        ),
      );
      return exitOk;
    } finally {
      await opened.efs.close();
    }
  }
}

/// `efs rm [-r] PATH` — remove a file, symlink, or tree.
final class RmCommand extends EfsCommand {
  /// Creates the rm command.
  RmCommand(super.output) {
    argParser.addFlag(
      'recursive',
      abbr: 'r',
      help: 'Remove a directory tree (bounded atomic limit applies).',
    );
  }

  @override
  String get name => 'rm';

  @override
  String get description => 'Remove a virtual file, symlink, or tree.';

  @override
  Future<int> run() async {
    syncJsonMode();
    final rest = argResults!.rest;
    requireArgs(rest, 1, 'rm [-r] PATH');
    final opened = await openForCommand();
    try {
      await opened.workspace.fs.remove(
        rest.single,
        recursive: argResults!.flag('recursive'),
      );
      if (output.json) {
        output.jsonObject({'path': rest.single, 'removed': true});
      } else {
        output.data('removed\t${rest.single}');
      }
      return exitOk;
    } finally {
      await opened.efs.close();
    }
  }
}

/// `efs tree [PATH] [--max-depth N]` — indented recursive listing.
final class TreeCommand extends EfsCommand {
  /// Creates the tree command.
  TreeCommand(super.output) {
    argParser.addOption(
      'max-depth',
      valueHelp: 'N',
      help: 'Maximum depth below PATH (default 512).',
    );
  }

  @override
  String get name => 'tree';

  @override
  String get description => 'Print a virtual directory tree (default /).';

  /// Node budget for one tree walk (mirrors the engine recursive cap).
  static const _maxNodes = 100000;

  @override
  Future<int> run() async {
    syncJsonMode();
    final rest = argResults!.rest;
    if (rest.length > 1) {
      throw UsageException('usage: tree [PATH] [--max-depth N]', usage);
    }
    final root = rest.isEmpty ? '/' : rest.single;
    final maxDepth = parsePositiveOption(
      argResults!.option('max-depth'),
      512,
      '--max-depth',
    );
    final opened = await openForCommand(readOnly: true);
    try {
      final fs = opened.workspace.fs;
      final records = <({String path, FileType type, int depth})>[];
      var nodes = 0;

      Future<void> walk(String dirPath, int depth) async {
        String? cursor;
        while (true) {
          final page = await fs.list(dirPath, cursor: cursor, limit: 1000);
          for (final entry in page.entries) {
            if (++nodes > _maxNodes) {
              throw const EfsException(
                EfsErrorCode.quotaExceeded,
                'tree exceeds the node budget',
              );
            }
            final childPath = dirPath == '/'
                ? '/${entry.name}'
                : '$dirPath/${entry.name}';
            records.add((path: childPath, type: entry.type, depth: depth));
            if (entry.type == FileType.directory && depth < maxDepth) {
              await walk(childPath, depth + 1);
            }
          }
          cursor = page.nextCursor;
          if (cursor == null) return;
        }
      }

      await walk(root, 1);
      if (output.json) {
        output.jsonObject({
          'path': root,
          'entries': [
            for (final record in records)
              {
                'path': record.path,
                'type': record.type.name,
                'depth': record.depth,
              },
          ],
        });
      } else {
        output.data(root);
        for (final record in records) {
          final name = record.path.split('/').last;
          final suffix = switch (record.type) {
            FileType.directory => '/',
            FileType.symlink => ' -> ${await _tryReadLink(fs, record.path)}',
            _ => '',
          };
          output.data('${'  ' * record.depth}$name$suffix');
        }
      }
      return exitOk;
    } finally {
      await opened.efs.close();
    }
  }

  Future<String> _tryReadLink(VirtualFileSystem fs, String path) async {
    try {
      return await fs.readLink(path);
    } on EfsException {
      return '?';
    }
  }
}

/// `efs stat [--lstat] PATH` — print virtual file metadata.
final class StatCommand extends EfsCommand {
  /// Creates the stat command.
  StatCommand(super.output) {
    argParser.addFlag(
      'lstat',
      help: 'Do not follow a final-component symlink.',
    );
  }

  @override
  String get name => 'stat';

  @override
  String get description => 'Print virtual file metadata.';

  @override
  Future<int> run() async {
    syncJsonMode();
    final rest = argResults!.rest;
    requireArgs(rest, 1, 'stat [--lstat] PATH');
    final opened = await openForCommand(readOnly: true);
    try {
      final stat = argResults!.flag('lstat')
          ? await opened.workspace.fs.lstat(rest.single)
          : await opened.workspace.fs.stat(rest.single);
      if (output.json) {
        output.jsonObject(_statJson(rest.single, stat));
      } else {
        _writeStatText(output, rest.single, stat);
      }
      return exitOk;
    } finally {
      await opened.efs.close();
    }
  }
}

/// `efs cp [-r] SRC DST` — copy within the virtual filesystem.
final class CpCommand extends EfsCommand {
  /// Creates the cp command.
  CpCommand(super.output) {
    argParser.addFlag(
      'recursive',
      abbr: 'r',
      help: 'Copy a tree (symlinks are copied as symlinks).',
    );
  }

  @override
  String get name => 'cp';

  @override
  String get description => 'Copy within the virtual filesystem.';

  @override
  Future<int> run() async {
    syncJsonMode();
    final rest = argResults!.rest;
    requireArgs(rest, 2, 'cp [-r] SRC DST');
    final opened = await openForCommand();
    try {
      final recursive = argResults!.flag('recursive');
      await opened.workspace.fs.copy(rest[0], rest[1], recursive: recursive);
      if (output.json) {
        output.jsonObject({
          'source': rest[0],
          'destination': rest[1],
          'recursive': recursive,
        });
      } else {
        output.data('copied\t${rest[0]}\t${rest[1]}');
      }
      return exitOk;
    } finally {
      await opened.efs.close();
    }
  }
}

/// `efs mv SRC DST` — move/rename within the virtual filesystem.
final class MvCommand extends EfsCommand {
  /// Creates the mv command.
  MvCommand(super.output);

  @override
  String get name => 'mv';

  @override
  String get description => 'Move/rename within the virtual filesystem.';

  @override
  Future<int> run() async {
    syncJsonMode();
    final rest = argResults!.rest;
    requireArgs(rest, 2, 'mv SRC DST');
    final opened = await openForCommand();
    try {
      await opened.workspace.fs.rename(rest[0], rest[1]);
      if (output.json) {
        output.jsonObject({'source': rest[0], 'destination': rest[1]});
      } else {
        output.data('moved\t${rest[0]}\t${rest[1]}');
      }
      return exitOk;
    } finally {
      await opened.efs.close();
    }
  }
}

/// `efs ln SRC DST` — create a hard link.
final class LnCommand extends EfsCommand {
  /// Creates the ln command.
  LnCommand(super.output);

  @override
  String get name => 'ln';

  @override
  String get description => 'Create a hard link to a virtual file/symlink.';

  @override
  Future<int> run() async {
    syncJsonMode();
    final rest = argResults!.rest;
    requireArgs(rest, 2, 'ln SRC DST');
    final opened = await openForCommand();
    try {
      await opened.workspace.fs.link(rest[0], rest[1]);
      if (output.json) {
        output.jsonObject({'source': rest[0], 'destination': rest[1]});
      } else {
        output.data('linked\t${rest[0]}\t${rest[1]}');
      }
      return exitOk;
    } finally {
      await opened.efs.close();
    }
  }
}

/// `efs readlink PATH` — print a symbolic link target.
final class ReadlinkCommand extends EfsCommand {
  /// Creates the readlink command.
  ReadlinkCommand(super.output);

  @override
  String get name => 'readlink';

  @override
  String get description => 'Print a symbolic link target.';

  @override
  Future<int> run() async {
    syncJsonMode();
    final rest = argResults!.rest;
    requireArgs(rest, 1, 'readlink PATH');
    final opened = await openForCommand(readOnly: true);
    try {
      final target = await opened.workspace.fs.readLink(rest.single);
      if (output.json) {
        output.jsonObject({'path': rest.single, 'target': target});
      } else {
        output.data(target);
      }
      return exitOk;
    } finally {
      await opened.efs.close();
    }
  }
}

/// `efs timeline [--cursor C] [--limit N] [--run-id ID] [--name NAME]
/// [--status STATUS]` — the tool-call audit timeline (plan §7).
final class TimelineCommand extends EfsCommand {
  /// Creates the timeline command.
  TimelineCommand(super.output) {
    argParser
      ..addOption(
        'cursor',
        valueHelp: 'CURSOR',
        help: 'Timeline resume cursor.',
      )
      ..addOption(
        'limit',
        valueHelp: 'N',
        help: 'Max entries per page (default 100, max 1000).',
      )
      ..addOption('run-id', valueHelp: 'ID', help: 'Restrict to one run.')
      ..addOption('name', valueHelp: 'NAME', help: 'Restrict to a call name.')
      ..addOption(
        'status',
        valueHelp: 'STATUS',
        help: 'succeeded|failed|cancelled|interrupted',
      );
  }

  @override
  String get name => 'timeline';

  @override
  String get description => 'Print the tool-call audit timeline.';

  @override
  Future<int> run() async {
    syncJsonMode();
    if (argResults!.rest.isNotEmpty) {
      throw UsageException('timeline takes no positional arguments', usage);
    }
    final limit = parsePositiveOption(
      argResults!.option('limit'),
      100,
      '--limit',
    );
    if (limit > 1000) {
      throw UsageException('--limit must be at most 1000', usage);
    }
    final statusRaw = argResults!.option('status');
    final status = statusRaw == null
        ? null
        : AuditStatus.values.asNameMap()[statusRaw] ??
              (throw UsageException(
                '--status must be succeeded|failed|cancelled|interrupted',
                usage,
              ));
    final opened = await openForCommand(readOnly: true);
    try {
      final page = await opened.workspace.audit.timeline(
        cursor: argResults!.option('cursor'),
        limit: limit,
        runId: argResults!.option('run-id'),
        name: argResults!.option('name'),
        status: status,
      );
      if (output.json) {
        output.jsonObject({
          'entries': [
            for (final entry in page.entries)
              {
                'seq': '${entry.seq}',
                'kind': entry.kind.name,
                'id': entry.id,
                if (entry.name != null) 'name': entry.name,
                if (entry.status != null) 'status': entry.status!.name,
                if (entry.runId != null) 'runId': entry.runId,
                if (entry.callId != null) 'callId': entry.callId,
                'timeUs': '${entry.timeUs}',
                'time': DateTime.fromMicrosecondsSinceEpoch(
                  entry.timeUs,
                  isUtc: true,
                ).toIso8601String(),
              },
          ],
          'nextCursor': page.nextCursor,
          'highWaterSeq': '${page.highWaterSeq}',
        });
      } else {
        for (final entry in page.entries) {
          final time = DateTime.fromMicrosecondsSinceEpoch(
            entry.timeUs,
            isUtc: true,
          ).toIso8601String();
          output.data(
            '${entry.seq}\t${entry.kind.name}\t${entry.id}\t'
            '${entry.name ?? '-'}\t${entry.status?.name ?? '-'}\t$time',
          );
        }
        if (page.nextCursor != null) {
          output.data('cursor:\t${page.nextCursor}');
        }
      }
      return exitOk;
    } finally {
      await opened.efs.close();
    }
  }
}

/// `efs doctor [--quick]` — read-only workspace verification.
///
/// Exit 0 when the report is clean; 74 (I/O/integrity) when any
/// error-severity finding exists. `--quick` runs the cheap tier.
final class DoctorCommand extends EfsCommand {
  /// Creates the doctor command.
  DoctorCommand(super.output) {
    argParser.addFlag(
      'quick',
      help: 'Run the cheap quick_check tier instead of the deep tier.',
    );
  }

  @override
  String get name => 'doctor';

  @override
  String get description =>
      'Verify workspace integrity (read-only; deep by default).';

  @override
  Future<int> run() async {
    syncJsonMode();
    if (argResults!.rest.isNotEmpty) {
      throw UsageException('doctor takes no positional arguments', usage);
    }
    final mode = argResults!.flag('quick') ? DoctorMode.quick : DoctorMode.deep;
    final opened = await openForCommand(readOnly: true);
    try {
      final report = await opened.workspace.doctor(mode: mode);
      if (output.json) {
        output.jsonObject({
          'mode': report.mode.name,
          'ok': report.ok,
          'truncated': report.truncated,
          'inodesChecked': '${report.inodesChecked}',
          'dentriesChecked': '${report.dentriesChecked}',
          'chunksChecked': '${report.chunksChecked}',
          'findings': [
            for (final finding in report.findings)
              {
                'severity': finding.severity.name,
                'code': finding.code,
                'message': finding.message,
              },
          ],
        });
      } else {
        output.data(
          report.ok
              ? 'ok\t${report.mode.name}'
              : 'FAILED\t${report.mode.name}\t'
                    '${report.findings.where((f) => f.severity == DoctorSeverity.error).length} error(s)',
        );
        for (final finding in report.findings) {
          output.data(
            '${finding.severity.name}\t${finding.code}\t${finding.message}',
          );
        }
        if (report.truncated) {
          output.data('truncated\tfindings capped at $maxDoctorFindings');
        }
      }
      return report.ok ? exitOk : exitIo;
    } finally {
      await opened.efs.close();
    }
  }
}

Map<String, Object?> _snapshotInfoJson(SnapshotInfo info) => {
  'id': info.id,
  'name': info.name,
  'sourceEpoch': info.sourceEpoch,
  'sourceRevision': '${info.sourceRevision}',
  'auditSeq': '${info.auditSeq}',
  'capturedAt': info.capturedAt.toUtc().toIso8601String(),
  'byteSize': '${info.byteSize}',
  'digest': info.digest,
};

Map<String, Object?> _artifactJson(SnapshotArtifact artifact) => {
  'path': artifact.path,
  'sourceEpoch': artifact.sourceEpoch,
  'sourceRevision': '${artifact.sourceRevision}',
  'auditSeq': '${artifact.auditSeq}',
  'capturedAt': artifact.capturedAt.toUtc().toIso8601String(),
  'byteSize': '${artifact.byteSize}',
  'digest': artifact.digest,
};

/// `efs snapshot create|list|restore` — catalog snapshots in managed
/// mode; bare mode supports `create --to FILE` only (Phase 8a/8b).
final class SnapshotCommand extends EfsCommand {
  /// Creates the snapshot command.
  SnapshotCommand(super.output) {
    argParser.addOption(
      'to',
      valueHelp: 'FILE',
      help: 'Bare-mode artifact destination for create (--db only).',
    );
  }

  @override
  String get name => 'snapshot';

  @override
  String get description =>
      'Snapshot operations: create NAME | create --to FILE (bare) | '
      'list | restore NAME.';

  @override
  Future<int> run() async {
    syncJsonMode();
    final rest = argResults!.rest;
    if (rest.isEmpty) {
      throw UsageException(
        'missing snapshot subcommand: create|list|restore',
        usage,
      );
    }
    final args = rest.sublist(1);
    return switch (rest.first) {
      'create' => _create(args),
      'list' => _list(args),
      'restore' => _restore(args),
      _ => throw UsageException(
        'unknown snapshot subcommand: ${rest.first}',
        usage,
      ),
    };
  }

  Future<int> _create(List<String> args) async {
    final to = argResults!.option('to');
    if (managedSelected) {
      final selection = requireManagedSelection();
      if (to != null) {
        throw UsageException(
          '--to is only valid for bare-mode snapshot create',
          usage,
        );
      }
      requireArgs(args, 1, 'snapshot create NAME');
      final efs = await Efs.openWorkspace(selection.repo, selection.name);
      try {
        final ws = efs.workspace(
          WorkspaceGrant(
            workspaceId: efs.info.workspaceId,
            capabilities: {Capability.admin},
          ),
        );
        final info = await ws.snapshots.create(args.single);
        if (output.json) {
          output.jsonObject(_snapshotInfoJson(info));
        } else {
          output.data('snapshot\t${info.name}\t${info.id}');
        }
        return exitOk;
      } finally {
        await efs.close();
      }
    }
    // Bare mode: capture to an explicit file; NAME is not used.
    requireDbPath();
    if (args.isNotEmpty) {
      throw UsageException('usage: snapshot create --to FILE', usage);
    }
    if (to == null) {
      throw UsageException(
        'bare-mode snapshot create requires --to FILE',
        usage,
      );
    }
    final opened = await openSelected();
    try {
      final artifact = await opened.workspace.snapshots.createToFile(to);
      if (output.json) {
        output.jsonObject(_artifactJson(artifact));
      } else {
        output.data('snapshot\t${artifact.path}\t${artifact.digest}');
      }
      return exitOk;
    } finally {
      await opened.efs.close();
    }
  }

  Future<int> _list(List<String> args) async {
    requireArgs(args, 0, 'snapshot list');
    requireManagedSelection();
    final opened = await openSelected(readOnly: true);
    try {
      final infos = await opened.workspace.snapshots.list();
      if (output.json) {
        output.jsonObject({
          'snapshots': [for (final info in infos) _snapshotInfoJson(info)],
        });
      } else {
        for (final info in infos) {
          output.data('${info.name}\t${info.id}');
        }
      }
      return exitOk;
    } finally {
      await opened.efs.close();
    }
  }

  Future<int> _restore(List<String> args) async {
    requireArgs(args, 1, 'snapshot restore NAME');
    requireManagedSelection();
    final opened = await openSelected();
    try {
      await opened.workspace.snapshots.restore(args.single);
      if (output.json) {
        output.jsonObject({'restored': args.single});
      } else {
        output.data('restored\t${args.single}');
      }
      return exitOk;
    } finally {
      await opened.efs.close();
    }
  }
}

/// `efs fork SNAPSHOT NEW_WORKSPACE` — fork a managed workspace from
/// a catalog snapshot (full copy until COW, Phase 9).
final class ForkCommand extends EfsCommand {
  /// Creates the fork command.
  ForkCommand(super.output);

  @override
  String get name => 'fork';

  @override
  String get description =>
      'Fork a new managed workspace from a snapshot of the selected one.';

  @override
  Future<int> run() async {
    syncJsonMode();
    final rest = argResults!.rest;
    requireArgs(rest, 2, 'fork SNAPSHOT NEW_WORKSPACE');
    requireManagedSelection();
    final opened = await openSelected();
    try {
      final forked = await opened.workspace.snapshots.checkout(
        rest[0],
        workspaceName: rest[1],
      );
      final forkWorkspaceId = forked.workspaceId;
      await forked.close();
      if (output.json) {
        output.jsonObject({
          'snapshot': rest[0],
          'workspace': rest[1],
          'workspaceId': forkWorkspaceId,
        });
      } else {
        output.data('forked\t${rest[1]}\t$forkWorkspaceId');
      }
      return exitOk;
    } finally {
      await opened.efs.close();
    }
  }
}

/// `efs diff SNAPSHOT` — diff a catalog snapshot against the current
/// workspace state.
final class DiffCommand extends EfsCommand {
  /// Creates the diff command.
  DiffCommand(super.output);

  @override
  String get name => 'diff';

  @override
  String get description =>
      'Diff a catalog snapshot against the current workspace.';

  @override
  Future<int> run() async {
    syncJsonMode();
    final rest = argResults!.rest;
    requireArgs(rest, 1, 'diff SNAPSHOT');
    requireManagedSelection();
    final opened = await openSelected(readOnly: true);
    try {
      final diff = await opened.workspace.snapshots.diff(rest.single);
      if (output.json) {
        output.jsonObject({
          'from': {
            'kind': diff.from.kind,
            'reference': diff.from.reference,
            'epoch': diff.from.epoch,
            'revision': '${diff.from.revision}',
          },
          'to': {
            'kind': diff.to.kind,
            'reference': diff.to.reference,
            'epoch': diff.to.epoch,
            'revision': '${diff.to.revision}',
          },
          'entries': [
            for (final entry in diff.entries)
              {
                'path': entry.path,
                'change': entry.change.name,
                'contentChanged': entry.contentChanged,
                'metadataChanged': entry.metadataChanged,
                if (entry.fromType != null) 'fromType': entry.fromType!.name,
                if (entry.toType != null) 'toType': entry.toType!.name,
                if (entry.fromSize != null) 'fromSize': '${entry.fromSize}',
                if (entry.toSize != null) 'toSize': '${entry.toSize}',
              },
          ],
        });
      } else {
        for (final entry in diff.entries) {
          final markers =
              '${entry.contentChanged ? '\tcontent' : ''}'
              '${entry.metadataChanged ? '\tmetadata' : ''}';
          output.data('${entry.change.name}\t${entry.path}$markers');
        }
      }
      return exitOk;
    } finally {
      await opened.efs.close();
    }
  }
}

/// `efs gc [--dry-run]` — reclaim retired generations and
/// unpublished candidates in the managed repository.
final class GcCommand extends EfsCommand {
  /// Creates the gc command.
  GcCommand(super.output) {
    argParser.addFlag(
      'dry-run',
      help: 'Report what would be reclaimed, deleting nothing.',
    );
  }

  @override
  String get name => 'gc';

  @override
  String get description =>
      'Reclaim retired generations and unpublished files (--repo).';

  @override
  Future<int> run() async {
    syncJsonMode();
    if (argResults!.rest.isNotEmpty) {
      throw UsageException('gc takes no positional arguments', usage);
    }
    requireManagedSelection();
    final opened = await openSelected();
    try {
      final dryRun = argResults!.flag('dry-run');
      final report = await opened.workspace.snapshots.gc(dryRun: dryRun);
      if (output.json) {
        output.jsonObject({
          'dryRun': report.dryRun,
          'generationsRetired': '${report.generationsRetired}',
          'snapshotFilesDeleted': '${report.snapshotFilesDeleted}',
          'candidateFilesDeleted': '${report.candidateFilesDeleted}',
          'bytesReclaimed': '${report.bytesReclaimed}',
          'pinnedSnapshotsKept': '${report.pinnedSnapshotsKept}',
        });
      } else {
        output.data(
          'gc\t${report.dryRun ? 'dry-run' : 'applied'}'
          '\tgenerations:${report.generationsRetired}'
          '\tcandidates:${report.candidateFilesDeleted}'
          '\tbytes:${report.bytesReclaimed}'
          '\tpinned:${report.pinnedSnapshotsKept}',
        );
      }
      return exitOk;
    } finally {
      await opened.efs.close();
    }
  }
}

/// `efs export --to FILE [--profile spec-0.4] [--lossy]` — portable
/// projection of the selected workspace (bare or managed).
final class ExportCommand extends EfsCommand {
  /// Creates the export command.
  ExportCommand(super.output) {
    argParser
      ..addOption(
        'to',
        valueHelp: 'FILE',
        help: 'Destination file (must not exist).',
      )
      ..addOption(
        'profile',
        valueHelp: 'PROFILE',
        help: 'spec-0.4 (default) | upstream-sdk-0.4 (not yet qualified)',
      )
      ..addFlag(
        'lossy',
        help: 'Allow omitting managed-only data (see report).',
      );
  }

  @override
  String get name => 'export';

  @override
  String get description => 'Export a portable spec-0.4 projection to FILE.';

  @override
  Future<int> run() async {
    syncJsonMode();
    if (argResults!.rest.isNotEmpty) {
      throw UsageException('export takes no positional arguments', usage);
    }
    final to = argResults!.option('to');
    if (to == null) {
      throw UsageException('export requires --to FILE', usage);
    }
    final profileRaw = argResults!.option('profile') ?? 'spec-0.4';
    final profile = switch (profileRaw) {
      'spec-0.4' => ExportProfile.spec04,
      'upstream-sdk-0.4' => ExportProfile.upstreamSdk04,
      _ => throw UsageException(
        '--profile must be spec-0.4 or upstream-sdk-0.4',
        usage,
      ),
    };
    final opened = await openSelected(readOnly: true);
    try {
      final report = await opened.workspace.snapshots.exportToFile(
        to,
        profile: profile,
        lossy: argResults!.flag('lossy'),
      );
      if (output.json) {
        output.jsonObject({
          'path': report.path,
          'profile': report.profile == ExportProfile.spec04
              ? 'spec-0.4'
              : 'upstream-sdk-0.4',
          'digest': report.digest,
          'byteSize': '${report.byteSize}',
          'omitted': report.omitted,
        });
      } else {
        output.data('exported\t${report.path}');
        if (report.omitted.isNotEmpty) {
          final summary = report.omitted.entries
              .map((e) => '${e.key}=${e.value}')
              .join(',');
          output.data('omitted\t$summary');
        }
      }
      return exitOk;
    } finally {
      await opened.efs.close();
    }
  }
}

/// `efs import SRC --to DEST` — validated reconstruction of a
/// portable database into a new managed workspace file. Takes no
/// `--db`/`--workspace` selection (the destination is the target).
final class ImportCommand extends EfsCommand {
  /// Creates the import command.
  ImportCommand(super.output) {
    argParser.addOption(
      'to',
      valueHelp: 'FILE',
      help: 'Destination managed workspace file (must not exist).',
    );
  }

  @override
  String get name => 'import';

  @override
  String get description =>
      'Import a portable spec-0.4 database into a new workspace FILE.';

  @override
  Future<int> run() async {
    syncJsonMode();
    requireUnambiguousTarget();
    if (dbOption != null || workspaceOption != null || repoOption != null) {
      throw UsageException(
        'import takes no --db/--workspace/--repo target; use --to DEST',
        usage,
      );
    }
    final rest = argResults!.rest;
    requireArgs(rest, 1, 'import SRC --to DEST');
    final to = argResults!.option('to');
    if (to == null) {
      throw UsageException('import requires --to DEST', usage);
    }
    final result = await Efs.importDatabase(rest.single, to);
    try {
      final report = result.report;
      if (output.json) {
        output.jsonObject({
          'source': report.sourcePath,
          'destination': report.destinationPath,
          'sourceChunkSize': '${report.sourceChunkSize}',
          'inodesImported': '${report.inodesImported}',
          'dentriesImported': '${report.dentriesImported}',
          'chunksWritten': '${report.chunksWritten}',
          'sparseHolesFilled': '${report.sparseHolesFilled}',
          'kvEntriesImported': '${report.kvEntriesImported}',
          'auditRowsImported': '${report.auditRowsImported}',
          'auditRowsSkippedPending': '${report.auditRowsSkippedPending}',
        });
      } else {
        output.data('imported\t${report.destinationPath}');
      }
      return exitOk;
    } finally {
      await result.efs.close();
    }
  }
}

/// A contract command whose engine lands in a later roadmap phase.
///
/// Reports `unsupported` naming the phase and exits 78 (config /
/// unsupported). Group commands (`kv`, `snapshot`) accept their
/// subcommand words as arguments until the group exists.
final class PlannedCommand extends EfsCommand {
  /// Creates a planned command stub.
  PlannedCommand(super.output, this._name, this._description, this._message);

  final String _name;
  final String _description;
  final String _message;

  @override
  String get name => _name;

  @override
  String get description => _description;

  @override
  Future<int> run() async {
    syncJsonMode();
    throw EfsException.unsupported(_message);
  }
}

/// All planned (phase-gated) commands, in contract order (plan §8).
List<PlannedCommand> plannedCommands(CliOutput output) {
  PlannedCommand planned(
    String name,
    String description,
    String phase, [
    String? extra,
  ]) => PlannedCommand(
    output,
    name,
    description,
    'command "efs $name" arrives in $phase'
    '${extra == null ? '' : ' — $extra'}',
  );

  return [
    planned(
      'mount',
      'Mount the workspace (Linux/macOS/Windows adapter).',
      'Phase 11',
      'unsupported until a mount adapter is qualified; '
          'a mount is not a sandbox',
    ),
    planned(
      'unmount',
      'Unmount a mounted workspace.',
      'Phase 11',
      'unsupported until a mount adapter is qualified',
    ),
  ];
}
