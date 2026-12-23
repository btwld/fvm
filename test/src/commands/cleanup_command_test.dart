import 'dart:io';

import 'package:fvm/src/models/config_model.dart';
import 'package:fvm/src/models/flutter_version_model.dart';
import 'package:fvm/src/models/project_model.dart';
import 'package:fvm/src/services/cache_service.dart';
import 'package:fvm/src/services/cleanup_service.dart';
import 'package:fvm/src/services/git_service.dart';
import 'package:fvm/src/services/logger_service.dart';
import 'package:fvm/src/services/project_registry_service.dart';
import 'package:fvm/src/utils/context.dart';
import 'package:io/io.dart';
import 'package:test/test.dart';

import '../../testing_utils.dart';

class _ConfirmLogger extends Logger {
  final void Function() onConfirm;

  _ConfirmLogger(super.context, this.onConfirm);

  @override
  bool confirm(String? message, {required bool defaultValue}) {
    onConfirm();
    return true;
  }
}

class _ChangingCache extends CacheService {
  _ChangingCache(super.context);

  @override
  Future<void> remove(FlutterVersion version) async {
    await super.remove(version);
    if (version.name == 'beta') {
      setGlobal(getVersion(FlutterVersion.parse('stable'))!);
    }
  }
}

Future<void> _commit(String directory) async {
  await runGitCommand(['add', '-A'], workingDirectory: directory);
  await runGitCommand([
    '-c',
    'user.name=Test',
    '-c',
    'user.email=test@example.org',
    'commit',
    '-m',
    'snapshot'
  ], workingDirectory: directory);
}

Future<void> _trackedSdk(String directory, String origin) async {
  await runGitCommand(['init', '--quiet'], workingDirectory: directory);
  await runGitCommand(['remote', 'add', 'origin', origin],
      workingDirectory: directory);
  await _commit(directory);
  await runGitCommand(['update-ref', 'refs/remotes/origin/stable', 'HEAD'],
      workingDirectory: directory);
}

