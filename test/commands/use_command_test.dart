import 'package:args/command_runner.dart';
import 'package:fvm/fvm.dart';
import 'package:fvm/src/services/logger_service.dart';
import 'package:io/io.dart';
import 'package:test/test.dart';

import '../src/workflows/test_logger.dart';
import '../testing_utils.dart';

class _CountingCacheService extends CacheService {
  _CountingCacheService(super.context);

  int listings = 0;

  @override
  Future<List<CacheFlutterVersion>> getAllVersions() {
    listings++;
    return super.getAllVersions();
  }
}

// Assuming this is defined in your testing_utils.dart
const _versionList = ['stable', 'beta', 'dev', '2.0.0'];

void main() {
  late TestCommandRunner runner;

  setUp(() {
    runner = TestFactory.fastCommandRunner();
  });

  group('Use workflow:', () {
    for (final (:pin, :argument, :selected, :listings) in [
      (pin: 'beta', argument: null, selected: 'beta', listings: 0),
      (pin: 'beta', argument: 'stable', selected: 'stable', listings: 0),
      (pin: null, argument: null, selected: 'stable', listings: 1),
    ]) {
      test('lists SDKs only for the chooser (pin: $pin, argument: $argument)',
          () async {
        final directory = pin == null
            ? createTempDir()
            : createConfiguredProject(name: 'pinned', flutter: pin);
        final context = TestFactory.fastContext(
          workingDirectoryOverride: directory.path,
          generators: {
            CacheService: _CountingCacheService.new,
            Logger: (context) =>
                TestLogger(context)..setSelectResponse('Select a version', 0),
          },
        );
        FakeFlutterSdkFixture.install(
          context,
          FlutterVersion.parse('stable'),
          state: FakeFlutterSdkState.installedSetup,
        );

        final code = await TestCommandRunner(context).run([
          'fvm',
          'use',
          if (argument != null) argument,
          '--force',
        ]);

        expect(code, ExitCode.success.code);
        final cache = context.get<CacheService>() as _CountingCacheService;
        expect(cache.listings, listings);
        final project = context.get<ProjectService>().findAncestor();
        expect(project.pinnedVersion?.name, selected);
      });
    }

    for (var version in _versionList) {
      test('Use $version', () async {
        final exitCode = await runner.run([
          'fvm',
          'use',
          version,
          '--force',
          '--skip-setup',
        ]);

        // Get the project and verify its configuration
        final project = runner.context.get<ProjectService>().findAncestor();
        final link = project.localVersionSymlinkPath.link;
        final linkExists = link.existsSync();

        // Check the symlink target
        final targetPath = link.targetSync();
        final valid = FlutterVersion.parse(version);
        final versionDir =
            runner.context.get<CacheService>().getVersionCacheDir(valid);

        // Perform assertions
        expect(targetPath, equals(versionDir.path));
        expect(linkExists, isTrue);
        expect(project.pinnedVersion?.name, version);
        expect(exitCode, ExitCode.success.code);
      });
    }
  });

  group('Pin functionality:', () {
    test('should pin channel to latest release', () async {
      final testDir = createTempDir();

      try {
        createPubspecYaml(testDir);

        final context = TestFactory.fastContext(
          workingDirectoryOverride: testDir.path,
        );
        final localRunner = TestCommandRunner(context);

        final exitCode = await localRunner.run([
          'fvm',
          'use',
          'stable',
          '--pin',
        ]);
        expect(exitCode, ExitCode.success.code);

        // Verify pinned to fixture-backed stable release, not channel
        final project = context.get<ProjectService>().findAncestor();
        expect(project.pinnedVersion?.name, isNot('stable'));
        expect(project.pinnedVersion?.name, equals('3.10.5'));
      } finally {
        if (testDir.existsSync()) {
          testDir.deleteSync(recursive: true);
        }
      }
    });

    test('should fail gracefully for master channel', () async {
      final testDir = createTempDir();

      try {
        createPubspecYaml(testDir);

        final context = TestFactory.fastContext(
          workingDirectoryOverride: testDir.path,
        );
        final localRunner = TestCommandRunner(context);

        expect(
          () => localRunner.runOrThrow(['fvm', 'use', 'master', '--pin']),
          throwsA(
            predicate<UsageException>(
              (e) => e.message.contains(
                'Cannot pin a version that is not in dev, beta or stable',
              ),
            ),
          ),
        );
      } finally {
        if (testDir.existsSync()) {
          testDir.deleteSync(recursive: true);
        }
      }
    });

    test('pin flag throws error for specific versions', () async {
      final testDir = createTempDir();

      try {
        createPubspecYaml(testDir);

        final context = TestFactory.fastContext(
          workingDirectoryOverride: testDir.path,
        );
        final localRunner = TestCommandRunner(context);

        // Pinning a specific version should throw an error
        expect(
          () => localRunner.runOrThrow(['fvm', 'use', '3.10.0', '--pin']),
          throwsA(
            predicate<UsageException>(
              (e) => e.message.contains(
                'Cannot pin a version that is not in dev, beta or stable',
              ),
            ),
          ),
        );
      } finally {
        if (testDir.existsSync()) {
          testDir.deleteSync(recursive: true);
        }
      }
    });

    test('should fail for invalid channel', () async {
      final testDir = createTempDir();

      try {
        createPubspecYaml(testDir);

        final context = TestFactory.fastContext(
          workingDirectoryOverride: testDir.path,
        );
        final localRunner = TestCommandRunner(context);

        expect(
          () => localRunner.runOrThrow([
            'fvm',
            'use',
            'invalid-channel',
            '--pin',
          ]),
          throwsA(
            predicate<UsageException>(
              (e) => e.message.contains(
                'Cannot pin a version that is not in dev, beta or stable',
              ),
            ),
          ),
        );
      } finally {
        if (testDir.existsSync()) {
          testDir.deleteSync(recursive: true);
        }
      }
    });
  });
}
