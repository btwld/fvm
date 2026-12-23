import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../utils/exceptions.dart';
import 'base_service.dart';

class ProcessService extends ContextualService {
  /// Repository bindings and the config file selector from
  /// `git rev-parse --local-env-vars`. Keep these out of SDK tools too.
  ///
  /// Hooks can export an absolute `GIT_DIR` that overrides discovery.
  /// `GIT_CONFIG` redirects `git config` writes to a caller-owned file.
  /// Keep transport settings such as `GIT_SSH_COMMAND` and `GIT_ASKPASS`.
  static const _gitRepositoryScopedEnvVars = {
    'GIT_ALTERNATE_OBJECT_DIRECTORIES',
    'GIT_CONFIG',
    'GIT_OBJECT_DIRECTORY',
    'GIT_DIR',
    'GIT_WORK_TREE',
    'GIT_IMPLICIT_WORK_TREE',
    'GIT_GRAFT_FILE',
    'GIT_INDEX_FILE',
    'GIT_NO_REPLACE_OBJECTS',
    'GIT_REPLACE_REF_BASE',
    'GIT_PREFIX',
    'GIT_SHALLOW_FILE',
    'GIT_COMMON_DIR',
  };

  const ProcessService(super.context);

  // Flutter may update the SDK's own repository (e.g. upgrade, channel).
  // Opt in only for project commands. Skip known global switches, never
  // guess whether an unfamiliar option consumes the following argument.
  static bool _usesProjectGitConfig(String name, List<String> args) {
    const switches = {
      '-v',
      '--verbose',
      '--quiet',
      '--no-color',
      '--color',
      '--no-wrap',
      '--wrap',
      '--machine',
      '--prefixed-errors',
      '--no-version-check',
      '--suppress-analytics',
    };
    if (name == 'dart') {
      final command = args.skipWhile(switches.contains).firstOrNull;
      return command != null && command != '--version';
    }
    if (name != 'flutter') return false;

    const flutterProjectCommands = {
      'analyze',
      'build',
      'create',
      'drive',
      'gen-l10n',
      'install',
      'packages',
      'pub',
      'run',
      'test',
    };
    for (var i = 0; i < args.length; i++) {
      final arg = args[i];
      if (switches.contains(arg) || arg == '--ci') continue;
      if (arg == '-d' || arg == '--device-id') {
        // A device named "pub" must never opt an SDK upgrade into project Git.
        i++;
        continue;
      }
      if (arg.startsWith('--device-id=')) continue;
      return flutterProjectCommands.contains(arg);
    }

    return false;
  }

  Map<String, String> _scrubbedGitEnvironment(
    Map<String, String>? environment, {
    required bool allowInlineConfig,
  }) {
    return {...context.environment, ...?environment}..removeWhere((key, _) {
        final name = key.toUpperCase();
        if (_gitRepositoryScopedEnvVars.contains(name)) return true;

        // CI can use inline configuration for private Pub dependencies. The
        // same URL rewrites could redirect an SDK clone or mirror fetch.
        return !allowInlineConfig &&
            (name == 'GIT_CONFIG_PARAMETERS' ||
                name == 'GIT_CONFIG_COUNT' ||
                name.startsWith('GIT_CONFIG_KEY_') ||
                name.startsWith('GIT_CONFIG_VALUE_'));
      });
  }

  void _throwIfProcessFailed(
    ProcessResult pr,
    String process,
    List<String> args,
  ) {
    if (pr.exitCode != 0) {
      final values = {
        if (pr.stdout != null) 'stdout': pr.stdout.toString().trim(),
        if (pr.stderr != null) 'stderr': pr.stderr.toString().trim(),
      }..removeWhere((k, v) => v.isEmpty);

      String message;
      if (values.isEmpty) {
        message = 'Unknown error';
      } else if (values.length == 1) {
        message = values.values.single;
      } else {
        if (values['stderr'] != null) {
          message = values['stderr']!;
        } else {
          message = values['stdout']!;
        }
      }

      throw ProcessException(process, args, message, pr.exitCode);
    }
  }

  Future<ProcessResult> run(
    String command, {
    List<String> args = const [],
    String? workingDirectory,
    Map<String, String>? environment,
    bool throwOnError = true,
    bool echoOutput = false,
    bool runInShell = true,
    bool isProjectCommand = false,
  }) async {
    logger
      ..debug('')
      ..debug('Running: $command')
      ..debug('');
    final name = p.basenameWithoutExtension(command).toLowerCase();
    final scrubGitEnv = name == 'git' || name == 'flutter' || name == 'dart';
    final effectiveEnvironment = scrubGitEnv
        ? _scrubbedGitEnvironment(
            environment,
            allowInlineConfig:
                isProjectCommand && _usesProjectGitConfig(name, args),
          )
        : environment;
    ProcessResult processResult;
    if (!echoOutput || context.isTest) {
      processResult = await Process.run(
        command,
        args,
        workingDirectory: workingDirectory,
        environment: effectiveEnvironment,
        includeParentEnvironment: !scrubGitEnv,
        runInShell: runInShell,
      );

      if (throwOnError) {
        _throwIfProcessFailed(processResult, command, args);
      }

      return processResult;
    }
    StreamSubscription<ProcessSignal>? sigintSubscription;
    var interrupted = false;
    if (!Platform.isWindows && context.stdinHasTerminal) {
      sigintSubscription = ProcessSignal.sigint.watch().listen((_) {
        interrupted = true;
      });
    }

    final Process process;
    final int processExitCode;
    try {
      process = await Process.start(
        command,
        args,
        workingDirectory: workingDirectory,
        environment: effectiveEnvironment,
        includeParentEnvironment: !scrubGitEnv,
        runInShell: runInShell,
        mode: ProcessStartMode.inheritStdio,
      );

      if (interrupted) {
        process.kill(ProcessSignal.sigint);
      }
      processExitCode = await process.exitCode;
    } finally {
      await sigintSubscription?.cancel();
    }

    if (interrupted) {
      throw ForceExit('', 128 + ProcessSignal.sigint.signalNumber);
    }

    processResult = ProcessResult(process.pid, processExitCode, null, null);
    if (throwOnError) {
      _throwIfProcessFailed(processResult, command, args);
    }

    return processResult;
  }
}

extension ProcessResultX on ProcessResult {
  // Note: `this.exitCode` is intentional -- without the explicit receiver,
  // Dart resolves to `dart:io`'s top-level `exitCode` getter.
  bool get isSuccess => this.exitCode == 0;

  bool get isFailure => this.exitCode != 0;
}
