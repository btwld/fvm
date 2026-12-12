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
    if (context.privilegedAccess) {
      final next = project.copyWith(
        config: ProjectConfig(flutter: version.nameWithAlias),
      );
      _checkType(
          project.localVersionsCachePath, FileSystemEntityType.directory);
      _checkVersionLink(next);
      final sdk = Link(p.join(project.localFvmPath, flutterSdkLink));
      _checkType(sdk.path, FileSystemEntityType.link);
      for (final link in [sdk, Link(next.localVersionSymlinkPath)]) {
        links[link.path] = link.existsSync() ? link.targetSync() : null;
      }
    }
    return (files: files, links: links);
  }

  /// Restore each destination independently so a permission failure on one
  /// cannot prevent recovery of the others. Keep the original exception.
  void _restore(_References snapshot) {
    snapshot.files.forEach((file, bytes) {
      try {
        _checkType(file.path, FileSystemEntityType.file);
        if (bytes != null) {
          file.writeAsBytesSync(bytes);
        } else if (file.existsSync()) {
          file.deleteSync();
        }
      } on Exception catch (error) {
        logger.warn('Could not restore ${file.path}: $error');
      }
    });
    snapshot.links.forEach((path, target) {
      final link = Link(path);
      try {
        _checkType(link.path, FileSystemEntityType.link);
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
      final flutterSdkVersion = version.flutterSdkVersion?.trim();
      final versionFileContents =
          (flutterSdkVersion == null || flutterSdkVersion.isEmpty)
              ? version.nameWithAlias
              : flutterSdkVersion;

      sdkVersionFile.file.write(versionFileContents);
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

      final snapshot = _preflight(project, version);
      final Project updatedProject;
      try {
        updatedProject = get<ProjectService>().update(
          project,
          flavors: {if (flavor != null) flavor: version.nameWithAlias},
          flutterSdkVersion: version.nameWithAlias,
        );
        _updateLocalSdkReference(updatedProject, version);
        _updateCurrentSdkReference(updatedProject, version);
      } on FileSystemException {
        _restore(snapshot);
        rethrow;
      }
      _removeOldLink(project, updatedProject,
          snapshot.links[p.join(project.localFvmPath, flutterSdkLink)]);

      return updatedProject;
    } on Exception catch (e, stackTrace) {
      Error.throwWithStackTrace(
        AppDetailedException('Error updating project references', e.toString()),
        stackTrace,
      );
    }
  }
}
