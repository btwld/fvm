import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dart_mcp/server.dart';
import 'package:process/process.dart';

import 'public_json.dart';

class ProcessRunner {
  final String exe;
  final bool hasSkipInput;
  final ProcessStartMode startMode;
  final ProcessManager processManager;

  static const _grace = Duration(seconds: 2);
  static final _batchSyntax = RegExp(r'[\x00-\x1f"&|<>^%!]');

  void Function(ProgressNotification notification)? _notify;

  ProcessRunner({
    required this.exe,
    required this.hasSkipInput,
    ProcessStartMode? startMode,
    ProcessManager? processManager,
  }) : startMode = startMode ?? ProcessStartMode.normal,
       processManager = processManager ?? const LocalProcessManager();

  /// Pin the Windows launcher before probing it or using a tool-supplied cwd.
  /// The first matching PATH directory wins, preferring native FVM within it.
  static String resolveExecutable(String name) {
    if (!Platform.isWindows) return name;
    final paths = name.contains(RegExp(r'[/\\:]'))
        ? [name]
        : (Platform.environment['PATH'] ?? '')
              .split(';')
              .where((dir) => dir.isNotEmpty)
              .map((dir) => '${dir.replaceAll('"', '')}\\$name');
    const extensions = ['.exe', '.bat', '.cmd'];
    final explicit = extensions.any(name.toLowerCase().endsWith);
    for (final path in paths) {
      for (final extension in explicit ? const [''] : extensions) {
        final file = File('$path$extension');
        if (file.existsSync()) return file.absolute.path;
      }
    }
    throw StateError('Cannot find FVM. Check PATH or the executable name.');
  }

  void bindNotifier(void Function(ProgressNotification notification) notify) {
    _notify = notify;
  }

  /// For private responses, [sanitize] sees only complete, successful stdout.
  /// Neither child diagnostics nor parsing errors are safe to return in this case.
  Future<CallToolResult> runJsonApi(
    List<String> args, {
    String? cwd,
    Duration timeout = const Duration(minutes: 2),
    String? progressLabel,
    MetaWithProgressToken? meta,
    Future<void>? cancelled,
    String Function(String stdout)? sanitize,
  }) => _runCore(
    args,
    cwd: cwd,
    timeout: timeout,
    progressLabel: progressLabel,
    meta: meta,
    cancelled: cancelled,
    sanitize:
        sanitize ??
        switch (args) {
          ['api', 'list' || 'releases' || 'cleanup', ...] =>
            (text) => validatedResponse(args[1], text),
          _ => null,
        },
  );

  Future<CallToolResult> run(
    List<String> args, {
    String? cwd,
    Duration timeout = const Duration(minutes: 2),
    String? progressLabel,
    MetaWithProgressToken? meta,
    Future<void>? cancelled,
    bool includeStderr = false,
  }) => _runCore(
    [if (hasSkipInput) '--fvm-skip-input', ...args],
    cwd: cwd,
    timeout: timeout,
    progressLabel: progressLabel,
    meta: meta,
    cancelled: cancelled,
    includeStderr: includeStderr,
  );

  Future<CallToolResult> _runCore(
    List<String> args, {
    required Duration timeout,
    String? cwd,
    String? progressLabel,
    MetaWithProgressToken? meta,
    Future<void>? cancelled,
    String Function(String stdout)? sanitize,
    bool includeStderr = false,
  }) async {
    // Legacy responses may include environment or dependency credentials.
    if (args
        case ['api', 'context' || 'project', ...] ||
            ['--fvm-skip-input', 'api', 'context' || 'project', ...]) {
      if (sanitize == null) return _error('Unable to read FVM API response.');
    }

    // Windows can interpret batch files in cmd even with runInShell disabled.
    final batch =
        Platform.isWindows &&
        (exe.toLowerCase().endsWith('.cmd') ||
            exe.toLowerCase().endsWith('.bat'));
    // A wrapper may have disappeared since discovery. In that case cmd
    // would echo the launcher path instead of reporting a launch failure.
    if (batch && !File(exe).existsSync()) {
      return _error('Unable to run FVM. Check PATH and working directory.');
    }
    if (batch &&
        (_batchSyntax.hasMatch(exe) || args.any(_batchSyntax.hasMatch))) {
      return _error('Use a native fvm.exe for shell-sensitive arguments.');
    }

    // Also remember cancellation during process startup and pipe draining.
    var stopped = false;
    final stop = cancelled?.then<void>(
      (_) => stopped = true,
      onError: (Object _) => stopped = true,
    );
    final token = meta?.progressToken;
    void progress(int value, String message) {
      final notify = _notify;
      if (token == null || progressLabel == null || notify == null) return;
      final event = ProgressNotification(
        progressToken: token,
        progress: value,
        total: 100,
        message: message,
      );
      // A disconnected observer must not turn a completed mutation into a retry.
      Future<void>.sync(() => notify(event)).ignore();
    }

    // Proxy arguments can contain credentials. Only name the registered tool.
    final command = progressLabel == null ? 'fvm' : 'fvm $progressLabel';
    progress(0, 'Starting $progressLabel…');
    var status = 'failed';
    try {
      final proc = await processManager.start(
        [
          // CALL keeps cmd from stripping quotes when both the batch file and
          // an argument contain spaces. Never route a native executable here.
          if (batch) ...[
            Platform.environment['ComSpec'] ?? 'cmd.exe',
            '/d',
            '/v:off',
            '/c',
            'call',
          ],
          exe,
          ...args,
        ],
        workingDirectory: cwd,
        // Ask compatible POSIX FVM versions to forward signals to the proxy.
        environment: Platform.isWindows
            ? null
            : const {'FVM_SIGNAL_TARGET': 'pid'},
        mode: startMode,
      );
      final result = await _collect(
        proc,
        timeout,
        private: sanitize != null,
        cancelled: stop,
      );
      if (stopped) return _error('Command cancelled.');
      if (result == null) {
        return _error('Unable to collect complete output from $command.');
      }

      final (code, stdout, stderr) = result;
      if (code != 0) {
        final message = StringBuffer('Command: $command\nExit code: $code');
        if (sanitize == null) {
          final details = stderr.isEmpty ? stdout : stderr;
          if (details.isNotEmpty) message.write('\n$details');
        }
        return _error(message.toString());
      }

      final String text;
      if (sanitize != null) {
        try {
          text = sanitize(stdout);
        } on Object {
          // FormatException can include the source text.
          return _error('Unable to read FVM API response.');
        }
      } else {
        text = [
          if (stdout.isNotEmpty) stdout,
          if ((stdout.isEmpty || includeStderr) && stderr.isNotEmpty) stderr,
        ].join('\n');
      }
      status = 'done';
      return CallToolResult(content: [TextContent(text: text)]);
    } on TimeoutException {
      status = 'timed out';
      return _error('Command: $command\nTimeout after $timeout');
    } on IOException {
      return _error(
        'Unable to run $command. Check PATH and working directory.',
      );
    } on ArgumentError {
      return _error('Invalid arguments for $command.');
    } finally {
      if (!stopped) progress(100, '$progressLabel $status');
    }
  }

  Future<(int, String, String)?> _collect(
    Process proc,
    Duration timeout, {
    required bool private,
    Future<void>? cancelled,
  }) async {
    // These tools are non-interactive. A child reading stdin needs EOF.
    proc.stdin.close().ignore();
    final out = StringBuffer();
    final err = StringBuffer();
    final output = proc.stdout
        .transform(Utf8Decoder(allowMalformed: !private))
        .listen(out.write);
    final errors = private
        ? proc.stderr.listen(null)
        : proc.stderr
              .transform(const Utf8Decoder(allowMalformed: true))
              .listen(err.write);
    final drained = Future.wait([
      output.asFuture<void>(),
      errors.asFuture<void>(),
    ]).then((_) => true, onError: (Object _) => false);

    try {
      final code = await Future.any<int?>([
        proc.exitCode,
        if (cancelled != null) cancelled.then((_) => null),
      ]).timeout(timeout);
      if (code == null) {
        await _stop(proc);
        return null;
      }
      // A descendant can keep a pipe open after FVM itself exits.
      if (!await drained.timeout(_grace, onTimeout: () => false)) return null;
      return (code, out.toString().trimRight(), err.toString().trimRight());
    } on TimeoutException {
      await _stop(proc);
      rethrow;
    } finally {
      await Future.wait([output.cancel(), errors.cancel()]);
    }
  }

  Future<void> _stop(Process proc) async {
    proc.kill(
      Platform.isWindows ? ProcessSignal.sigkill : ProcessSignal.sigterm,
    );
    try {
      await proc.exitCode.timeout(_grace);
    } on TimeoutException {
      proc.kill(ProcessSignal.sigkill);
    }
  }

  CallToolResult _error(String message) =>
      CallToolResult(isError: true, content: [TextContent(text: message)]);
}
