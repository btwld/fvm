import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dart_mcp/server.dart';
import 'package:fvm_mcp/src/process_runner.dart';
import 'package:test/test.dart';

import 'fixture.dart';

void main() {
  late final String fakeFvmExe;

  ProcessRunner runner({required bool hasSkipInput}) => ProcessRunner(
    exe: fakeFvmExe,
    hasSkipInput: hasSkipInput,
    startMode: ProcessStartMode.normal,
  );

  String textFrom(CallToolResult result) {
    final contents = result.content.whereType<TextContent>();
    return contents.map((c) => c.text).join('\n');
  }

  setUpAll(() async {
    fakeFvmExe = await compileFakeFvm();
  });

  test('run returns stdout text', () async {
    final res = await runner(
      hasSkipInput: false,
    ).run(['echo', 'hello', 'world']);

    expect(res.isError, anyOf(isNull, isFalse));
    expect(textFrom(res), 'hello world');
  });

  test('a non-interactive command receives EOF on stdin', () async {
    final res = await runner(
      hasSkipInput: true,
    ).run(['read_stdin'], timeout: const Duration(seconds: 2));
    expect(textFrom(res), 'EOF');
  });

  test('invalid UTF-8 preserves the rest of the output', () async {
    final res = await runner(hasSkipInput: true).run(['bad_utf8']);
    expect(textFrom(res), 'before\uFFFDafter');
  });

  test('version detection can read both output streams on success', () async {
    final process = runner(hasSkipInput: false);
    expect(textFrom(await process.run(['two_streams'])), 'notice');
    final res = await process.run(['two_streams'], includeStderr: true);
    expect(textFrom(res), 'notice\n4.3.2');
  });

  test('run passes --fvm-skip-input when supported', () async {
    final res = await runner(
      hasSkipInput: true,
    ).run(['echo_args_json', 'alpha']);

    expect(res.isError, anyOf(isNull, isFalse));
    final decoded = jsonDecode(textFrom(res)) as Map<String, dynamic>;
    expect(decoded['hadSkipInput'], isTrue);
    expect(decoded['args'], equals(['alpha']));
  });

  test('non-zero exit surfaces stderr', () async {
    final res = await runner(hasSkipInput: false).run(['stderr', 'boom']);

    expect(res.isError, isTrue);
    expect(textFrom(res), contains('Command:'));
    expect(textFrom(res), contains('Exit code: 1'));
    expect(textFrom(res), contains('boom'));
  });

  test('non-zero exit includes status but omits proxy arguments', () async {
    final res = await runner(
      hasSkipInput: false,
    ).run(['exit', '7', '--token=private-arg'], progressLabel: 'exec');

    expect(res.isError, isTrue);
    final text = textFrom(res);
    expect(text, contains('Command: fvm exec'));
    expect(text, contains('Exit code: 7'));
    expect(text, isNot(contains('private-arg')));
  });

  test('launch errors do not expose paths or arguments', () async {
    final res = await ProcessRunner(
      exe: '$fakeFvmExe-private-missing',
      hasSkipInput: false,
    ).run(['--token=private-arg']);
    expect(res.isError, isTrue);
    expect(textFrom(res), isNot(contains('private')));
  });

  test('progress is opt-in and reports failures to the same token', () async {
    final events = <ProgressNotification>[];
    final process = runner(hasSkipInput: true)..bindNotifier(events.add);
    await process.run(['echo'], progressLabel: 'exec');
    expect(events, isEmpty);
    final meta = MetaWithProgressToken(progressToken: ProgressToken(42));
    await process.run(['exit', '1'], progressLabel: 'exec', meta: meta);
    expect(events.map((e) => e.progressToken), [42, 42]);
    expect(events.map((e) => e.progress), [0, 100]);
    expect(events.last.message, 'exec failed');
  });

  test('a failed progress observer cannot change the command result', () async {
    final process = runner(hasSkipInput: true);
    final seen = <num>[];
    process.bindNotifier((event) {
      seen.add(event.progress);
      throw StateError('disconnected');
    });
    final result = await process.run(
      ['echo', 'done'],
      progressLabel: 'install',
      meta: MetaWithProgressToken(progressToken: ProgressToken(42)),
    );
    expect(seen, [0, 100]);
    expect(result.isError, isNot(true));
    expect(textFrom(result), 'done');
  });

  test('cancelling a direct call suppresses completion progress', () async {
    final cancel = Completer<void>();
    final events = <num>[];
    final process = runner(hasSkipInput: false)
      ..bindNotifier((event) {
        events.add(event.progress);
        if (event.progress == 0) cancel.complete();
      });
    final result = await process
        .run(
          ['sleep', '5'],
          progressLabel: 'exec',
          meta: MetaWithProgressToken(progressToken: ProgressToken('task')),
          cancelled: cancel.future,
        )
        .timeout(const Duration(seconds: 3));
    expect(result.isError, isTrue);
    expect(textFrom(result), 'Command cancelled.');
    expect(events, [0]);
  });

  test('timeout stops the child without a fixed grace delay', () async {
    final events = <ProgressNotification>[];
    final process = runner(hasSkipInput: false)..bindNotifier(events.add);
    final res = await process
        .run(
          ['sleep', '5', 'private-arg'],
          timeout: const Duration(milliseconds: 100),
          progressLabel: 'sleep',
          meta: MetaWithProgressToken(progressToken: ProgressToken('task')),
        )
        .timeout(const Duration(seconds: 2));

    expect(res.isError, isTrue);
    final text = textFrom(res);
    expect(text, isNot(contains('private')));
    expect(text, contains('Timeout after 0:00:00.100000'));
    expect(events.last.message, 'sleep timed out');
  });

  for (final name in ['list', 'releases', 'cleanup']) {
    test('api $name rejects incomplete or unexpected JSON', () async {
      final process = runner(hasSkipInput: false);
      for (final mode in [
        'warning',
        'malformed',
        'empty',
        'stderr',
        'wrong-shape',
      ]) {
        final result = await process.runJsonApi(['api', name, mode]);
        expect(result.isError, isTrue, reason: mode);
        expect(textFrom(result), 'Unable to read FVM API response.');
      }
    });
  }

  group('api context', () {
    const context = ['api', 'context'];

    test('requires a sanitizer through either entry point', () async {
      final process = runner(hasSkipInput: true);
      for (final res in [
        await process.runJsonApi(context),
        await process.run(context),
      ]) {
        expect(res.isError, isTrue);
        expect(textFrom(res), isNot(contains('private')));
      }
    });

    test('returns only the sanitized stdout of a successful call', () async {
      final res = await runner(hasSkipInput: true).runJsonApi(
        context,
        sanitize: (text) {
          final data = jsonDecode(text) as Map<String, Object?>;
          return (data['context'] as Map<String, Object?>)['fvmVersion']
              as String;
        },
      );
      expect(textFrom(res), '4.3.2');
    });

    test('sanitizer errors never include the input or exception', () async {
      final res = await runner(hasSkipInput: true).runJsonApi(
        context,
        sanitize: (text) => throw FormatException('private-error', text, 0),
      );
      expect(res.isError, isTrue);
      expect(textFrom(res), isNot(contains('private')));
    });

    for (final (mode, error) in [
      ('fail', 'Exit code'),
      ('slow', 'Timeout'),
      ('invalid', 'Unable to collect complete output'),
    ]) {
      test('$mode skips sanitization and suppresses both streams', () async {
        var called = false;
        final res = await runner(hasSkipInput: true).runJsonApi(
          [...context, mode],
          timeout: const Duration(milliseconds: 500),
          sanitize: (text) {
            called = true;
            return text;
          },
        );
        expect(called, isFalse);
        expect(res.isError, isTrue);
        expect(textFrom(res), isNot(contains('private')));
        expect(textFrom(res), contains(error));
      });
    }
  });

  test(
    'project output requires sanitization and reports a safe error',
    () async {
      const project = ['api', 'project'];
      final process = runner(hasSkipInput: true);
      for (final result in [
        await process.run(project),
        await process.runJsonApi(project),
        await process.runJsonApi(
          project,
          sanitize: (text) => throw FormatException('private', text, 0),
        ),
      ]) {
        expect(result.isError, isTrue);
        expect(textFrom(result), 'Unable to read FVM API response.');
      }
    },
  );
}
