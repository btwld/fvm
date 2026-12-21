import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';
import 'package:yaml_edit/yaml_edit.dart';

import '../models/project_model.dart';
import '../utils/constants.dart';
import '../utils/convert_posix_path.dart';
import 'workflow.dart';

/// Configures the SDK path in melos.yaml or the melos section of pubspec.yaml.
class UpdateMelosSettingsWorkflow extends Workflow {
  const UpdateMelosSettingsWorkflow(super.context);

  /// Stop at the nearest configuration, even if the update is declined.
  void _findAndUpdateSettings(Project project) {
    var directory = Directory(project.path);
    while (true) {
      // Preserve the existing behavior for projects with a standalone file.
      for (final name in ['melos.yaml', 'pubspec.yaml']) {
        final file = File(p.join(directory.path, name));
        final type = FileSystemEntity.typeSync(file.path, followLinks: false);
        if (type == FileSystemEntityType.notFound) continue;
        if (type != FileSystemEntityType.file) {
          logger.debug('Skipping non-regular file: ${file.path}');

          return;
        }

        try {
          final editor = YamlEditor(file.readAsStringSync());
          final root = editor.parseAt([]);
          if (root is! YamlMap) return;
          final inPubspec = name == 'pubspec.yaml';
          if (inPubspec && !root.containsKey('melos')) continue;
          final settings = inPubspec ? root['melos'] : root;
          if (settings is! YamlMap) return;

          _updateSdkPath(project, file, editor, settings['sdkPath']);
        } on YamlException catch (e) {
          logger.err(
            'Error parsing $name: ${e.message}\n'
            'Please ensure your $name is valid YAML format.',
          );
        } catch (e) {
          logger.err('Failed to update $name: $e');
        }

        return;
      }

      // A worktree has a .git file instead of a directory.
      final git = p.join(directory.path, '.git');
      if (FileSystemEntity.typeSync(git, followLinks: false) !=
              FileSystemEntityType.notFound ||
          directory.parent.path == directory.path) {
        return;
      }
      directory = directory.parent;
    }
  }

  void _updateSdkPath(
    Project project,
    File file,
    YamlEditor editor,
    Object? currentSdkPath,
  ) {
    final inPubspec = p.basename(file.path) == 'pubspec.yaml';
    final name = inPubspec ? 'pubspec.yaml (melos)' : 'melos.yaml';
    final expectedSdkPath = convertToPosixPath(
      p.relative(
        p.join(project.localFvmPath, 'flutter_sdk'),
        from: file.parent.path,
      ),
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
    if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
            FileSystemEntityType.file ||
        file.readAsStringSync() != editor.toString()) {
      logger.warn('Skipped $name because it changed during confirmation.');

      return;
    }
    editor.update([if (inPubspec) 'melos', 'sdkPath'], expectedSdkPath);
    file.writeAsStringSync(editor.toString());
    if (add) {
      logger.success('Added FVM Flutter SDK path to $name');
    } else {
      logger.info('Updated FVM Flutter SDK path in $name');
    }
  }

  FutureOr<void> call(Project project) {
    if (project.config?.updateMelosSettings == false) {
      logger.debug(
        '$kPackageName does not manage Melos settings for this project.',
      );

      return null;
    }

    if (project.pinnedVersion == null) {
      logger.debug(
        'Skipping Melos settings update - no pinned Flutter version.',
      );

      return null;
    }

    _findAndUpdateSettings(project);
  }
}
