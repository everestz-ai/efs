// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

import 'dart:convert';
import 'dart:io';

/// Run from packages/efs_cli after resolving the workspace.
Future<void> main() async {
  await _checkRuntimeDependencies();
  final temp = await Directory.systemTemp.createTemp('efs_executable_');
  try {
    final suffix = Platform.isWindows ? '.exe' : '';
    final name = 'efs$suffix';
    final build = await Directory.fromUri(temp.uri.resolve('build/')).create();
    final smoke = await Directory.fromUri(temp.uri.resolve('smoke/')).create();
    final built = File.fromUri(build.uri.resolve(name));
    await _run(Platform.resolvedExecutable, [
      'compile',
      'exe',
      '-o',
      built.path,
      'bin/efs.dart',
    ]);
    final executable = await built.copy(
      File.fromUri(smoke.uri.resolve(name)).path,
    );
    const bare = ['--db', 'test.db'];
    const managed = ['--workspace', 'test', '--repo', 'repo'];
    Future<String> efs(List<String> args, {String? input}) =>
        _run(executable.path, args, cwd: smoke.path, input: input);

    const payload = 'standalone efs\n';
    await efs([...bare, 'init']);
    await efs([...bare, 'write', '/smoke'], input: payload);
    await efs([...bare, 'snapshot', 'create', '--to', 'snapshot.db']);
    await efs([...bare, 'write', '/smoke'], input: 'changed');
    if (await efs(['--db', 'snapshot.db', 'cat', '/smoke']) != payload) {
      throw StateError('The snapshot does not contain the original bytes');
    }
    await efs([...bare, 'doctor']);
    await efs([...managed, 'init']);
    await efs([...managed, 'snapshot', 'create', 'initial']);
    await efs([...managed, 'snapshot', 'restore', 'initial']);
    stdout.writeln(
      'Single-file efs executable passed the workspace smoke test.',
    );
  } finally {
    await temp.delete(recursive: true);
  }
}

Future<void> _checkRuntimeDependencies() async {
  final deps =
      jsonDecode(
            await _run(Platform.resolvedExecutable, ['pub', 'deps', '--json']),
          )
          as Map<String, dynamic>;
  final configUri = Platform.script.resolve(
    '../../../.dart_tool/package_config.json',
  );
  final config =
      jsonDecode(await File.fromUri(configUri).readAsString())
          as Map<String, dynamic>;
  final directories = {
    for (final package
        in (config['packages'] as List).cast<Map<String, dynamic>>())
      package['name'] as String: configUri.resolve(
        package['rootUri'] as String,
      ),
  };
  final packages = {
    for (final package
        in (deps['packages'] as List).cast<Map<String, dynamic>>())
      package['name'] as String: package,
  };
  final checked = <String>{};
  final remaining = ['efs_cli'];
  while (remaining.isNotEmpty) {
    final name = remaining.removeLast();
    if (!checked.add(name)) continue;
    if (name == 'sqlite3') {
      throw StateError('The standalone CLI must not depend on package:sqlite3');
    }
    final root = directories[name]!;
    for (final hook in ['hook/build.dart', 'hook/link.dart']) {
      if (File.fromUri(root.resolve(hook)).existsSync()) {
        throw StateError('Runtime dependency $name declares $hook');
      }
    }
    final package = packages[name]!;
    final dependencies =
        (package['directDependencies'] ?? package['dependencies']) as List;
    remaining.addAll(dependencies.cast<String>());
  }
}

Future<String> _run(
  String command,
  List<String> args, {
  String? cwd,
  String? input,
}) async {
  final process = await Process.start(command, args, workingDirectory: cwd);
  final output = process.stdout.transform(utf8.decoder).join();
  final errors = process.stderr.transform(utf8.decoder).join();
  if (input != null) process.stdin.write(input);
  await process.stdin.close();
  final status = await process.exitCode;
  final detail = await errors;
  final result = await output;
  if (status != 0) {
    throw StateError('${args.join(' ')} failed (exit $status): $detail$result');
  }
  return result;
}
