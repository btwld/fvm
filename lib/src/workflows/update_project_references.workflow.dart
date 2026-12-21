import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../models/cache_flutter_version_model.dart';
import '../models/config_model.dart';
import '../models/project_model.dart';
import '../services/project_service.dart';
import '../utils/exceptions.dart';
import '../utils/extensions.dart';
import 'check_project_constraints.workflow.dart';
import 'workflow.dart';

typedef _References = ({
  Map<File, List<int>?> files,
  Map<String, String?> links,
});

class UpdateProjectReferencesWorkflow extends Workflow {
  // Constants
  static const String versionFile = 'version';
  static const String releaseFile = 'release';
  static const String flutterSdkLink = 'flutter_sdk';

  const UpdateProjectReferencesWorkflow(super.context);

  void _withFsError(String message, void Function() action) {
    try {
      action();
    } on Exception catch (e) {
      logger.err(message);
      logger.debug('$e');
      rethrow;
    }
  }

  void _checkType(String path, FileSystemEntityType expected) {
    final type = FileSystemEntity.typeSync(path, followLinks: false);
    if (type != FileSystemEntityType.notFound && type != expected) {
      throw AppException('Expected a $expected at $path, found a $type.');
    }
  }

  /// Allow replacing the link itself, but never traverse a linked fork directory.
  void _checkVersionLink(Project project) {
    final root = project.localVersionsCachePath;
    final path = project.localVersionSymlinkPath;
    final name = p.split(project.pinnedVersion!.nameWithAlias);
    if (!p.isWithin(root, path) || name.contains('..') || name.contains('.')) {
      throw AppException('Expected an SDK link inside $root: $path');
    }
    final parts = p.split(p.relative(path, from: root));
    var parent = root;
    for (final part in parts.take(parts.length - 1)) {
      parent = p.join(parent, part);
      _checkType(parent, FileSystemEntityType.directory);
    }
    _checkType(path, FileSystemEntityType.link);
  }

  /// Check the destinations and save the four small FVM files before the
  /// first write. A symlink can still fail later, e.g. due to permissions.
  _References _preflight(Project project, CacheFlutterVersion version) {
    _checkType(project.localFvmPath, FileSystemEntityType.directory);
    final files = <File, List<int>?>{};
    for (final path in [
      project.configPath,
      project.legacyConfigPath,
      p.join(project.localFvmPath, versionFile),
      p.join(project.localFvmPath, releaseFile),
    ]) {
      _checkType(path, FileSystemEntityType.file);
      final file = File(path);
      files[file] = file.existsSync() ? file.readAsBytesSync() : null;
    }
    final links = <String, String?>{};
    final sdk = Link(p.join(project.localFvmPath, flutterSdkLink));
    _checkType(sdk.path, FileSystemEntityType.link);
    links[sdk.path] = sdk.existsSync() ? sdk.targetSync() : null;
    if (context.privilegedAccess) {
      final next = project.copyWith(
        config: ProjectConfig(flutter: version.nameWithAlias),
      );
      _checkType(
          project.localVersionsCachePath, FileSystemEntityType.directory);
      _checkVersionLink(next);
      final link = Link(next.localVersionSymlinkPath);
      links[link.path] = link.existsSync() ? link.targetSync() : null;
    }
    return (files: files, links: links);
  }

  /// Restore each destination independently so a permission failure on one
  /// cannot prevent recovery of the others. Keep the original exception.
  void _restore(_References snapshot, Project project,
      Map<String, String> intended, String sdkPath) {
    try {
      _checkType(project.localFvmPath, FileSystemEntityType.directory);
    } on AppException catch (error) {
      logger.warn('Cannot restore project references: $error');
      return;
    }
    snapshot.files.forEach((file, bytes) {
      try {
        _checkType(file.path, FileSystemEntityType.file);
        // An editor may have saved a newer version while the switch failed.
        // Only undo bytes this invocation intended to write.
        if (!file.existsSync() ||
            file.readAsStringSync() != intended[file.path]) {
          return;
        }
        if (bytes != null) {
          file.writeAsBytesSync(bytes);
        } else {
          file.deleteSync();
        }
      } on Exception catch (error) {
        logger.warn('Could not restore ${file.path}: $error');
      }
    });
    snapshot.links.forEach((path, target) {
      final link = Link(path);
      try {
        if (p.isWithin(project.localVersionsCachePath, path)) {
          _checkType(
              project.localVersionsCachePath, FileSystemEntityType.directory);
          _checkVersionLink(project);
        }
        _checkType(link.path, FileSystemEntityType.link);
        if (link.existsSync() && link.targetSync() != sdkPath) return;
        if (target != null) {
          link.createLink(target);
        } else if (link.existsSync()) {
          link.deleteSync();
        }
      } on Exception catch (error) {
        logger.warn('Could not restore ${link.path}: $error');
      }
    });
  }

