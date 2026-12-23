import 'dart:async';
import 'dart:io';

import 'package:meta/meta.dart';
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

    // A signal event doesn't say whether the sender targeted our PID or
    // the whole group. Never infer that from stdin or how long cleanup takes.
    final target =
        Platform.isWindows ? null : context.environment['FVM_SIGNAL_TARGET'];
    final managed = target == 'pid' || target == 'group';
    final terminal = !Platform.isWindows &&
        context.stdinHasTerminal &&
        (target != 'pid' || _isTty());
    final signals = [
      if (managed) ...[ProcessSignal.sigterm, ProcessSignal.sighup],
      if (managed || terminal) ProcessSignal.sigint,
    ];

    // Not all /bin/sh implementations replace themselves with the command.
    // Signal and wait for the tool itself, not an intermediate shell.
    final exec = managed && runInShell;
    processResult = await runWithSignals(
      () => Process.start(
        exec ? '/bin/sh' : command,
        exec ? ['-c', r'exec "$@"', 'sh', command, ...args] : args,
        workingDirectory: workingDirectory,
        environment: effectiveEnvironment,
        includeParentEnvironment: !scrubGitEnv,
        runInShell: runInShell && !exec,
        mode: ProcessStartMode.inheritStdio,
      ),
      signals: signals.map((signal) => signal.watch()),
      target: target,
      terminal: terminal,
    );
    if (throwOnError) {
      _throwIfProcessFailed(processResult, command, args);
    }

    return processResult;
  }
}

// Dart also reports character devices such as /dev/null as terminals.
// Only a real terminal delivers Ctrl+C to the foreground group.
bool _isTty() {
  try {
    stdin.lineMode;
    return true;
  } on StdinException {
    return false;
  }
}

@visibleForTesting
Future<ProcessResult> runWithSignals(
  Future<Process> Function() start, {
  required Iterable<Stream<ProcessSignal>> signals,
  required String? target,
  required bool terminal,
}) async {
  final subscriptions = <StreamSubscription<ProcessSignal>>[];
  ProcessSignal? cancellation;
  Process? child;

  void listen() {
    for (final stream in signals) {
      subscriptions.add(stream.listen((signal) {
        if (cancellation != null) return;
        cancellation = signal;
        // Ctrl+C already reaches the foreground process group.
        if (target == 'pid' && !(terminal && signal == ProcessSignal.sigint)) {
          child?.kill(signal);
        }
      }));
    }
  }

  try {
    // Don't swallow a group signal before there's a child to receive it.
    // PID signals, on the other hand, must be queued during Process.start.
    if (target != 'group') listen();
    final process = await start();
    child = process;
    if (target == 'group') {
      listen();
    } else if (cancellation case final pending?) {
      // Also preserve the existing pre-start Ctrl+C handling.
      process.kill(pending);
    }
    final status = await process.exitCode;
    if (cancellation case final signal?) {
      throw ForceExit('', 128 + signal.signalNumber);
    }

    return ProcessResult(process.pid, status, null, null);
  } finally {
    await Future.wait([
      for (final subscription in subscriptions) subscription.cancel(),
    ]);
  }
}

extension ProcessResultX on ProcessResult {
  // Note: `this.exitCode` is intentional -- without the explicit receiver,
  // Dart resolves to `dart:io`'s top-level `exitCode` getter.
  bool get isSuccess => this.exitCode == 0;

  bool get isFailure => this.exitCode != 0;
}
