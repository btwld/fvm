import 'dart:io';

import 'package:fvm/src/models/config_model.dart';
import 'package:fvm/src/models/project_model.dart';
import 'package:fvm/src/services/logger_service.dart';
import 'package:fvm/src/services/project_service.dart';
import 'package:fvm/src/utils/constants.dart';
import 'package:fvm/src/utils/context.dart';
import 'package:fvm/src/workflows/update_melos_settings.workflow.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:yaml/yaml.dart';

import '../../testing_utils.dart';
import 'test_logger.dart';

void linkSdk(FvmContext context, Project project) {
  final sdk = FakeFlutterSdkFixture.install(context, project.pinnedVersion!);
  final link = Link(p.join(project.localFvmPath, 'flutter_sdk'));
  if (link.existsSync()) link.deleteSync();
  link.createSync(sdk.directory, recursive: true);
}

void main() {
  group('UpdateMelosSettingsWorkflow', () {
    late TestCommandRunner runner;
    late TempDirectoryTracker tempDirs;

    setUp(() {
      runner = TestFactory.commandRunner();
      tempDirs = TempDirectoryTracker();
    });

    tearDown(() {
      tempDirs.cleanUp();
    });

    group('Melos in pubspec.yaml', () {
      late Directory root;
      late File pubspec;

      setUp(() {
        root = tempDirs.create();
        Directory(p.join(root.path, '.git')).createSync();
        pubspec = File(p.join(root.path, 'pubspec.yaml'));
      });

      Future<Logger> runUpdate({
        Directory? from,
        bool confirm = true,
        bool enabled = true,
        bool installSdk = true,
        bool privileged = true,
      }) async {
        final directory = from ?? root;
        createProjectConfig(
          ProjectConfig(flutter: '3.10.0', updateMelosSettings: enabled),
          directory,
        );
        final context = TestFactory.context(
          privilegedAccess: privileged,
          generators: {
            Logger: (context) => TestLogger(context)
              ..setConfirmResponse('configure', confirm)
              ..setConfirmResponse('Update existing FVM path', confirm),
          },
        );
        final project = context.get<ProjectService>().findAncestor(
              directory: directory,
            );
        if (installSdk) linkSdk(context, project);
        await UpdateMelosSettingsWorkflow(context)(project);

        return context.get<Logger>();
      }

      test('edits only melos.sdkPath and leaves a current path alone',
          () async {
        const source = '''
name: example
environment:
  sdk: ^3.6.0
  flutter: '>=3.24.0'
workspace:
  - apps/mobile
melos:
  sdkPath: .fvm/versions/3.10.0 # managed
  scripts:
    check: dart analyze
other:
  sdkPath: keep
''';
        pubspec.writeAsStringSync(source);
        await runUpdate();
        expect(
          pubspec.readAsStringSync(),
          source.replaceFirst('.fvm/versions/3.10.0', '.fvm/flutter_sdk'),
        );

        pubspec.setLastModifiedSync(DateTime(2001));
        final before = pubspec.lastModifiedSync();
        final logger = await runUpdate();
        expect(pubspec.lastModifiedSync(), before);
        expect(logger.outputs, isNot(contains(contains('User response'))));
      });

      test('adds a relative path in a parent only after confirmation',
          () async {
        final child = Directory(p.join(root.path, 'apps', 'mobile'))
          ..createSync(recursive: true);
        createPubspecYaml(child);
        const source = 'name: root\nmelos:\n  useRootAsPackage: true\n';
        pubspec.writeAsStringSync(source);
        await runUpdate(from: child, confirm: false);
        expect(pubspec.readAsStringSync(), source);

        await runUpdate(from: child);
        expect(
          pubspec.readAsStringSync(),
          '$source  sdkPath: apps/mobile/.fvm/flutter_sdk\n',
        );
        expect(File(p.join(root.path, 'melos.yaml')).existsSync(), isFalse);
      });

      test('respects opt-out, custom paths, and non-Melos projects', () async {
        const source = 'name: root\nmelos: {}\n';
        pubspec.writeAsStringSync(source);
        await runUpdate(enabled: false);
        expect(pubspec.readAsStringSync(), source);
        for (final settings in [
          'dev_dependencies:\n  melos: ^7.0.0',
          'melos: false',
          'melos:\n  sdkPath: /usr/local/flutter',
          'melos:\n  sdkPath: vendor.fvm/flutter',
        ]) {
          final input = 'name: root\n$settings\n';
          pubspec.writeAsStringSync(input);
          await runUpdate();
          expect(pubspec.readAsStringSync(), input);
        }
      });

      test(
          'honors worktree boundaries and skips conflicting files without version evidence',
          () async {
        const source = 'name: root\nmelos: {}\n';
        pubspec.writeAsStringSync(source);
        final child = Directory(p.join(root.path, 'child'))..createSync();
        createPubspecYaml(child);
        File(p.join(child.path, '.git')).createSync();
        await runUpdate(from: child);
        expect(pubspec.readAsStringSync(), source);

        final legacy = File(p.join(root.path, 'melos.yaml'))
          ..writeAsStringSync('name: legacy\n');
        await runUpdate();
        expect(legacy.readAsStringSync(), 'name: legacy\n');
        expect(pubspec.readAsStringSync(), source);
      });

      Directory createMember(Directory parent) {
        final child = Directory(p.join(parent.path, 'apps', 'client'))
          ..createSync(recursive: true);
        File(p.join(child.path, 'pubspec.yaml')).writeAsStringSync(
          'name: client\nresolution: workspace\nmelos: {}\n',
        );
        return child;
      }

      test('selects the owning pubspec over member and stale standalone files',
          () async {
        final child = createMember(root);
        final member = File(p.join(child.path, 'pubspec.yaml'));
        final original = member.readAsStringSync();
        const source = 'name: root\nworkspace: [apps/client]\n'
            'dev_dependencies: {melos: ^8.0.0}\nmelos: {}\n';
        pubspec.writeAsStringSync(source);
        final legacy = File(p.join(root.path, 'melos.yaml'))
          ..writeAsStringSync('name: legacy\n');
        File(p.join(child.path, 'pubspec_overrides.yaml')).writeAsStringSync(
          'dependency_overrides: {foo: 1.2.3}\n',
        );
        await runUpdate(from: child);
        expect(pubspec.readAsStringSync(),
            contains('sdkPath: apps/client/.fvm/flutter_sdk'));
        expect(legacy.readAsStringSync(), 'name: legacy\n');
        expect(member.readAsStringSync(), original);
      });

      for (final overrides in ['member', 'root', 'both']) {
        test('skips workspace overrides at $overrides', () async {
          final child = createMember(root);
          final member = File(p.join(child.path, 'pubspec.yaml'));
          final original = member.readAsStringSync();
          const source = 'name: root\nworkspace: [apps/client]\nmelos: {}\n';
          pubspec.writeAsStringSync(source);
          if (overrides != 'member') {
            File(p.join(root.path, 'pubspec_overrides.yaml'))
                .writeAsStringSync('workspace: []\n');
          }
          if (overrides != 'root') {
            File(p.join(child.path, 'pubspec_overrides.yaml'))
                .writeAsStringSync('resolution:\n');
          }

          final logger = await runUpdate(from: child);
          expect(pubspec.readAsStringSync(), source);
          expect(member.readAsStringSync(), original);
          expect(logger.outputs, contains(contains('pubspec_overrides.yaml')));
          expect(logger.outputs, isNot(contains(contains('User response'))));
        });
      }

      for (final stale in [false, true]) {
        test('leaves excluded sibling alone (stale resolution: $stale)',
            () async {
          const source = 'name: root\nworkspace: [apps/client]\nmelos: {}\n';
          pubspec.writeAsStringSync(source);
          createMember(root);
          final resolution = stale ? 'resolution: workspace\n' : '';
          final demo = Directory(p.join(root.path, 'demo'))..createSync();
          File(p.join(demo.path, 'pubspec.yaml'))
              .writeAsStringSync('name: demo\n$resolution');
          final logger = await runUpdate(from: demo);
          expect(pubspec.readAsStringSync(), source);
          expect(logger.outputs, isNot(contains(contains('User response'))));
        });
      }

      test('checks membership through each nested workspace declaration',
          () async {
        final group = Directory(p.join(root.path, 'group'))..createSync();
        final child = createMember(group);
        final nested = File(p.join(group.path, 'pubspec.yaml'));
        const groupSpec = 'name: group\nresolution: workspace\n';
        const source = 'name: root\nworkspace: [group]\nmelos: {}\n';
        pubspec.writeAsStringSync(source);
        nested.writeAsStringSync('${groupSpec}workspace: [apps/other]\n');
        await runUpdate(from: child);
        expect(pubspec.readAsStringSync(), source);

        nested.writeAsStringSync('${groupSpec}workspace: ["apps/*"]\n');
        await runUpdate(from: child);
        expect(pubspec.readAsStringSync(),
            contains('sdkPath: group/apps/client/.fvm/flutter_sdk'));
      });

      test('a listed package without workspace resolution cannot edit the root',
          () async {
        final child = createMember(root);
        File(p.join(child.path, 'pubspec.yaml'))
            .writeAsStringSync('name: client\n');
        const source = 'name: root\nworkspace: [apps/client]\nmelos: {}\n';
        pubspec.writeAsStringSync(source);
        await runUpdate(from: child);
        expect(pubspec.readAsStringSync(), source);
      });

      test('resolves a blank Melos dependency with the local lockfile',
          () async {
        final child = createMember(root);
        const source = 'name: root\nworkspace: [apps/client]\n'
            'dev_dependencies:\n  melos:\n';
        pubspec.writeAsStringSync(source);
        final legacy = File(p.join(root.path, 'melos.yaml'))
          ..writeAsStringSync('name: legacy\n');
        File(p.join(root.path, 'pubspec.lock')).writeAsStringSync(
          'packages: {melos: {version: 8.11.1}}\n',
        );

        await runUpdate(from: child);
        expect(pubspec.readAsStringSync(),
            contains('sdkPath: apps/client/.fvm/flutter_sdk'));
        expect(legacy.readAsStringSync(), 'name: legacy\n');
      });

      test('populates a blank Melos section only after confirmation', () async {
        const source = 'name: root\ndependencies: {melos: ^7.0.0}\nmelos:\n';
        pubspec.writeAsStringSync(source);
        await runUpdate(confirm: false);
        expect(pubspec.readAsStringSync(), source);
        await runUpdate();
        expect(
            pubspec.readAsStringSync(), '$source  sdkPath: .fvm/flutter_sdk\n');
      });

      test('resolves an ambiguous constraint with the local lockfile',
          () async {
        const source =
            'name: root\ndev_dependencies: {melos: any}\nmelos: {}\n';
        pubspec.writeAsStringSync(source);
        final legacy = File(p.join(root.path, 'melos.yaml'))
          ..writeAsStringSync('name: legacy\n');
        final lock = File(p.join(root.path, 'pubspec.lock'));
        lock.writeAsStringSync('packages: {melos: {version: 7.8.2}}\n');
        await runUpdate();
        expect(
            pubspec.readAsStringSync(), contains('sdkPath: .fvm/flutter_sdk'));
        expect(legacy.readAsStringSync(), 'name: legacy\n');

        pubspec.writeAsStringSync(source);
        lock.writeAsStringSync('packages: {melos: {version: 6.3.3}}\n');
        await runUpdate();
        expect(pubspec.readAsStringSync(), source);
        expect(
            legacy.readAsStringSync(), contains('sdkPath: .fvm/flutter_sdk'));
      });

      test(
          'stops at inner workspace and creates a missing mapping only with consent',
          () async {
        const source = 'name: root\nmelos: {}\n';
        pubspec.writeAsStringSync(source);
        final inner = Directory(p.join(root.path, 'inner'))..createSync();
        final child = createMember(inner);
        File(p.join(child.path, 'pubspec.yaml')).writeAsStringSync(
          'name: client\nresolution: workspace\n',
        );
        final local = File(p.join(inner.path, 'pubspec.yaml'));
        const plain = 'name: inner\nworkspace: [apps/client]\n';
        local.writeAsStringSync(plain);
        await runUpdate(from: child);
        expect(pubspec.readAsStringSync(), source);
        expect(local.readAsStringSync(), plain);
        const modern = '${plain}dev_dependencies: {melos: ^7.0.0}\n';
        local.writeAsStringSync(modern);
        await runUpdate(from: child, confirm: false);
        expect(local.readAsStringSync(), modern);
        await runUpdate(from: child);
        expect(pubspec.readAsStringSync(), source);
        final yaml = loadYaml(local.readAsStringSync()) as YamlMap;
        expect(yaml['melos'], {'sdkPath': 'apps/client/.fvm/flutter_sdk'});
      });

      test('rejects unavailable links before prompting', () async {
        const source = 'name: root\nmelos: {}\n';
        pubspec.writeAsStringSync(source);
        for (final privileged in [false, true]) {
          final logger =
              await runUpdate(installSdk: false, privileged: privileged);
          expect(logger.outputs, isNot(contains(contains('User response'))));
          expect(pubspec.readAsStringSync(), source);
        }
      });

      test('skips the wrong SDK and a missing Dart executable', () async {
        const source = 'name: root\nmelos: {}\n';
        pubspec.writeAsStringSync(source);
        createProjectConfig(ProjectConfig(flutter: '3.10.0'), root);
        final context = TestFactory.context(generators: {
          Logger: (ctx) =>
              TestLogger(ctx)..setConfirmResponse('configure', true),
        });
        final project = Project.loadFromDirectory(root);
        linkSdk(TestFactory.context(), project);
        await UpdateMelosSettingsWorkflow(context)(project);
        expect(pubspec.readAsStringSync(), source);
        linkSdk(context, project);
        File(p.join(
                project.localFvmPath, 'flutter_sdk', 'bin', dartExecFileName))
            .deleteSync();
        await UpdateMelosSettingsWorkflow(context)(project);
        expect(pubspec.readAsStringSync(), source);
      });

      test('does not edit linked configurations', () async {
        const source = 'name: root\nmelos: {}\n';
        final target = File(p.join(tempDirs.create().path, 'target.yaml'))
          ..writeAsStringSync(source);
        Link(pubspec.path).createSync(target.path);
        await runUpdate();
        expect(target.readAsStringSync(), source);

        Link(p.join(root.path, 'melos.yaml')).createSync(target.path);
        await runUpdate();
        expect(target.readAsStringSync(), source);
      }, skip: Platform.isWindows);
    });

    test('should detect melos.yaml and skip without confirmation', () async {
      final testDir = tempDirs.create();
      // Create test project
      createPubspecYaml(testDir);
      createProjectConfig(ProjectConfig(flutter: '3.10.0'), testDir);

      // Create a melos.yaml file
      final melosFile = File(p.join(testDir.path, 'melos.yaml'));
      melosFile.writeAsStringSync('''
name: test_workspace
packages:
  - packages/**
''');

      final originalContent = melosFile.readAsStringSync();

      // Create a custom context with TestLogger that declines confirmation
      final context = TestFactory.context(
        generators: {
          Logger: (context) => TestLogger(context)
            ..setConfirmResponse('configure melos.yaml', false),
        },
      );

      final customRunner = TestCommandRunner(context);
      final project = customRunner.context.get<ProjectService>().findAncestor(
            directory: testDir,
          );
      linkSdk(customRunner.context, project);
      final workflow = UpdateMelosSettingsWorkflow(customRunner.context);

      // Run workflow
      await workflow(project);

      // Verify melos.yaml was NOT updated (user declined)
      final newContent = melosFile.readAsStringSync();
      expect(newContent, originalContent);

      // Verify we can see the detection message
      final logger = customRunner.context.get<Logger>();
      expect(
        logger.outputs.any(
          (msg) =>
              msg.contains('Detected melos.yaml without FVM configuration'),
        ),
        isTrue,
      );
    });

    test('should skip melos update if sdkPath already exists', () async {
      final testDir = tempDirs.create();
      // Create test project
      createPubspecYaml(testDir);
      createProjectConfig(ProjectConfig(flutter: '3.10.0'), testDir);

      // Create a melos.yaml with existing sdkPath
      final melosFile = File(p.join(testDir.path, 'melos.yaml'));
      melosFile.writeAsStringSync('''
name: test_workspace
packages:
  - packages/**
sdkPath: /any/existing/path
''');

      final originalContent = melosFile.readAsStringSync();

      final project = runner.context.get<ProjectService>().findAncestor(
            directory: testDir,
          );
      linkSdk(runner.context, project);
      final workflow = UpdateMelosSettingsWorkflow(runner.context);

      // Run workflow
      await workflow(project);

      // Verify melos.yaml was NOT changed
      final newContent = melosFile.readAsStringSync();
      expect(newContent, originalContent);
    });

    test('should find melos.yaml in parent directory but not update', () async {
      final testDir = tempDirs.create();
      // Create test project in a subdirectory
      final subDir = Directory(p.join(testDir.path, 'subproject'));
      subDir.createSync();

      createPubspecYaml(subDir);
      createProjectConfig(ProjectConfig(flutter: '3.10.0'), subDir);

      // Create a melos.yaml in parent directory
      final melosFile = File(p.join(testDir.path, 'melos.yaml'));
      melosFile.writeAsStringSync('''
name: test_workspace
packages:
  - subproject/**
''');

      final originalContent = melosFile.readAsStringSync();

      // Create a custom context with TestLogger that declines confirmation
      final context = TestFactory.context(
        generators: {
          Logger: (context) => TestLogger(context)
            ..setConfirmResponse('configure melos.yaml', false),
        },
      );

      final customRunner = TestCommandRunner(context);
      final project = customRunner.context.get<ProjectService>().findAncestor(
            directory: subDir,
          );
      linkSdk(customRunner.context, project);
      final workflow = UpdateMelosSettingsWorkflow(customRunner.context);

      // Run workflow
      await workflow(project);

      // Verify melos.yaml was found but NOT updated
      final newContent = melosFile.readAsStringSync();
      expect(newContent, originalContent);
    });

    test(
      'should not modify melos.yaml with existing non-FVM sdkPath',
      () async {
        final testDir = tempDirs.create();
        // Create test project
        createPubspecYaml(testDir);
        createProjectConfig(ProjectConfig(flutter: '3.10.0'), testDir);

        // Create a melos.yaml with existing non-FVM sdkPath
        final melosFile = File(p.join(testDir.path, 'melos.yaml'));
        melosFile.writeAsStringSync('''
name: test_workspace
packages:
  - packages/**
sdkPath: /usr/local/flutter
''');

        final originalContent = melosFile.readAsStringSync();

        final project = runner.context.get<ProjectService>().findAncestor(
              directory: testDir,
            );
        linkSdk(runner.context, project);
        final workflow = UpdateMelosSettingsWorkflow(runner.context);

        // Run workflow
        await workflow(project);

        // Verify sdkPath was NOT modified
        final newContent = melosFile.readAsStringSync();
        expect(newContent, originalContent);

        final yaml = loadYaml(newContent) as Map;
        expect(yaml['sdkPath'], '/usr/local/flutter');
      },
    );

    test('should calculate correct relative path for nested melos', () async {
      final testDir = tempDirs.create();

      // Create a nested structure
      final nestedDir = Directory(p.join(testDir.path, 'apps', 'mobile'));
      nestedDir.createSync(recursive: true);

      createPubspecYaml(nestedDir);
      createProjectConfig(ProjectConfig(flutter: '3.10.0'), nestedDir);

      // Create melos.yaml in the nested directory
      final melosFile = File(p.join(nestedDir.path, 'melos.yaml'));
      melosFile.writeAsStringSync('''
name: test_workspace
packages:
  - lib/**
''');

      final originalContent = melosFile.readAsStringSync();

      // Create a custom context with TestLogger that declines confirmation
      final context = TestFactory.context(
        generators: {
          Logger: (context) => TestLogger(context)
            ..setConfirmResponse('configure melos.yaml', false),
        },
      );

      final customRunner = TestCommandRunner(context);
      final project = customRunner.context.get<ProjectService>().findAncestor(
            directory: nestedDir,
          );
      linkSdk(customRunner.context, project);
      final workflow = UpdateMelosSettingsWorkflow(customRunner.context);

      // Run workflow
      await workflow(project);

      // Verify melos.yaml was NOT updated
      final newContent = melosFile.readAsStringSync();
      expect(newContent, originalContent);
    });

    test('should not update melos settings when config disables it', () async {
      final testDir = tempDirs.create();
      createPubspecYaml(testDir);
      createProjectConfig(
        ProjectConfig(flutter: '3.10.0', updateMelosSettings: false),
        testDir,
      );

      final melosFile = File(p.join(testDir.path, 'melos.yaml'));
      const source = 'name: test_workspace\npackages: [packages/**]\n';
      melosFile.writeAsStringSync(source);
      final project = runner.context.get<ProjectService>().findAncestor(
            directory: testDir,
          );
      linkSdk(runner.context, project);

      await UpdateMelosSettingsWorkflow(runner.context)(project);

      expect(melosFile.readAsStringSync(), source);
      expect(runner.context.get<Logger>().outputs,
          contains(contains('does not manage Melos settings')));
    });

    test('should handle invalid YAML in melos file', () async {
      final testDir = tempDirs.create();
      // Create test project
      createPubspecYaml(testDir);
      createProjectConfig(ProjectConfig(flutter: '3.10.0'), testDir);

      // Create a melos.yaml with invalid YAML
      final melosFile = File(p.join(testDir.path, 'melos.yaml'));
      melosFile.writeAsStringSync('''
name: test_workspace
packages:
  - packages/**
  this is invalid yaml
''');

      final originalContent = melosFile.readAsStringSync();

      final project = runner.context.get<ProjectService>().findAncestor(
            directory: testDir,
          );
      linkSdk(runner.context, project);
      final workflow = UpdateMelosSettingsWorkflow(runner.context);

      // Run workflow - should fail gracefully
      await workflow(project);

      // Verify file remains unchanged
      final newContent = melosFile.readAsStringSync();
      expect(newContent, originalContent);
    });

    test(
      'should detect existing FVM path but not update without confirmation',
      () async {
        final testDir = tempDirs.create();
        // Create test project
        createPubspecYaml(testDir);
        createProjectConfig(ProjectConfig(flutter: '3.10.0'), testDir);

        // Create a melos.yaml with old FVM path format
        final melosFile = File(p.join(testDir.path, 'melos.yaml'));
        melosFile.writeAsStringSync('''
name: test_workspace
packages:
  - packages/**
sdkPath: .fvm/versions/3.10.0
''');

        final originalContent = melosFile.readAsStringSync();

        // Create a custom context with TestLogger that declines update
        final context = TestFactory.context(
          generators: {
            Logger: (context) => TestLogger(context)
              ..setConfirmResponse('Update existing FVM path', false),
          },
        );

        final customRunner = TestCommandRunner(context);
        final project = customRunner.context.get<ProjectService>().findAncestor(
              directory: testDir,
            );
        linkSdk(customRunner.context, project);
        final workflow = UpdateMelosSettingsWorkflow(customRunner.context);

        // Run workflow
        await workflow(project);

        // Verify sdkPath was NOT updated
        final newContent = melosFile.readAsStringSync();
        expect(newContent, originalContent);
      },
    );

    test('should skip update when no pinned version', () async {
      final testDir = tempDirs.create();
      createPubspecYaml(testDir);
      createProjectConfig(ProjectConfig(), testDir);

      final melosFile = File(p.join(testDir.path, 'melos.yaml'));
      const source = 'name: test_workspace\npackages: [packages/**]\n';
      melosFile.writeAsStringSync(source);
      final project = runner.context.get<ProjectService>().findAncestor(
            directory: testDir,
          );

      await UpdateMelosSettingsWorkflow(runner.context)(project);

      expect(melosFile.readAsStringSync(), source);
      expect(runner.context.get<Logger>().outputs,
          contains(contains('no pinned Flutter version')));
    });

    group('with simulated user input', () {
      test(
        'should update melos.yaml when user confirms (simulated Yes)',
        () async {
          final testDir = tempDirs.create();
          createPubspecYaml(testDir);
          createProjectConfig(ProjectConfig(flutter: '3.10.0'), testDir);

          // Create a melos.yaml file without sdkPath
          final melosFile = File(p.join(testDir.path, 'melos.yaml'));
          melosFile.writeAsStringSync('''
name: test_workspace
packages:
  - packages/**
''');

          // Create a custom context with TestLogger
          final context = TestFactory.context(
            generators: {
              Logger: (context) => TestLogger(context)
                ..setConfirmResponse('configure melos.yaml', true),
            },
          );

          final customRunner = TestCommandRunner(context);
          final project = customRunner.context
              .get<ProjectService>()
              .findAncestor(directory: testDir);
          linkSdk(customRunner.context, project);
          final workflow = UpdateMelosSettingsWorkflow(customRunner.context);

          // Run workflow
          await workflow(project);

          // Verify melos.yaml was updated
          final melosContent = melosFile.readAsStringSync();
          final yaml = loadYaml(melosContent) as Map;

          expect(yaml['sdkPath'], isNotNull);
          expect(yaml['sdkPath'], '.fvm/flutter_sdk');

          // Verify logged messages
          final logger = customRunner.context.get<Logger>();
          expect(
            logger.outputs.any(
              (msg) =>
                  msg.contains('Detected melos.yaml without FVM configuration'),
            ),
            isTrue,
          );
          expect(
            logger.outputs.any(
              (msg) => msg.contains('Added FVM Flutter SDK path to melos.yaml'),
            ),
            isTrue,
          );
        },
      );

      test('should update existing FVM path when user confirms', () async {
        final testDir = tempDirs.create();
        createPubspecYaml(testDir);
        createProjectConfig(ProjectConfig(flutter: '3.10.0'), testDir);

        // Create a melos.yaml with old FVM path
        final melosFile = File(p.join(testDir.path, 'melos.yaml'));
        melosFile.writeAsStringSync('''
name: test_workspace
packages:
  - packages/**
sdkPath: .fvm/versions/3.10.0
''');

        // Create a custom context with TestLogger that says Yes
        final context = TestFactory.context(
          generators: {
            Logger: (context) => TestLogger(context)
              ..setConfirmResponse('Update existing FVM path', true),
          },
        );

        final customRunner = TestCommandRunner(context);
        final project = customRunner.context.get<ProjectService>().findAncestor(
              directory: testDir,
            );
        linkSdk(customRunner.context, project);
        final workflow = UpdateMelosSettingsWorkflow(customRunner.context);

        // Run workflow
        await workflow(project);

        // Verify melos.yaml was updated
        final melosContent = melosFile.readAsStringSync();
        final yaml = loadYaml(melosContent) as Map;

        expect(yaml['sdkPath'], '.fvm/flutter_sdk');

        // Verify logged messages
        final logger = customRunner.context.get<Logger>();
        expect(
          logger.outputs.any(
            (msg) => msg.contains('Updated FVM Flutter SDK path in melos.yaml'),
          ),
          isTrue,
        );
      });

      test('should verify all output is captured in logger', () async {
        final testDir = tempDirs.create();
        createPubspecYaml(testDir);
        createProjectConfig(ProjectConfig(flutter: '3.10.0'), testDir);

        // Create a melos.yaml
        final melosFile = File(p.join(testDir.path, 'melos.yaml'));
        melosFile.writeAsStringSync('''
name: test_workspace
packages:
  - packages/**
''');

        // Create a custom context with TestLogger that declines confirmation
        final context = TestFactory.context(
          generators: {
            Logger: (context) => TestLogger(context)
              ..setConfirmResponse('configure melos.yaml', false),
          },
        );

        final customRunner = TestCommandRunner(context);
        final project = customRunner.context.get<ProjectService>().findAncestor(
              directory: testDir,
            );
        linkSdk(customRunner.context, project);
        final workflow = UpdateMelosSettingsWorkflow(customRunner.context);
        final logger = customRunner.context.get<Logger>();

        // Clear previous outputs
        logger.outputs.clear();

        await workflow(project);

        // Verify that we can see all the logged outputs
        expect(logger.outputs.length, greaterThan(0));
        expect(
          logger.outputs.any((msg) => msg.contains('Detected melos.yaml')),
          isTrue,
          reason: 'Should capture detection message',
        );
        expect(
          logger.outputs.any((msg) => msg.contains('User declined')),
          isTrue,
          reason: 'Should log when user declines',
        );
      });
    });
  });
}
