import 'dart:async';
import 'dart:io';

import 'package:meta/meta.dart';
import 'package:path/path.dart' as p;

import '../utils/exceptions.dart';
import 'base_service.dart';

class ProcessService extends ContextualService {
  /// Environment variables that bind a git invocation to a specific
  /// repository (the set reported by `git rev-parse --local-env-vars`).
  ///
  /// These override git's repository discovery, and git hooks export some
  /// of them (linked-worktree hooks export an absolute `GIT_DIR`), so
  /// inheriting them would redirect FVM's git commands away from the
  /// directory they run in. Transport and authentication variables such
  /// as `GIT_SSH_COMMAND` and `GIT_ASKPASS` are preserved.
  static const _gitRepositoryScopedEnvVars = {
    'GIT_ALTERNATE_OBJECT_DIRECTORIES',
    'GIT_CONFIG',
    'GIT_CONFIG_PARAMETERS',
    'GIT_CONFIG_COUNT',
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

  /// Whether [command] operates on git repositories FVM manages: git
  /// itself, and the Flutter/Dart SDK tools (which spawn their own git
  /// subprocesses). Commands with other names keep their environment.
  static bool _needsGitEnvScrubbing(String command) {
    final name = p.basenameWithoutExtension(command).toLowerCase();

    return name == 'git' || name == 'flutter' || name == 'dart';
  }

  Map<String, String> _scrubbedGitEnvironment(
    Map<String, String>? environment,
  ) {
    return {...context.environment, ...?environment}..removeWhere(
        (key, _) => _gitRepositoryScopedEnvVars.contains(key.toUpperCase()),
      );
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

    /// Listen for stdout and stderr
    String? workingDirectory,
    Map<String, String>? environment,
    bool throwOnError = true,
    bool echoOutput = false,
    bool runInShell = true,
  }) async {
    logger
      ..debug('')
      ..debug('Running: $command')
      ..debug('');
    final scrubGitEnv = _needsGitEnvScrubbing(command);
    final effectiveEnvironment =
        scrubGitEnv ? _scrubbedGitEnvironment(environment) : environment;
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
