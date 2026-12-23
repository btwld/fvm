// Run explicitly with Dart 3.9+ and the listed Melos versions in the pub cache.
@TestOn('posix')
@Tags(['integration'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:fvm/src/models/config_model.dart';
import 'package:fvm/src/models/project_model.dart';
import 'package:fvm/src/services/logger_service.dart';
import 'package:fvm/src/workflows/update_melos_settings.workflow.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../src/workflows/test_logger.dart';
import '../testing_utils.dart';

void main() {
  for (final version in ['6.3.3', '7.8.2', '8.11.1']) {
    test('Melos $version launched from a member uses the selected Flutter SDK',
        () async {
      final legacy = version.startsWith('6.');
      final dirs = TempDirectoryTracker();
      addTearDown(dirs.cleanUp);
      final root = dirs.create();
      final member = Directory(p.join(root.path, 'apps', 'client'))
        ..createSync(recursive: true);
      const probe = 'probe: flutter --version';
      final pubspec = File(p.join(root.path, 'pubspec.yaml'))
        ..writeAsStringSync('''
name: example
environment:
  sdk: ^3.9.0
dev_dependencies:
  melos: $version
${legacy ? '' : 'workspace: [apps/client]\nmelos:\n  scripts:\n    $probe'}
''');
      final standalone = File(p.join(root.path, 'melos.yaml'))
        ..writeAsStringSync(
            'name: example\npackages: [apps/*]\nscripts:\n  $probe\n');
      final client = File(p.join(member.path, 'pubspec.yaml'))
        ..writeAsStringSync('name: client\nenvironment:\n  sdk: ^3.9.0\n'
            '${legacy ? '' : 'resolution: workspace\nmelos: {}\n'}');
      final untouched = legacy ? pubspec : standalone;
      final before = untouched.readAsStringSync();
      final originalMember = client.readAsStringSync();
      final context = TestFactory.fastContext(generators: {
        Logger: (ctx) => TestLogger(ctx)..setConfirmResponse('configure', true),
      });
      createProjectConfig(ProjectConfig(flutter: '3.10.0'), member);
      final project = Project.loadFromDirectory(member);
      final sdk =
          FakeFlutterSdkFixture.install(context, project.pinnedVersion!);
      File(sdk.flutterExec).writeAsStringSync('#!/bin/sh\necho FVM_SELECTED\n');
      Link(p.join(project.localFvmPath, 'flutter_sdk'))
          .createSync(sdk.directory, recursive: true);

      Future<String> dart(Directory cwd, List<String> args) async {
        final environment = Map.of(Platform.environment)
          ..remove('MELOS_SDK_PATH')
          ..remove('FLUTTER_ROOT')
          ..['PATH'] =
              '${p.dirname(Platform.resolvedExecutable)}:/usr/bin:/bin';
        final result = await Process.run(
          Platform.resolvedExecutable,
          args,
          workingDirectory: cwd.path,
          environment: environment,
          includeParentEnvironment: false,
        );
        expect(result.exitCode, 0,
            reason: '${result.stdout}\n${result.stderr}');
        return result.stdout as String;
      }

      await dart(root, ['pub', 'get', '--offline']);
      final update = UpdateMelosSettingsWorkflow(context);
      await update(project);
      await update(project);
      expect(untouched.readAsStringSync(), before);
      expect(client.readAsStringSync(), originalMember);

      // Melos 6 members don't share the root's package resolution.
      final config =
          File(p.join(root.path, '.dart_tool', 'package_config.json'));
      final packages =
          jsonDecode(config.readAsStringSync())['packages'] as List;
      final melos = packages.singleWhere((pkg) => pkg['name'] == 'melos');
      final cli = config.uri.resolve("${melos['rootUri']}/bin/melos.dart");
      final output = await dart(member, [
        '--packages=${config.path}',
        cli.toFilePath(),
        'run',
        'probe',
        '--no-select',
      ]);
      expect(output, contains('FVM_SELECTED'));
    });
  }
}
