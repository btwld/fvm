import 'dart:io';

import 'package:fvm/src/models/flutter_version_model.dart';
import 'package:fvm/src/services/logger_service.dart';
import 'package:io/io.dart';
import 'package:test/test.dart';

import '../../testing_utils.dart';
import '../workflows/test_logger.dart';

void main() {
  group('RemoveCommand', () {
    test(
      'should remove all versions when user confirms with --all flag',
      () async {
        // Create context with TestLogger that says Yes
        final context = TestFactory.context(
          generators: {
            Logger: (context) => TestLogger(context)
              ..setConfirmResponse('remove all versions', true),
          },
          skipInput: false, // Allow user input for testing
        );

        final customRunner = TestCommandRunner(context);

        // Create some test content in cache directory
        final cacheDir = Directory(context.versionsCachePath);
        final version1Dir = Directory('${cacheDir.path}/3.10.0');
        final version2Dir = Directory('${cacheDir.path}/3.11.0');
        version1Dir.createSync(recursive: true);
        version2Dir.createSync(recursive: true);
        expect(cacheDir.existsSync(), isTrue);

        await runnerZoned(customRunner, ['fvm', 'remove', '--all']);

        expect(cacheDir.existsSync(), isFalse);

        // Verify the confirmation prompt was shown
        final logger = customRunner.context.get<Logger>();
        expect(
          logger.outputs.any(
            (msg) =>
                msg.contains('Are you sure you want to remove all versions'),
          ),
          isTrue,
        );
        expect(
          logger.outputs.any((msg) => msg.contains('User response: Yes')),
          isTrue,
        );
      },
    );

    test(
      'should not remove versions when user declines with --all flag',
      () async {
        // Create context with TestLogger that says No
        final context = TestFactory.context(
          generators: {
            Logger: (context) => TestLogger(context)
              ..setConfirmResponse('remove all versions', false),
          },
          skipInput: false, // Allow user input for testing
        );

        final customRunner = TestCommandRunner(context);

        // Create some test content in cache directory
        final cacheDir = Directory(context.versionsCachePath);
        final version1Dir = Directory('${cacheDir.path}/3.10.0');
        final version2Dir = Directory('${cacheDir.path}/3.11.0');
        version1Dir.createSync(recursive: true);
        version2Dir.createSync(recursive: true);
        expect(cacheDir.existsSync(), isTrue);

        await runnerZoned(customRunner, ['fvm', 'remove', '--all']);

        expect(cacheDir.existsSync(), isTrue);
        expect(version1Dir.existsSync(), isTrue);
        expect(version2Dir.existsSync(), isTrue);

        // Verify the confirmation prompt was shown
        final logger = customRunner.context.get<Logger>();
        expect(
          logger.outputs.any(
            (msg) =>
                msg.contains('Are you sure you want to remove all versions'),
          ),
          isTrue,
        );
        expect(
          logger.outputs.any((msg) => msg.contains('User response: No')),
          isTrue,
        );
        // Should not see success message
        expect(
          logger.outputs.any((msg) => msg.contains('has been deleted')),
          isFalse,
        );
      },
    );

    for (final target in [
      '.',
      'team',
      'team/..',
      'team/../stable',
      'partial',
    ]) {
      test('refuses to remove $target as an installed SDK', () async {
        final runner = TestFactory.fastCommandRunner();
        final cache = runner.context.versionsCachePath;
        final files = [
          for (final name in ['stable', 'team/stable', 'team/beta'])
            File('$cache/$name/version')..createSync(recursive: true),
          File('$cache/partial/keep')..createSync(recursive: true),
        ];

        final result = await runner.run(['fvm', 'remove', target]);

        expect(files.every((file) => file.existsSync()), isTrue);
        expect(result, ExitCode.data.code);
      });
    }

    for (final linked in ['team', 'team/stable']) {
      test('preserves the linked path $linked and its target', () async {
        final runner = TestFactory.fastCommandRunner();
        final outside = createTempDir();
        final marker = File(linked == 'team'
            ? '${outside.path}/stable/version'
            : '${outside.path}/version')
          ..createSync(recursive: true);
        final link = Link('${runner.context.versionsCachePath}/$linked')
          ..createSync(outside.path, recursive: true);

        final result = await runner.run(['fvm', 'remove', 'team/stable']);

        expect(marker.existsSync(), isTrue);
        expect(link.existsSync(), isTrue);
        expect(result, ExitCode.data.code);
      });
    }

    test('removes only the selected SDK before setup', () async {
      final runner = TestFactory.fastCommandRunner();
      Directory install(String name) => Directory(FakeFlutterSdkFixture.install(
            runner.context,
            FlutterVersion.parse(name),
          ).directory);
      final stable = install('stable');
      final first = install('team/stable');
      final second = install('team/beta');

      expect(await runner.run(['fvm', 'remove', 'team/stable']),
          ExitCode.success.code);

      expect(first.existsSync(), isFalse);
      expect(second.existsSync(), isTrue);
      expect(stable.existsSync(), isTrue);
    });

    test('removes a forked release pinned to a channel by its cache name',
        () async {
      final runner = TestFactory.fastCommandRunner();
      final sdk =
          File('${runner.context.versionsCachePath}/team/3.10.0/version')
            ..createSync(recursive: true);
      final result = await runner.run(['fvm', 'remove', 'team/3.10.0@beta']);

      expect(result, ExitCode.success.code);
      expect(sdk.existsSync(), isFalse);
    });

    test('should handle non-existent version gracefully', () async {
      final context = TestFactory.context();
      final customRunner = TestCommandRunner(context);

      await runnerZoned(customRunner, ['fvm', 'remove', '3.99.0']);

      // Verify appropriate message was shown
      final logger = customRunner.context.get<Logger>();
      expect(
        logger.outputs.any((msg) => msg.contains('3.99.0 is not installed')),
        isTrue,
      );
    });

    test(
      'should use correct default value (false) for destructive operation',
      () async {
        // This test verifies that the default value is false (safe for destructive operations)
        final context = TestFactory.context(
          skipInput: true, // This will use default value (false)
        );

        final customRunner = TestCommandRunner(context);

        // Create some test content in cache directory
        final cacheDir = Directory(context.versionsCachePath);
        final version1Dir = Directory('${cacheDir.path}/3.10.0');
        version1Dir.createSync(recursive: true);
        expect(cacheDir.existsSync(), isTrue);

        await runnerZoned(customRunner, ['fvm', 'remove', '--all']);

        expect(cacheDir.existsSync(), isTrue); // Should not be deleted

        // Verify the confirmation was skipped with default value
        final logger = customRunner.context.get<Logger>();
        expect(
          logger.outputs.any(
            (msg) => msg.contains('Skipping input confirmation'),
          ),
          isTrue,
        );
        expect(
          logger.outputs.any(
            (msg) => msg.contains('Using default value of false'),
          ),
          isTrue,
        );
      },
    );
  });
}