  /// Only retire the previous pin if both project links pointed to the same SDK.
  void _removeOldLink(Project previous, Project current, String? oldTarget) {
    // Identical relative links in different directories resolve differently.
    if (oldTarget == null || !p.isAbsolute(oldTarget)) return;
    try {
      if (previous.pinnedVersion == null) return;
      final link = Link(previous.localVersionSymlinkPath);
      if (p.equals(link.path, current.localVersionSymlinkPath)) return;
      _checkVersionLink(previous);
      if (link.existsSync() && link.targetSync() == oldTarget) {
        link.deleteSync();
      }
    } on Exception catch (e) {
      logger.debug('Leaving previous SDK link in place: $e');
    }
  }

  String _versionContents(CacheFlutterVersion version) {
    final value = version.flutterSdkVersion?.trim();
    return value == null || value.isEmpty ? version.nameWithAlias : value;
  }

  void _updateLocalSdkReference(Project project, CacheFlutterVersion version) {
    _withFsError('Failed to create local FVM path', () {
      // Only create the directory if it doesn't exist
      if (!project.localFvmPath.dir.existsSync()) {
        project.localFvmPath.dir.createSync(recursive: true);
      }
    });

    final sdkVersionFile = p.join(project.localFvmPath, versionFile);
    final sdkReleaseFile = p.join(project.localFvmPath, releaseFile);

    _withFsError('Failed to write to version file', () {
      sdkVersionFile.file.write(_versionContents(version));
    });

    _withFsError('Failed to write to release file', () {
      sdkReleaseFile.file.write(version.name);
    });

    if (!context.privilegedAccess) {
      logger.debug('Skipping symlink creation: no privileged access');

      return;
    }

    _withFsError('Failed to create version symlink', () {
      project.localVersionSymlinkPath.link.createLink(version.directory);
    });
  }

  /// Updates the `flutter_sdk` link to ensure it always points to the pinned SDK version.
  ///
  /// This is required for Android Studio to work with different Flutter SDK versions.
  ///
  /// Throws an [AppException] if the project doesn't have a pinned Flutter SDK version.
  void _updateCurrentSdkReference(
    Project project,
    CacheFlutterVersion version,
  ) {
    final currentSdkLink = p.join(project.localFvmPath, flutterSdkLink);

    if (!context.privilegedAccess) {
      if (currentSdkLink.link.existsSync()) {
        currentSdkLink.link.deleteSync();
      }
      logger.debug('Skipping symlink creation: no privileged access');

      return;
    }

    _withFsError('Failed to create flutter_sdk symlink', () {
      currentSdkLink.link.createLink(version.directory);
    });
  }

  /// Updates all SDK references in the project
  FutureOr<Project> call(
    Project project,
    CacheFlutterVersion version, {
    String? flavor,
    bool force = false,
  }) async {
    try {
      await get<CheckProjectConstraintsWorkflow>().call(
        project,
        version,
        force: force,
      );

      logger
        ..debug()
        ..debug('Updating project config')
        ..debug('Project name: ${project.name}')
        ..debug('Project path: ${project.path}')
        ..debug('Flutter version: ${version.nameWithAlias}')
        ..debug('');

      // Lock the complete synchronous write/rollback section. Keep the
      // lock file so other processes always contend on the same inode.
      _checkType(project.localFvmPath, FileSystemEntityType.directory);
      final lock = File(p.join(project.localFvmPath, '.switch.lock'));
      _checkType(lock.path, FileSystemEntityType.file);
      lock.parent.createSync(recursive: true);
      final handle = lock.openSync(mode: FileMode.append);
      try {
        handle.lockSync(FileLock.exclusive);
        final snapshot = _preflight(project, version);
        if (ProjectConfig.loadFromDirectory(Directory(project.path)) !=
            project.config) {
          throw const AppException(
              'Project config changed during SDK selection. Retry with the current config.');
        }
        final flavors = {if (flavor != null) flavor: version.nameWithAlias};
        final planned = ProjectService.updatedConfig(project,
            flavors: flavors, flutterSdkVersion: version.nameWithAlias);
        final Project updatedProject;
        try {
          updatedProject = get<ProjectService>().update(
            project,
            flavors: flavors,
            flutterSdkVersion: version.nameWithAlias,
          );
          _updateLocalSdkReference(updatedProject, version);
          _updateCurrentSdkReference(updatedProject, version);
        } on FileSystemException {
          _restore(
              snapshot,
              project.copyWith(config: planned),
              {
                project.configPath: planned.toJson(),
                project.legacyConfigPath: planned.toLegacyJson(),
                p.join(project.localFvmPath, versionFile):
                    _versionContents(version),
                p.join(project.localFvmPath, releaseFile): version.name,
              },
              version.directory);
          rethrow;
        }
        if (context.privilegedAccess) {
          _removeOldLink(project, updatedProject,
              snapshot.links[p.join(project.localFvmPath, flutterSdkLink)]);
        }

        return updatedProject;
      } finally {
        handle.closeSync();
      }
    } on Exception catch (e, stackTrace) {
      Error.throwWithStackTrace(
        AppDetailedException('Error updating project references', e.toString()),
        stackTrace,
      );
    }
  }
}
