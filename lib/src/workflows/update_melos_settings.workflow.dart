import 'dart:io';

import 'package:io/io.dart' show isExecutable;
import 'package:path/path.dart' as p;
import 'package:pub_semver/pub_semver.dart';
import 'package:yaml/yaml.dart';
import 'package:yaml_edit/yaml_edit.dart';

import '../models/flutter_version_model.dart';
import '../models/project_model.dart';
import '../services/cache_service.dart';
import '../utils/constants.dart';
import '../utils/convert_posix_path.dart';
import 'update_project_references.workflow.dart';
import 'workflow.dart';

/// Configures the SDK path in melos.yaml or the melos section of pubspec.yaml.
class UpdateMelosSettingsWorkflow extends Workflow {
  const UpdateMelosSettingsWorkflow(super.context);

  VersionConstraint? _melosConstraint(YamlMap? pubspec) {
    for (final section in ['dev_dependencies', 'dependencies']) {
      if (pubspec?[section] case {'melos': final value}) {
        return value is String
            ? VersionConstraint.parse(value)
            : VersionConstraint.any;
      }
    }
    return null;
  }

  /// Resolve the Melos generation locally, without invoking pub or Melos.
  bool? _usesPubspec(Directory root, VersionConstraint constraint) {
    final lock = File(p.join(root.path, 'pubspec.lock'));
    if (FileSystemEntity.typeSync(lock.path, followLinks: false) ==
        FileSystemEntityType.file) {
      final packages = loadYaml(lock.readAsStringSync())?['packages'];
      if (packages?['melos']?['version'] case final String value) {
        final version = Version.parse(value);
        if (!constraint.allows(version)) return null;

        return version.major >= 7;
      }
    }

    final modern = VersionRange(min: Version(7, 0, 0), includeMin: true);
    if (modern.allowsAll(constraint)) return true;
    if (!modern.allowsAny(constraint)) return false;

    return null;
  }

  // Only accept literal paths and whole-segment wildcards. More complex
  // globs cannot establish ownership safely without resolving the workspace.
  bool _includesMember(YamlList entries, Directory root, Directory member) {
    final path = p.split(p.relative(member.path, from: root.path));
    return entries.any((entry) {
      if (entry is! String || p.posix.isAbsolute(entry)) return false;
      final pattern = p.posix.split(entry);
      if (pattern.length != path.length) return false;
      for (var i = 0; i < path.length; i++) {
        if (pattern[i] == '*' && !path[i].startsWith('.')) continue;
        if (pattern[i] != path[i]) return false;
      }
      return true;
    });
  }

