import 'dart:async';
import 'dart:io';

import 'package:fvm/src/services/process_service.dart';
import 'package:fvm/src/utils/exceptions.dart';
import 'package:mocktail/mocktail.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

class _SlowChild extends Fake implements Process {
  @override
  int get pid => 42;

  final signals = <ProcessSignal>[];
  final exit = Completer<int>();

  @override
  Future<int> get exitCode => exit.future;

  @override
  bool kill([ProcessSignal signal = ProcessSignal.sigterm]) {
    signals.add(signal);
    return true;
  }
}

void main() {
  test('queues only the first PID signal during startup and waits for exit',
      () async {
    final signals = StreamController<ProcessSignal>(sync: true);
    addTearDown(signals.close);
    final start = Completer<Process>();
    final child = _SlowChild();
    final result = runWithSignals(
      () => start.future,
      signals: [signals.stream],
      target: 'pid',
      terminal: false,
    );
    signals.add(ProcessSignal.sigterm);
    signals.add(ProcessSignal.sighup);
    start.complete(child);
    await start.future;
    expect(child.signals, [ProcessSignal.sigterm]);
    signals.add(ProcessSignal.sigterm);
    expect(signals.hasListener, isTrue);
    child.exit.complete(37);
    await expectLater(
      result,
      throwsA(isA<ForceExit>().having((e) => e.exitCode, 'status', 143)),
    );
    expect(child.signals, [ProcessSignal.sigterm]);
    expect(signals.hasListener, isFalse);
  });

  for (final target in [null, 'group']) {
    test('SIGINT during startup with target=$target', () async {
      final signals = StreamController<ProcessSignal>(sync: true);
      addTearDown(signals.close);
      final child = _SlowChild();
      final start = Completer<Process>();
      final result = runWithSignals(
        () => start.future,
        signals: [signals.stream],
        target: target,
        terminal: true,
      );
      // Leave the OS handler in place until a group signal can reach both.
      expect(signals.hasListener, target != 'group');
      if (target == null) signals.add(ProcessSignal.sigint);
      start.complete(child);
      await start.future;
      if (target == 'group') signals.add(ProcessSignal.sigint);
      child.exit.complete(0);
      await expectLater(
        result,
        throwsA(isA<ForceExit>().having((e) => e.exitCode, 'status', 130)),
      );
      expect(child.signals, [if (target == null) ProcessSignal.sigint]);
    });
  }

  test('uncancelled children keep their exit status and release listeners',
      () async {
    final signals = StreamController<ProcessSignal>();
    addTearDown(signals.close);
    final child = _SlowChild()..exit.complete(37);
    final result = await runWithSignals(
      () async => child,
      signals: [signals.stream],
      target: 'pid',
      terminal: false,
    );
    expect(result.exitCode, 37);
    expect(signals.hasListener, isFalse);
    expect(child.signals, isEmpty);
  });

  test('start failure preserves the error and cancels all listeners', () async {
    final streams = List.generate(3, (_) => StreamController<ProcessSignal>());
    for (final stream in streams) {
      addTearDown(stream.close);
    }
    const error = ProcessException('missing', []);
    await expectLater(
      runWithSignals(
        () => Future.error(error),
        signals: streams.map((s) => s.stream),
        target: 'pid',
        terminal: false,
      ),
      throwsA(same(error)),
    );
    expect(streams.every((s) => !s.hasListener), isTrue);
  });

  group('POSIX cancellation', () {
    late String kernel;
    setUpAll(() async {
      // Compile once so each case can run the real CLI in its own session.
      final dir = await Directory.systemTemp.createTemp('fvm_signals_');
      addTearDown(() => dir.delete(recursive: true));
      kernel = p.join(dir.path, 'fvm.dill');
      final build = await Process.run(Platform.resolvedExecutable, [
        'compile',
        'kernel',
        'bin/main.dart',
        '-o',
        kernel,
      ]);
      expect(build.exitCode, 0, reason: '${build.stdout}\n${build.stderr}');
    });

    Future<void> check(String target, String signal,
        [String input = 'pipe']) async {
      final result = await Process.run('python3', [
        p.join('test', 'support_assets', 'process_service_signals.py'),
        Platform.resolvedExecutable,
        kernel,
        target,
        signal,
        input,
      ]);
      expect(result.exitCode, 0, reason: '${result.stdout}\n${result.stderr}');
    }

    for (final target in ['pid', 'group']) {
      for (final signal in ['SIGTERM', 'SIGHUP', 'SIGINT']) {
        test('$target $signal reaches the child once before cleanup',
            () => check(target, signal));
      }
    }

    test('PID SIGINT with /dev/null is not a terminal Ctrl+C',
        () => check('pid', 'SIGINT', 'devnull'));
  }, skip: Platform.isWindows ? 'POSIX signals required' : false);
}
