import 'dart:io';

import 'package:fvm/fvm.dart';
import 'package:fvm/src/services/flutter_service.dart';
import 'package:io/io.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../testing_utils.dart';

void main() {
  group('Enhanced Install Command Tests:', () {
    late TestCommandRunner runner;

    setUp(() {
      runner = TestFactory.fastCommandRunner();
    });

    group('Install command flags:', () {
      test('Install with --setup flag', () async {
        const version = 'stable';
        final flutterService =
            runner.context.get<FlutterService>() as FakeFlutterService;

        final exitCode = await runner.runOrThrow([
          'fvm',
          'install',
          version,
          '--setup',
        ]);

        expect(exitCode, ExitCode.success.code);

        // Verify installation
        final cacheVersion = runner.context.get<CacheService>().getVersion(
              FlutterVersion.parse(version),
            );
        expect(cacheVersion, isNotNull, reason: 'Install with setup failed');
        expect(flutterService.installedVersions, hasLength(1));
        expect(flutterService.setupVersions, contains(version));
        expect(cacheVersion!.isSetup, isTrue);
      });

      test('Install with --skip-pub-get flag', () async {
        const version = 'stable';
        final flutterService =
            runner.context.get<FlutterService>() as FakeFlutterService;

        final exitCode = await runner.runOrThrow([
          'fvm',
          'install',
          version,
          '--skip-pub-get',
        ]);

        expect(exitCode, ExitCode.success.code);

        // Verify installation
        final cacheVersion = runner.context.get<CacheService>().getVersion(
              FlutterVersion.parse(version),
            );
        expect(
          cacheVersion,
          isNotNull,
          reason: 'Install with skip-pub-get failed',
        );
        expect(flutterService.installedVersions, hasLength(1));
        expect(flutterService.pubGetCalls, isEmpty);
      });

      test('Install with both --setup and --skip-pub-get flags', () async {
        const version = 'beta';
        final flutterService =
            runner.context.get<FlutterService>() as FakeFlutterService;

        final exitCode = await runner.runOrThrow([
          'fvm',
          'install',
          version,
          '--setup',
          '--skip-pub-get',
        ]);

        expect(exitCode, ExitCode.success.code);

        // Verify installation
        final cacheVersion = runner.context.get<CacheService>().getVersion(
              FlutterVersion.parse(version),
            );
        expect(
          cacheVersion,
          isNotNull,
          reason: 'Install with multiple flags failed',
        );
        expect(flutterService.installedVersions, hasLength(1));
        expect(flutterService.setupVersions, contains(version));
        expect(flutterService.pubGetCalls, isEmpty);
        expect(cacheVersion!.isSetup, isTrue);
      });
    });

    group('Install from project configuration:', () {
      for (final (args, :setup, :pubGet) in [
        (['install'], setup: true, pubGet: true),
        (['use'], setup: true, pubGet: true),
        (['use', '--skip-pub-get'], setup: true, pubGet: false),
        (['use', '--skip-setup'], setup: false, pubGet: false),
        (['install', '--no-setup'], setup: false, pubGet: false),
      ]) {
        test('${args.join(' ')} uses the current SDK metadata', () async {
          final project = createConfiguredProject(name: 'first_setup');
          final context = TestFactory.fastContext(
            workingDirectoryOverride: project.path,
          );
          final flutter = context.get<FlutterService>() as FakeFlutterService;

          final code = await TestCommandRunner(context).run(['fvm', ...args]);

          expect(code, ExitCode.success.code);
          expect(flutter.setupVersions, [if (setup) 'stable']);
          expect(flutter.pubGetCalls, [
            if (pubGet) (version: 'stable', offline: true),
          ]);
          final version = File(p.join(project.path, '.fvm', 'version'));
          expect(version.readAsStringSync(), setup ? '3.10.5' : 'stable');
        });
      }

      test('Install without version uses project config', () async {
        // Create a temporary directory for this test
        final tempDir = createTempDir('fvm_install_test');

        // Create a .fvmrc file with a version
        const projectVersion = 'stable';
        final configFile = File(p.join(tempDir.path, '.fvmrc'));
        configFile.writeAsStringSync('{"flutter": "$projectVersion"}');

        // Create a fresh runner in this directory
        final testContext = TestFactory.fastContext(
          workingDirectoryOverride: tempDir.path,
        );
        final localRunner = TestCommandRunner(testContext);

        // Install without specifying version
        final exitCode = await localRunner.runOrThrow(['fvm', 'install']);
        expect(exitCode, ExitCode.success.code);

        // Verify the project version was installed
        final cacheVersion = localRunner.context.get<CacheService>().getVersion(
              FlutterVersion.parse(projectVersion),
            );
        expect(
          cacheVersion != null,
          true,
          reason: 'Project config install failed',
        );
      });

      test(
        'Install without version and no config shows helpful error',
        () async {
          // Ensure no config file exists
          final configFile = File(
            p.join(runner.context.workingDirectory, '.fvmrc'),
          );
          if (configFile.existsSync()) {
            configFile.deleteSync();
          }

          // Should fail with helpful message
          expect(
            () => runner.runOrThrow(['fvm', 'install']),
            throwsA(isA<Exception>()),
          );
        },
      );
    });

    group('Install version formats:', () {
      test('Install version with v prefix', () async {
        const version =
            'v1.12.0'; // Use a version that actually exists with v prefix

        final exitCode = await runner.runOrThrow(['fvm', 'install', version]);
        expect(exitCode, ExitCode.success.code);

        // Verify installation (should strip v prefix)
        final cacheVersion = runner.context.get<CacheService>().getVersion(
              FlutterVersion.parse(version),
            );
        expect(
          cacheVersion != null,
          true,
          reason: 'Install with v prefix failed',
        );
      });

      test('Install version with channel suffix', () async {
        const version = '3.19.0@beta';

        final exitCode = await runner.runOrThrow(['fvm', 'install', version]);
        expect(exitCode, ExitCode.success.code);

        // Verify installation
        final cacheVersion = runner.context.get<CacheService>().getVersion(
              FlutterVersion.parse(version),
            );
        expect(
          cacheVersion != null,
          true,
          reason: 'Install with channel suffix failed',
        );
      });

      test('Install git commit hash', () async {
        const commitHash = 'f4c74a6ec3';

        final exitCode = await runner.runOrThrow([
          'fvm',
          'install',
          commitHash,
        ]);
        expect(exitCode, ExitCode.success.code);

        // Verify installation
        final cacheVersion = runner.context.get<CacheService>().getVersion(
              FlutterVersion.parse(commitHash),
            );
        expect(
          cacheVersion != null,
          true,
          reason: 'Install commit hash failed',
        );
      });
    });

    group('Install error handling:', () {
      test('Install invalid version format fails gracefully', () async {
        expect(
          () => runner.runOrThrow(['fvm', 'install', 'invalid.version.format']),
          throwsA(isA<Exception>()),
        );
      });

      test('Install with invalid channel fails gracefully', () async {
        expect(
          () => runner.runOrThrow(['fvm', 'install', '3.19.0@invalidchannel']),
          throwsA(isA<Exception>()),
        );
      });
    });

    group('Install command help and usage:', () {
      test('Install help shows correct usage', () async {
        // Help commands should return success, not throw exceptions
        final exitCode = await runner.runOrThrow(['fvm', 'install', '--help']);
        expect(exitCode, ExitCode.success.code);
      });

      test('Install with invalid flags shows usage', () async {
        expect(
          () => runner.runOrThrow(['fvm', 'install', '--invalid-flag']),
          throwsA(isA<Exception>()),
        );
      });
    });
  });
}
