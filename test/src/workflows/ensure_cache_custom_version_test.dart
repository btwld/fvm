import 'dart:io';

import 'package:fvm/fvm.dart';
import 'package:fvm/src/services/flutter_service.dart';
import 'package:fvm/src/services/logger_service.dart';
import 'package:fvm/src/workflows/ensure_cache.workflow.dart';
import 'package:test/test.dart';

import '../../testing_utils.dart';

void main() {
  for (final name in ['custom_handmade', '3.10.0']) {
    for (final force in [false, true]) {
      test('preserves an unverified SDK $name (force: $force)', () async {
        final context = TestFactory.fastContext(
          environmentOverrides: {'CI': 'true'},
        );
        final sdk = FakeFlutterSdkFixture.install(
          context,
          FlutterVersion.parse(name),
          state: FakeFlutterSdkState.invalidExecutable,
        );
        final marker = File('${sdk.directory}/my-work')
          ..writeAsStringSync('original');
        if (!force && !Platform.isWindows) {
          File(sdk.flutterExec)
            ..createSync(recursive: true)
            ..writeAsStringSync('not executable');
        }

        final workflow = EnsureCacheWorkflow(context);
        for (final retry in [0, 1]) {
          await expectLater(
            workflow(sdk, force: force, retryCount: retry),
            throwsA(isA<AppException>()
                .having((e) => e.toString(), 'path', contains(sdk.directory))),
          );
          expect(marker.readAsStringSync(), 'original');
        }
        final flutter = context.get<FlutterService>() as FakeFlutterService;
        expect(flutter.installedVersions, isEmpty);
      });
    }
  }

  for (final alternate in [
    '../../../../../mirror.git/objects',
    Directory.systemTemp.absolute.path
  ]) {
    test('keeps a broken checkout with alternate $alternate in place',
        () async {
      final context = TestFactory.fastContext(skipInput: true);
      final sdk = FakeFlutterSdkFixture.install(
          context, FlutterVersion.parse('stable'),
          state: FakeFlutterSdkState.invalidExecutable);
      await runGitCommand(['init'], workingDirectory: sdk.directory);
      await runGitCommand(['remote', 'add', 'origin', context.flutterUrl],
          workingDirectory: sdk.directory);
      final file = File('${sdk.directory}/.git/objects/info/alternates')
        ..createSync(recursive: true)
        ..writeAsStringSync(alternate);

      await expectLater(
          EnsureCacheWorkflow(context).call(sdk), throwsA(isA<AppException>()));
      expect(file.readAsStringSync(), alternate);
      expect(
          (context.get<FlutterService>() as FakeFlutterService)
              .installedVersions,
          isEmpty);
    });
  }

  for (final managed in [false, true]) {
    test('checks local Git origin before SDK repair (managed: $managed)',
        () async {
      final context = TestFactory.fastContext(skipInput: true);
      final sdk = FakeFlutterSdkFixture.install(
        context,
        FlutterVersion.parse('3.10.0'),
        state: FakeFlutterSdkState.invalidExecutable,
      );
      final directory = Directory(sdk.directory);
      for (final args in [
        ['init', '--quiet'],
        [
          'remote',
          'add',
          'origin',
          managed ? context.flutterUrl : 'https://example.invalid/other.git'
        ],
      ]) {
        final result =
            Process.runSync('git', args, workingDirectory: sdk.directory);
        expect(result.exitCode, 0, reason: result.stderr.toString());
      }
      final marker = File('${sdk.directory}/my-work')
        ..writeAsStringSync('original');
      final repair = EnsureCacheWorkflow(context).call(sdk);
      if (!managed) {
        await expectLater(repair, throwsA(isA<AppException>()));
        expect(marker.readAsStringSync(), 'original');
        return;
      }
      expect((await repair).name, sdk.name);
      expect(File(sdk.flutterExec).existsSync(), isTrue);
      final backup = directory.parent
          .listSync(recursive: true)
          .whereType<File>()
          .singleWhere((entry) => entry.path.endsWith('my-work'));
      expect(backup.readAsStringSync(), 'original');
    });
  }

  test(
    'custom local SDK does not warn when metadata differs from the label',
    () async {
      final context = TestFactory.fastContext(
        generators: {
          Logger: (context) => RecordingLogger(context),
        },
      );
      final logger = context.get<Logger>() as RecordingLogger;
      logger.level = Level.info;
      final flutterService =
          context.get<FlutterService>() as FakeFlutterService;

      final version = FlutterVersion.parse('custom_flock_dev');
      FakeFlutterSdkFixture.install(
        context,
        version,
        state: FakeFlutterSdkState.versionMismatch,
        mismatchCachedVersion: '3.50.0-1.0.pre-369',
      );

      final cacheService = context.get<CacheService>();
      final cached = cacheService.getVersion(version);
      expect(cached?.flutterSdkVersion, '3.50.0-1.0.pre-369');

      final integrity = await cacheService.verifyCacheIntegrity(cached!);
      final installCountBefore = flutterService.installedVersions.length;
      final result = await EnsureCacheWorkflow(context).call(
        version,
        maintainGitCacheOnHit: false,
      );

      expect(result.name, 'custom_flock_dev');
      expect(flutterService.installedVersions.length, installCountBefore);
      expect(integrity, CacheIntegrity.valid);
      expect(logger.warnings, isEmpty);
      expect(
        logger.debugMessages,
        contains(
          'Not checking for version mismatch as local version is being used.',
        ),
      );
    },
  );
}

class RecordingLogger extends Logger {
  final List<String> warnings = [];
  final List<String> debugMessages = [];

  RecordingLogger(super.context);

  @override
  void warn([String message = '']) {
    warnings.add(message);
    super.warn(message);
  }

  @override
  void debug([String message = '']) {
    debugMessages.add(message);
    super.debug(message);
  }
}
