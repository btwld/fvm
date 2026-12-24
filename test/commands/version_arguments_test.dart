import 'package:args/command_runner.dart';
import 'package:fvm/fvm.dart';
import 'package:fvm/src/services/flutter_service.dart';
import 'package:io/io.dart';
import 'package:test/test.dart';

import '../testing_utils.dart';

void main() {
  for (final command in ['global', 'use', 'install']) {
    test('$command rejects extra versions before changing SDKs', () async {
      final runner = TestFactory.fastCommandRunner();
      final flutter =
          runner.context.get<FlutterService>() as FakeFlutterService;

      final code = await runner.run([
        'fvm',
        command,
        'stable',
        'beta',
        if (command != 'install') '--force',
      ]);

      expect(code, ExitCode.usage.code);
      expect(flutter.installUseGitCacheValues, isEmpty);
      expect(runner.context.get<CacheService>().getGlobal(), isNull);
      expect(runner.context.get<ProjectService>().findAncestor().hasConfig,
          isFalse);
    });
  }

  test('global use <version> reports a usage error', () async {
    final runner = TestFactory.fastCommandRunner();

    await expectLater(
      () => runner.runOrThrow(['fvm', 'global', 'use', '3.47.0']),
      throwsA(isA<UsageException>().having(
        (error) => error.message,
        'message',
        contains('at most one'),
      )),
    );
  });

  test('spawn forwards extra command arguments to Flutter', () async {
    final runner = TestFactory.fastCommandRunner();
    final flutter = runner.context.get<FlutterService>() as FakeFlutterService;

    final code = await runner.run(['fvm', 'spawn', 'stable', 'build', 'apk']);

    expect(code, ExitCode.success.code);
    expect(flutter.runCalls.single.args, ['build', 'apk']);
  });
}
