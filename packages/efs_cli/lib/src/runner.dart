// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

/// Command runner assembly and the in-memory entry point used by both
/// `bin/efs.dart` and tests (dart-build-cli-app pattern: thin binary,
/// logic in `lib/src/`, `CommandRunner<int>`, exit codes returned —
/// never `exit()` in normal flow).
library;

import 'package:args/args.dart';
import 'package:args/command_runner.dart';
import 'package:efs/efs.dart';

import 'commands.dart';
import 'exit_codes.dart';
import 'output.dart';
import 'version.dart';

/// The `efs` command runner.
final class EfsCommandRunner extends CommandRunner<int> {
  /// Creates the runner writing to [output].
  EfsCommandRunner(this.output)
    : super(
        'efs',
        'Efs — embeddable filesystem + agent state in one SQLite file.\n'
            'Workspaces open bare (--db FILE) or managed '
            '(--workspace NAME --repo DIR): init/inspect, FS/KV groups, '
            'timeline, doctor, snapshot/fork/diff/gc, export/import. '
            'Mount commands are planned and exit 78 until qualified.',
      ) {
    argParser
      ..addFlag(
        'json',
        help:
            'Emit machine-readable JSON on stdout; '
            'diagnostics stay on stderr.',
      )
      ..addFlag('version', help: 'Print the efs version and exit.')
      ..addOption(
        'db',
        valueHelp: 'FILE',
        help: 'Bare-mode workspace database file.',
      )
      ..addOption(
        'workspace',
        valueHelp: 'NAME',
        help: 'Managed workspace name (Phase 8; requires --repo).',
      )
      ..addOption(
        'repo',
        valueHelp: 'DIR',
        help: 'Trusted Efs repository directory (Phase 8).',
      );
    addCommand(InitCommand(output));
    addCommand(InspectCommand(output));
    addCommand(LsCommand(output));
    addCommand(MkdirCommand(output));
    addCommand(CatCommand(output));
    addCommand(WriteCommand(output));
    addCommand(RmCommand(output));
    addCommand(TreeCommand(output));
    addCommand(StatCommand(output));
    addCommand(CpCommand(output));
    addCommand(MvCommand(output));
    addCommand(LnCommand(output));
    addCommand(ReadlinkCommand(output));
    addCommand(KvCommand(output));
    addCommand(TimelineCommand(output));
    addCommand(DoctorCommand(output));
    addCommand(SnapshotCommand(output));
    addCommand(ForkCommand(output));
    addCommand(DiffCommand(output));
    addCommand(ExportCommand(output));
    addCommand(ImportCommand(output));
    addCommand(GcCommand(output));
    for (final command in plannedCommands(output)) {
      addCommand(command);
    }
  }

  /// Shared output sink.
  final CliOutput output;

  @override
  Future<int?> runCommand(ArgResults topLevelResults) async {
    if (topLevelResults.flag('version')) {
      output.data('efs $efsVersion');
      return exitOk;
    }
    if (topLevelResults.command == null && topLevelResults.rest.isEmpty) {
      output.json = topLevelResults.flag('json');
      if (topLevelResults.flag('help')) {
        output.data(usage);
        return exitOk;
      }
      output.diagnostic('efs: missing command');
      for (final line in usage.split('\n')) {
        output.diagnostic(line);
      }
      return exitUsage;
    }
    return super.runCommand(topLevelResults);
  }
}

/// Runs the CLI for [args] and returns the process exit code.
///
/// [UsageException]s (parse errors, unknown commands, ambiguous
/// `--workspace`/`--db`) map to stderr + 64. [EfsException]s map via
/// [exitCodeForEfsError] with a structured envelope in `--json` mode.
/// This is the single entry point shared by the binary trampoline and
/// in-memory tests.
Future<int> runEfsCli(List<String> args, {CliOutput? output}) async {
  final out = output ?? CliOutput();
  final runner = EfsCommandRunner(out);
  try {
    final result = await runner.run(args);
    return result ?? exitOk;
  } on UsageException catch (error) {
    if (args.contains('--json')) out.json = true;
    out.error(code: 'usage', message: error.message);
    if (!out.json && error.usage.isNotEmpty) {
      for (final line in error.usage.split('\n')) {
        out.diagnostic(line);
      }
    }
    return exitUsage;
  } on EfsException catch (error) {
    out.error(code: error.code.name, message: error.message);
    return exitCodeForEfsError(error.code);
  }
}
