import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:fvm/fvm.dart';
import 'package:io/io.dart';
import 'package:test/test.dart';

import '../testing_utils.dart';

void main() {
  test('version probe leaves an overdue update check untouched', () async {
    final path = TestFactory.context().appConfigPath;
    LocalAppConfig(lastUpdateCheck: DateTime.utc(2020)).save(path: path);
    final settings = File(path);
    final original = settings.readAsStringSync();
    final context = TestFactory.fastContext(appConfigPath: path);
    expect(context.lastUpdateCheck, DateTime.utc(2020));
    final runner = TestFactory.fastCommandRunner(context: context);

    expect(await runner.run(['fvm', '--version']), ExitCode.success.code);
    expect(settings.readAsStringSync(), original);
  });

  test('reports an unknown command instead of printing the version', () async {
    final runner = TestFactory.fastCommandRunner();

    await expectLater(
      () => runner.runOrThrow(['fvm', 'fluter', '--version']),
      throwsA(
        isA<UsageException>().having(
          (error) => error.message,
          'message',
          contains('fluter'),
        ),
      ),
    );
    expect(
      await runner.run(['fvm', 'fluter', '--version']),
      ExitCode.usage.code,
    );
  });
}