  bool _overridesWorkspace(Directory directory) {
    final file = File(p.join(directory.path, 'pubspec_overrides.yaml'));
    final type = FileSystemEntity.typeSync(file.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return false;
    if (type != FileSystemEntityType.file) return true;

    final overrides = loadYaml(file.readAsStringSync());
    return overrides != null &&
        (overrides is! YamlMap ||
            overrides.containsKey('workspace') ||
            overrides.containsKey('resolution'));
  }

  /// Workspace members inherit the root installation, even if they contain
  /// their own melos block. Never cross an independent workspace or Git root.
  ({File file, YamlEditor editor})? _findSettings(Project project) {
    var directory = Directory(project.path);
    Directory? member;
    while (true) {
      final pubspec = File(p.join(directory.path, 'pubspec.yaml'));
      final legacy = File(p.join(directory.path, 'melos.yaml'));
      final type = FileSystemEntity.typeSync(pubspec.path, followLinks: false);
      if (type != FileSystemEntityType.file &&
          type != FileSystemEntityType.notFound) {
        return null;
      }

      final editor = type == FileSystemEntityType.file
          ? YamlEditor(pubspec.readAsStringSync())
          : null;
      final yaml = editor?.parseAt([]) as YamlMap?;
      if (yaml != null && _overridesWorkspace(directory)) {
        logger.warn('Skipping Melos settings because pubspec_overrides.yaml '
            'in ${directory.path} may change workspace membership.');
        return null;
      }
      final entries = yaml?['workspace'];
      final workspace = entries is YamlList;
      if (yaml?.containsKey('workspace') == true && !workspace) return null;
      // Both ends must agree at each level of a nested workspace. A stale
      // resolution flag alone does not authorize a change to an ancestor.
      if (directory.path != project.path && yaml != null) {
        if (workspace) {
          if (member == null || !_includesMember(entries, directory, member)) {
            return null;
          }
        } else if (member != null || yaml['resolution'] == 'workspace') {
          return null;
        }
      }
      if (yaml?['resolution'] == 'workspace') {
        member = directory;
      } else if (member == null || workspace) {
        final hasConfig = yaml?.containsKey('melos') == true;
        final constraint = _melosConstraint(yaml);
        final legacyType =
            FileSystemEntity.typeSync(legacy.path, followLinks: false);
        final hasLegacy = legacyType != FileSystemEntityType.notFound;
        if (hasConfig || constraint != null || hasLegacy) {
          final modern = switch (constraint) {
            null when hasConfig && !hasLegacy => true,
            null when !hasConfig && !workspace => false,
            null => null,
            _ => _usesPubspec(directory, constraint),
          };
          if (modern == null) {
            logger.warn('Cannot determine which Melos configuration to use in '
                '${directory.path}. Leaving pubspec.yaml and melos.yaml unchanged.');
          } else if (modern && (hasConfig || workspace)) {
            return (file: pubspec, editor: editor!);
          } else if (!modern && legacyType == FileSystemEntityType.file) {
            return (
              file: legacy,
              editor: YamlEditor(legacy.readAsStringSync())
            );
          }

          return null;
        }
        if (workspace) return null;
      }

      final git = p.join(directory.path, '.git');
      if (FileSystemEntity.typeSync(git, followLinks: false) !=
              FileSystemEntityType.notFound ||
          directory.parent.path == directory.path) {
        return null;
      }
      directory = directory.parent;
    }
  }

  Future<bool> _usableSdk(FlutterVersion version, String path) async {
    if (!context.privilegedAccess || !Link(path).existsSync()) return false;
    final pinned = get<CacheService>().getVersionCacheDir(version);
    if (!pinned.existsSync() ||
        !Directory(path).existsSync() ||
        !p.equals(Directory(path).resolveSymbolicLinksSync(),
            pinned.resolveSymbolicLinksSync())) {
      return false;
    }
    for (final tool in [dartExecFileName, flutterExecFileName]) {
      final executable = File(p.join(path, 'bin', tool));
      if (!executable.existsSync() || !await isExecutable(executable.path)) {
        return false;
      }
    }

    return true;
  }

  Future<void> _updateSdkPath(
    Project project,
    FlutterVersion version,
    File file,
    YamlEditor editor,
  ) async {
    final inPubspec = p.basename(file.path) == 'pubspec.yaml';
    final root = editor.parseAt([]);
    if (root is! YamlMap) return;
    final settings = inPubspec ? root['melos'] : root;
    if (settings != null && settings is! YamlMap) return;
    final currentSdkPath = settings?['sdkPath'];
    final sdkLink = p.join(
        project.localFvmPath, UpdateProjectReferencesWorkflow.flutterSdkLink);
    final name = inPubspec ? 'pubspec.yaml (melos)' : 'melos.yaml';
    final expectedSdkPath = convertToPosixPath(
      p.relative(sdkLink, from: file.parent.path),
    );

    if (currentSdkPath == expectedSdkPath) {
      logger.debug('Flutter SDK path in $name is already configured correctly');

      return;
    }
    if (currentSdkPath != null &&
        (currentSdkPath is! String ||
            !p.posix
                .split(convertToPosixPath(currentSdkPath))
                .contains('.fvm'))) {
      logger.warn(
        '$name uses custom Flutter SDK at $currentSdkPath.\n'
        'To use FVM-managed Flutter, update $name with:\n'
        '  sdkPath: $expectedSdkPath',
      );

      return;
    }

    if (!await _usableSdk(version, sdkLink)) {
      logger.warn(
          'Skipping $name because $sdkLink is unavailable or does not match the selected SDK.');
      return;
    }
    if (inPubspec || file.parent.path != project.path) {
      logger.info('Changing ${file.path} affects the entire Melos workspace.');
    }
    final add = currentSdkPath == null;
    if (add) logger.info('Detected $name without FVM configuration.');
    final confirm = logger.confirm(
      add
          ? 'Would you like to configure $name to use FVM-managed Flutter SDK?'
          : 'Update existing FVM path in $name from "$currentSdkPath" to "$expectedSdkPath"?',
      defaultValue: false,
    );
    if (!confirm) {
      logger.debug('User declined to configure $name for FVM.');

      return;
    }

    // A user or editor may have changed the file while we waited for input.
    if (!await _usableSdk(version, sdkLink) ||
        FileSystemEntity.typeSync(file.path, followLinks: false) !=
            FileSystemEntityType.file ||
        file.readAsStringSync() != editor.toString()) {
      logger.warn('Skipped $name because it changed during confirmation.');

      return;
    }
    if (settings == null) {
      editor.update(['melos'], {'sdkPath': expectedSdkPath});
    } else {
      editor.update([if (inPubspec) 'melos', 'sdkPath'], expectedSdkPath);
    }
    file.writeAsStringSync(editor.toString());
    if (add) {
      logger.success('Added FVM Flutter SDK path to $name');
    } else {
      logger.info('Updated FVM Flutter SDK path in $name');
    }
  }

  Future<void> call(Project project) async {
    if (project.config?.updateMelosSettings == false) {
      logger.debug(
        '$kPackageName does not manage Melos settings for this project.',
      );

      return;
    }

    final version = project.pinnedVersion;
    if (version == null) {
      logger.debug(
        'Skipping Melos settings update - no pinned Flutter version.',
      );

      return;
    }

    try {
      final settings = _findSettings(project);
      if (settings == null) return;
      await _updateSdkPath(project, version, settings.file, settings.editor);
    } on YamlException catch (e) {
      logger.err('Error parsing Melos configuration: ${e.message}');
    } catch (e) {
      logger.err('Failed to update Melos configuration: $e');
    }
  }
}
