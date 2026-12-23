import 'dart:io';

import 'package:fvm/fvm.dart';
import 'package:fvm/src/services/flutter_service.dart';
import 'package:fvm/src/services/process_service.dart';
import 'package:fvm/src/workflows/run_configured_flutter.workflow.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../testing_utils.dart';

void main() {
  group('ProcessService git environment scrubbing', () {
    late Directory tempDir;
    late ProcessService processService;

    setUp(() {
      tempDir = createTempDir('fvm_process_service_test');
      processService = ProcessService(TestFactory.context());
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test(
      'git commands ignore repository-scoped environment variables',
      () async {
        final repoA = Directory(p.join(tempDir.path, 'repo_a'))
          ..createSync(recursive: true);
        final repoB = Directory(p.join(tempDir.path, 'repo_b'))
          ..createSync(recursive: true);
        await runGitCommand(['init'], workingDirectory: repoA.path);
        await runGitCommand(['init'], workingDirectory: repoB.path);

        // Hooks of linked worktrees export an absolute GIT_DIR, which would
        // redirect the command away from its working directory.
        final result = await processService.run(
          'git',
          args: ['rev-parse', '--absolute-git-dir'],
          workingDirectory: repoA.path,
          environment: {'GIT_DIR': p.join(repoB.path, '.git')},
        );

        final resolvedRepoA = repoA.resolveSymbolicLinksSync();
        expect(
          p.equals(
            (result.stdout as String).trim(),
            p.join(resolvedRepoA, '.git'),
          ),
          isTrue,
          reason: 'GIT_DIR must not redirect git away from workingDirectory',
        );
      },
    );

    test(
      'SDK git commands keep local settings despite inline overrides',
      () async {
        final repo = Directory(p.join(tempDir.path, 'repo'))
          ..createSync(recursive: true);
        await runGitCommand(['init'], workingDirectory: repo.path);

        await runGitCommand(
          ['config', 'foo.bar', 'local'],
          workingDirectory: repo.path,
        );
        final result = await processService.run(
          'git',
          args: ['config', 'foo.bar'],
          workingDirectory: repo.path,
          environment: {
            'GIT_CONFIG_COUNT': '1',
            'GIT_CONFIG_KEY_0': 'foo.bar',
            'GIT_CONFIG_VALUE_0': 'baz',
          },
        );

        expect((result.stdout as String).trim(), 'local');
      },
    );

    const inlineSettings = {
      'GIT_CONFIG_COUNT': '1',
      'GIT_CONFIG_KEY_0': 'fvm.count',
      'GIT_CONFIG_VALUE_0': 'count',
      'GIT_CONFIG_PARAMETERS': "'fvm.params'='params'",
    };
    const gitSettings = {
      ...inlineSettings,
      'GIT_DIR': 'wrong-repository',
      'GIT_WORK_TREE': 'wrong-worktree',
      'GIT_CONFIG': 'wrong-file',
    };

    test('only project Dart commands inherit inline options for nested git',
        () async {
      final script = File(p.join(tempDir.path, 'probe.dart'))
        ..writeAsStringSync(r'''
import 'dart:io';
void main() {
  for (final key in ['GIT_CONFIG', 'GIT_DIR', 'GIT_WORK_TREE']) {
    if (Platform.environment.containsKey(key)) stdout.write(key);
  }
  for (final key in ['fvm.count', 'fvm.params']) {
    final value = Process.runSync('git', ['config', key]).stdout;
    stdout.write(value.toString().trim());
  }
}
''');
      final context = TestFactory.context(environmentOverrides: gitSettings);
      final workflow = RunConfiguredFlutterWorkflow(context);
      final delegated = await workflow.call('dart', args: [script.path]);
      expect(delegated.exitCode, 0);
      expect(delegated.stdout, 'countparams');

      final managed = await processService.run(
        'dart',
        args: [script.path],
        environment: gitSettings,
      );
      expect(managed.stdout, isEmpty);
      final git = await workflow.call('git', args: ['config', 'fvm.count']);
      expect(git.exitCode, 1);
      expect(git.stdout, isEmpty);
    });

    test('configured SDK gets inline settings only for project work', () async {
      final context = TestFactory.context(environmentOverrides: gitSettings);
      final version = FakeFlutterSdkFixture.install(
        context,
        FlutterVersion.parse('stable'),
      );
      context.get<CacheService>().setGlobal(version);
      final variables = gitSettings.keys.map((key) => '"\$$key"').join(' ');
      for (final name in ['dart', 'flutter']) {
        File(p.join(version.binPath, name)).writeAsStringSync(
          '#!/bin/sh\nprintf "%s" $variables\n',
        );
      }
      final inline = inlineSettings.values.join();
      final workflow = RunConfiguredFlutterWorkflow(context);
      for (final name in ['dart', 'flutter']) {
        final delegated = await workflow.call(name, args: ['pub', 'get']);
        expect(delegated.stdout, inline);
        final probe =
            await workflow.call(name, args: ['--verbose', '--version']);
        expect(probe.stdout, isEmpty);
      }

      final service = FlutterService(context);
      expect((await service.setup(version)).stdout, isEmpty);
      expect((await service.pubGet(version)).stdout, inline);
      expect((await service.pubGet(version, offline: true)).stdout, inline);
      for (final args in [
        ['pub', 'upgrade'],
        ['--verbose', 'pub', 'get'],
        ['--no-color', '--no-wrap', 'pub', 'get'],
        ['--quiet', 'pub', 'get'],
        ['--ci', 'pub', 'get'],
        ['--device-id', 'linux', '--ci', 'test'],
        ['-d', 'web-server', 'run'],
        ['--device-id=linux', 'build', 'linux'],
        ['build', 'apk'],
      ]) {
        final result = await service.runFlutter(args, version);
        expect(result.stdout, inline, reason: args.join(' '));
      }
      for (final args in [
        ['upgrade'],
        ['--verbose', 'downgrade'],
        ['--no-color', 'upgrade'],
        ['channel', 'beta'],
        ['--device-id', 'pub', 'upgrade'],
        ['--ci', '-d', 'run', 'channel', 'beta'],
        ['--device-id=pub', 'upgrade'],
        ['--device-id'],
        ['--unknown-option', 'pub', 'get'],
      ]) {
        final result = await service.runFlutter(args, version);
        expect(result.stdout, isEmpty, reason: args.join(' '));
      }
    }, skip: Platform.isWindows ? 'POSIX shell required' : false);

    test(
      'non-git commands keep caller-provided environment variables',
      () async {
        final result = await processService.run(
          'sh',
          args: ['-c', r'printf %s "$GIT_DIR"'],
          environment: {'GIT_DIR': 'passthrough'},
          runInShell: false,
        );

        expect(result.stdout as String, 'passthrough');
      },
      skip: Platform.isWindows ? 'POSIX shell required' : false,
    );
  });
}