void main() {
  group('fvm cleanup', () {
    test('shows unused SDK names', () async {
      final context = TestFactory.fastContext();
      (context.get<GitService>() as FakeGitService).managedSdkOverride = true;
      FakeFlutterSdkFixture.install(context, FlutterVersion.parse('3.10.0'));
      final runner = TestFactory.fastCommandRunner(context: context);

      final exitCode = await runner.run(['fvm', 'cleanup']);

      expect(exitCode, ExitCode.success.code);
      expect(
        context.get<Logger>().outputs.join('\n'),
        contains('fvm cleanup --remove-unused'),
      );
      expect(
        context.get<CacheService>().getVersion(FlutterVersion.parse('3.10.0')),
        isNotNull,
      );
    });

    test('removes unused SDKs only with explicit confirmation', () async {
      final context = TestFactory.fastContext();
      (context.get<GitService>() as FakeGitService).managedSdkOverride = true;
      FakeFlutterSdkFixture.install(context, FlutterVersion.parse('3.10.0'));
      final runner = TestFactory.fastCommandRunner(context: context);

      final exitCode = await runner.run([
        'fvm',
        'cleanup',
        '--remove-unused',
        '--yes',
      ]);

      expect(exitCode, ExitCode.success.code);
      expect(
        context.get<CacheService>().getVersion(FlutterVersion.parse('3.10.0')),
        isNull,
      );
    });

    test('shows the project command for a cached patch upgrade', () async {
      final projectDir = createConfiguredProject(
        name: 'cleanup_upgrade',
        flutter: '3.10.0',
      );
      final context = TestFactory.fastContext();
      FakeFlutterSdkFixture.install(
        context,
        FlutterVersion.parse('3.10.0'),
      );
      FakeFlutterSdkFixture.install(
        context,
        FlutterVersion.parse('3.10.5'),
      );
      context.get<ProjectRegistryService>().track(
            Project.loadFromDirectory(projectDir),
          );
      final runner = TestFactory.fastCommandRunner(context: context);

      expect(await runner.run(['fvm', 'cleanup']), ExitCode.success.code);

      final output = context.get<Logger>().outputs.join('\n');
      expect(output, contains('3.10.0 → 3.10.5'));
      expect(output, contains(projectDir.resolveSymbolicLinksSync()));
      expect(output, contains('fvm use 3.10.5'));
      expect(
        output,
        contains(
          'Newer cached patches recommended as upgrade targets are not',
        ),
      );
      expect(output, isNot(contains('fvm cleanup --remove-unused')));
    });

    test('does not remove unused SDKs with --yes alone', () async {
      final context = TestFactory.fastContext();
      FakeFlutterSdkFixture.install(context, FlutterVersion.parse('3.10.0'));
      final runner = TestFactory.fastCommandRunner(context: context);

      final exitCode = await runner.run(['fvm', 'cleanup', '--yes']);

      expect(exitCode, ExitCode.success.code);
      expect(
        context.get<CacheService>().getVersion(FlutterVersion.parse('3.10.0')),
        isNotNull,
      );
    });

    test('does not remove unused SDKs without confirmation', () async {
      final context = TestFactory.fastContext(skipInput: true);
      (context.get<GitService>() as FakeGitService).managedSdkOverride = true;
      FakeFlutterSdkFixture.install(context, FlutterVersion.parse('3.10.0'));
      final runner = TestFactory.fastCommandRunner(context: context);

      final exitCode = await runner.run([
        'fvm',
        'cleanup',
        '--remove-unused',
      ]);

      expect(exitCode, ExitCode.success.code);
      expect(
        context.get<CacheService>().getVersion(FlutterVersion.parse('3.10.0')),
        isNotNull,
      );
      expect(
        context.get<Logger>().outputs.join('\n'),
        contains('No SDKs were removed.'),
      );
    });

    test('keeps the recommended patch when removing unused SDKs', () async {
      final projectDir = createConfiguredProject(
        name: 'keep_target_cleanup',
        flutter: '3.10.0',
      );
      final context = TestFactory.fastContext();
      FakeFlutterSdkFixture.install(context, FlutterVersion.parse('3.10.0'));
      FakeFlutterSdkFixture.install(context, FlutterVersion.parse('3.10.5'));
      context.get<ProjectRegistryService>().track(
            Project.loadFromDirectory(projectDir),
          );
      final runner = TestFactory.fastCommandRunner(context: context);

      final exitCode = await runner.run([
        'fvm',
        'cleanup',
        '--remove-unused',
        '--yes',
      ]);

      expect(exitCode, ExitCode.success.code);
      expect(
        context.get<CacheService>().getVersion(FlutterVersion.parse('3.10.0')),
        isNotNull,
      );
      expect(
        context.get<CacheService>().getVersion(FlutterVersion.parse('3.10.5')),
        isNotNull,
      );
    });

    test('blocks removal when a registered config cannot be read', () async {
      final context = TestFactory.fastContext();
      (context.get<GitService>() as FakeGitService).managedSdkOverride = true;
      final project = Project.loadFromDirectory(
          createConfiguredProject(name: 'bad_cleanup'));
      context.get<ProjectRegistryService>().track(project);
      File(project.configPath).writeAsStringSync('{');
      final stable = FlutterVersion.parse('stable');
      FakeFlutterSdkFixture.install(context, stable);
      final runner = TestFactory.fastCommandRunner(context: context);

      expect(await runner.run(['fvm', 'cleanup']), ExitCode.success.code);
      final preview = context.get<Logger>().outputs.join('\n');
      expect(preview,
          contains(Directory(project.path).resolveSymbolicLinksSync()));
      expect(preview, isNot(contains('Unused SDKs:')));
      expect(preview, isNot(contains('fvm cleanup --remove-unused')));
      final code =
          await runner.run(['fvm', 'cleanup', '--remove-unused', '--yes']);
      expect(code, isNot(ExitCode.success.code));
      expect(context.get<CacheService>().getVersion(stable), isNotNull);
    });

    test('keeps custom, copied and unrelated SDKs alongside managed checkouts',
        () async {
      final context = TestFactory.fastContext();
      final manual = FlutterVersion.parse('custom_local');
      final copied = FlutterVersion.parse('3.10.0');
      final unrelated = FlutterVersion.parse('3.10.5');
      final stable = FlutterVersion.parse('stable');
      for (final version in [manual, copied, unrelated, stable]) {
        final sdk = FakeFlutterSdkFixture.install(context, version);
        if (version == copied) {
          Directory('${sdk.directory}/.git').deleteSync();
          continue;
        }
        await _trackedSdk(
            sdk.directory,
            version == unrelated
                ? 'https://example.invalid/other.git'
                : context.flutterUrl);
      }
      final runner = TestFactory.fastCommandRunner(context: context);

      final code =
          await runner.run(['fvm', 'cleanup', '--remove-unused', '--yes']);

      expect(code, ExitCode.success.code);
      expect(context.get<CacheService>().getVersion(manual), isNotNull);
      expect(context.get<CacheService>().getVersion(copied), isNotNull);
      expect(context.get<CacheService>().getVersion(unrelated), isNotNull);
      expect(context.get<CacheService>().getVersion(stable), isNull);
    });

    test('checks tag-only history against the local mirror', () async {
      final root = createTempDir('tag_mirror');
      final context = FvmContext.create(
          isTest: true,
          workingDirectoryOverride: root.path,
          configOverrides: AppConfig(
              cachePath: root.path,
              useGitCache: true,
              gitCachePath: '${root.path}/mirror.git'));
      final sdk = FakeFlutterSdkFixture.install(
          context, FlutterVersion.parse('stable'));
      await _trackedSdk(sdk.directory, context.flutterUrl);
      Future<void> git(List<String> args) async {
        await runGitCommand(args, workingDirectory: sdk.directory);
      }

      await git(['checkout', '--detach']);
      File('${sdk.directory}/release').writeAsStringSync('release');
      await _commit(sdk.directory);
      await git(['tag', 'release']);
      await git(['checkout', '--detach', 'HEAD~1']);
      final cleanup = context.get<CleanupService>();
      expect((await cleanup.plan()).removable, isEmpty);
      final mirror = context.gitCachePath;
      await git(['clone', '--bare', sdk.directory, mirror]);
      expect((await cleanup.plan()).removable, isEmpty);
      await runGitCommand(['remote', 'set-url', 'origin', context.flutterUrl],
          workingDirectory: mirror);
      expect((await cleanup.plan()).removable, contains('stable'));
      await runGitCommand(['tag', '-d', 'release'], workingDirectory: mirror);
      expect(await cleanup.removeIfUnused('stable'), isFalse);
      expect(Directory(sdk.directory).existsSync(), isTrue);
    });

    for (final kind in ['edit', 'untracked', 'commit', 'stash']) {
      test('keeps local work during cleanup: $kind', () async {
        final context = TestFactory.fastContext();
        final sdk = FakeFlutterSdkFixture.install(
            context, FlutterVersion.parse('stable'));
        await _trackedSdk(sdk.directory, context.flutterUrl);
        final cleanup = context.get<CleanupService>();
        expect((await cleanup.plan()).removable, contains('stable'));
        final file =
            File(kind == 'edit' ? sdk.flutterExec : '${sdk.directory}/notes');
        file.writeAsStringSync('local');
        if (kind == 'commit') await _commit(sdk.directory);
        if (kind == 'stash') {
          await runGitCommand([
            '-c',
            'user.name=Test',
            '-c',
            'user.email=test@example.org',
            'stash',
            'push',
            '-u'
          ], workingDirectory: sdk.directory);
        }
        expect((await cleanup.plan()).removable, isEmpty);
        expect(await cleanup.removeIfUnused('stable'), isFalse);
        expect(Directory(sdk.directory).existsSync(), isTrue);
      });
    }

    for (final kind in ['project', 'flavor', 'global', 'case']) {
      test('protects a pin through an alias: $kind', () async {
        final context = TestFactory.fastContext();
        final sdk = FakeFlutterSdkFixture.install(
            context, FlutterVersion.parse('stable'));
        await _trackedSdk(sdk.directory, context.flutterUrl);
        final name = kind == 'case' ? 'STABLE' : 'custom_link';
        final alias = '${context.versionsCachePath}/$name';
        if (kind == 'case') {
          if (!Directory(alias).existsSync()) {
            markTestSkipped('Case-sensitive volume');
            return;
          }
        } else {
          Link(alias).createSync(sdk.directory);
        }
        if (kind == 'global' || kind == 'case') {
          Link(context.globalCacheLink).createSync(alias);
        } else {
          final dir = createConfiguredProject(
              name: 'alias',
              flutter: kind == 'flavor' ? 'beta' : name,
              flavors: kind == 'flavor' ? {'dev': name} : {});
          context
              .get<ProjectRegistryService>()
              .track(Project.loadFromDirectory(dir));
        }
        final cleanup = context.get<CleanupService>();
        expect((await cleanup.plan()).unused, isNot(contains('stable')));
        expect(await cleanup.removeIfUnused('stable'), isFalse);
        expect(Directory(alias).existsSync(), isTrue);
      });
    }

    test('stops when a config breaks during confirmation', () async {
      final project = Project.loadFromDirectory(
        createConfiguredProject(name: 'bad_during_prompt'),
      );
      final context = TestFactory.fastContext(
        generators: {
          Logger: (context) => _ConfirmLogger(context, () {
                File(project.configPath).writeAsStringSync('{');
              }),
        },
      );
      (context.get<GitService>() as FakeGitService).managedSdkOverride = true;
      context.get<ProjectRegistryService>().track(project);
      final beta = FlutterVersion.parse('beta');
      FakeFlutterSdkFixture.install(context, beta);
      final runner = TestFactory.fastCommandRunner(context: context);

      final code = await runner.run(['fvm', 'cleanup', '--remove-unused']);

      expect(code, ExitCode.data.code);
      expect(context.get<CacheService>().getVersion(beta), isNotNull);
    });

    test('rechecks SDK ownership after confirmation', () async {
      final context = TestFactory.fastContext(
        generators: {
          Logger: (context) => _ConfirmLogger(context, () {
                (context.get<GitService>() as FakeGitService)
                    .managedSdkOverride = false;
              }),
        },
      );
      final git = context.get<GitService>() as FakeGitService;
      git.managedSdkOverride = true;
      final stable = FlutterVersion.parse('stable');
      FakeFlutterSdkFixture.install(context, stable);
      final runner = TestFactory.fastCommandRunner(context: context);

      expect(await runner.run(['fvm', 'cleanup', '--remove-unused']),
          ExitCode.success.code);
      expect(git.managedSdkOverride, isFalse);
      expect(context.get<CacheService>().getVersion(stable), isNotNull);
    });

    test(
        'rechecks flavor pins after confirmation without expanding the selection',
        () async {
      final dir = createConfiguredProject(name: 'change_at_prompt');
      final context = TestFactory.fastContext(
        generators: {
          Logger: (context) => _ConfirmLogger(context, () {
                createProjectConfig(
                    const ProjectConfig(flavors: {'dev': 'beta'}), dir);
              }),
        },
      );
      (context.get<GitService>() as FakeGitService).managedSdkOverride = true;
      context
          .get<ProjectRegistryService>()
          .track(Project.loadFromDirectory(dir));
      final stable = FlutterVersion.parse('stable');
      final beta = FlutterVersion.parse('beta');
      FakeFlutterSdkFixture.install(context, stable);
      FakeFlutterSdkFixture.install(context, beta);
      final runner = TestFactory.fastCommandRunner(context: context);

      expect(await runner.run(['fvm', 'cleanup', '--remove-unused']),
          ExitCode.success.code);

      expect(
          context
              .get<ProjectRegistryService>()
              .calculateUsage()
              .countFor('beta'),
          1);
      expect(context.get<CacheService>().getVersion(stable), isNotNull);
      expect(context.get<CacheService>().getVersion(beta), isNotNull);
    });

    test('rechecks the global link between deletions even with --yes',
        () async {
      final context = TestFactory.fastContext(
          generators: {CacheService: _ChangingCache.new});
      (context.get<GitService>() as FakeGitService).managedSdkOverride = true;
      final stable = FlutterVersion.parse('stable');
      final beta = FlutterVersion.parse('beta');
      FakeFlutterSdkFixture.install(context, stable);
      FakeFlutterSdkFixture.install(context, beta);
      final runner = TestFactory.fastCommandRunner(context: context);

      expect(await runner.run(['fvm', 'cleanup', '--remove-unused', '--yes']),
          ExitCode.success.code);

      expect(context.get<CacheService>().getVersion(beta), isNull);
      expect(context.get<CacheService>().getVersion(stable), isNotNull);
    });

    test('does not remove SDKs when the registry is malformed', () async {
      final context = TestFactory.fastContext();
      FakeFlutterSdkFixture.install(context, FlutterVersion.parse('3.10.0'));
      File(context.projectsRegistryPath)
        ..createSync(recursive: true)
        ..writeAsStringSync('not-json');
      final runner = TestFactory.fastCommandRunner(context: context);

      final exitCode = await runner.run([
        'fvm',
        'cleanup',
        '--remove-unused',
        '--yes',
      ]);

      expect(exitCode, isNot(ExitCode.success.code));
      expect(
        context.get<CacheService>().getVersion(FlutterVersion.parse('3.10.0')),
        isNotNull,
      );
    });
  });
}
