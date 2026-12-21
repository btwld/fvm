import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../models/project_model.dart';
import '../utils/constants.dart';
import '../utils/convert_posix_path.dart';
import '../utils/helpers.dart';
import '../utils/vscode_settings.dart';
import 'workflow.dart';

/// Manages VS Code settings for Flutter projects using FVM.
///
/// Configures VS Code settings in both folder settings (.vscode/settings.json)
/// and workspace settings (.code-workspace) to work with the FVM-managed Flutter SDK.
class UpdateVsCodeSettingsWorkflow extends Workflow {
  /// The typical extension for VS Code workspace files
  static const String kWorkspaceFileExt = '.code-workspace';

  /// Creates a new [UpdateVsCodeSettingsWorkflow] with the provided context.
  const UpdateVsCodeSettingsWorkflow(super.context);

  /// Gets the relative path from the working directory for display purposes.
  String _getRelativePath(String filePath) {
    return p.relative(filePath, from: context.workingDirectory);
  }

  /// Handles JSON parsing errors with consistent error messaging.
  void _handleJsonParseError(
    String filePath,
    FormatException e,
    String fileType,
  ) {
    final relativePath = _getRelativePath(filePath);
    logger.err(
      'Error parsing $fileType at $relativePath: ${e.message}\n'
      'Please use a tool like https://jsonlint.com to validate and fix it',
    );
  }

  /// Validates that the Flutter SDK path exists and warns if not.
  void _validateSdkPath(Project project, String context) {
    if (project.pinnedVersion != null &&
        !Directory(project.localVersionSymlinkPath).existsSync()) {
      logger.warn(
        'Flutter SDK not found at ${project.localVersionSymlinkPath}, but updating $context anyway.',
      );
    }
  }

  /// Resolves the Flutter SDK path for VSCode settings.
  /// Returns relative path if privileged access, absolute path otherwise.
  /// Always converts to POSIX format for JSON compatibility on Windows.
  String _resolveSdkPath(Project project, {String? relativeTo}) {
    String sdkPath;

    if (context.privilegedAccess) {
      sdkPath = p.relative(
        project.localVersionSymlinkPath,
        from: relativeTo ?? project.path,
      );
    } else {
      sdkPath = project.localVersionSymlinkPath;
    }

    // Always convert to POSIX format for JSON compatibility
    // This prevents double-escaping of Windows backslashes in JSON output
    return convertToPosixPath(sdkPath);
  }

  /// Finds a VS Code workspace file in the project directory.
  ///
  /// Returns the most relevant workspace file or null if none is found.
  /// Prioritizes files containing the project name if available.
  File? _findWorkspaceFile(Project project) {
    try {
      final dirContents = Directory(project.path).listSync(followLinks: false);
      final workspaceFiles = <File>[];

      // Collect all workspace files
      for (final entity in dirContents) {
        if (entity is File && entity.path.endsWith(kWorkspaceFileExt)) {
          workspaceFiles.add(entity);
        }
      }

      if (workspaceFiles.isEmpty) {
        return null;
      }

      // Log all found workspace files
      if (workspaceFiles.length > 1) {
        logger.debug('Found ${workspaceFiles.length} workspace files');
      } else {
        logger.debug(
          'Found workspace file: ${p.basename(workspaceFiles.first.path)}',
        );
      }

      // Prefer workspace files that might be related to the project
      final projectName = p.basename(project.path).toLowerCase();
      for (final file in workspaceFiles) {
        final fileName = p.basenameWithoutExtension(file.path).toLowerCase();
        if (fileName.contains(projectName) || projectName.contains(fileName)) {
          logger.debug('Selected workspace file: ${p.basename(file.path)}');

          return file;
        }
      }

      // Fall back to the first workspace file
      return workspaceFiles.first;
    } catch (e) {
      logger.debug('Error searching for workspace file: $e');

      return null;
    }
  }

  void _updateFolderSettings(Project project) {
    final directory = p.join(project.path, '.vscode');
    final type = FileSystemEntity.typeSync(directory, followLinks: false);
    if (type != FileSystemEntityType.directory &&
        !(type == FileSystemEntityType.notFound && isVsCode())) {
      logger.debug('Skipping $kVsCode folder settings update.');

      return;
    }

    _updateSettings(project, File(p.join(directory, 'settings.json')));
  }

  void _updateSettings(Project project, File file, {bool workspace = false}) {
    final label = workspace ? 'workspace file' : '$kVsCode settings';
    final relativePath = _getRelativePath(file.path);
    try {
      final type = FileSystemEntity.typeSync(file.path, followLinks: false);
      final create = !workspace && type == FileSystemEntityType.notFound;
      if (!create && type != FileSystemEntityType.file) {
        logger.debug('Skipping non-regular file: $relativePath');

        return;
      }
      if (project.pinnedVersion == null && !create) return;

      _validateSdkPath(project, label);
      final bytes = create ? <int>[] : file.readAsBytesSync();
      final contents = utf8.decode(bytes);
      final updated = project.pinnedVersion == null
          ? '{}'
          : updateVsCodeSdkPath(
              contents,
              _resolveSdkPath(project,
                  relativeTo: workspace ? file.parent.path : null),
              workspace: workspace,
            );
      if (updated == contents) return;

      // utf8.decode strips the byte order mark. Restore it when present.
      final hasBom = bytes.length >= 3 &&
          bytes[0] == 0xef &&
          bytes[1] == 0xbb &&
          bytes[2] == 0xbf;
      if (create) file.createSync(recursive: true, exclusive: true);
      file.writeAsStringSync(hasBom ? '\uFEFF$updated' : updated);
      if (project.pinnedVersion != null) {
        logger.success(workspace
            ? 'Updated Flutter SDK path in workspace file: $relativePath'
            : 'Updated $kVsCode folder Flutter SDK path setting.');
      }
    } on FormatException catch (e) {
      _handleJsonParseError(file.path, e, label);
    } catch (e) {
      logger.err('Failed to update $label at $relativePath: $e');
    }
  }

  /// Updates VS Code configuration for the project.
  ///
  /// Configures the "dart.flutterSdkPath" setting to point to the FVM-managed
  /// Flutter SDK in both folder settings and workspace settings if applicable.
  ///
  /// If [updateVscodeSettings] is disabled in the project config, this operation is skipped.
  ///
  /// Returns void, but logs success or error messages.
  FutureOr<void> call(Project project) {
    // Check if VS Code settings management is enabled for this project
    final updateVscodeSettings = project.config?.updateVscodeSettings ?? true;

    if (project.pinnedVersion == null) {
      logger.warn(
        '$kPackageName: Project is not using a pinned Flutter version.',
      );
      // Continue execution but skip setting dart.flutterSdkPath
    }

    // An explicit opt-out is intentional configuration, so skip silently.
    if (!updateVscodeSettings) {
      logger.debug(
        '$kPackageName does not manage $kVsCode settings for this project '
        '("updateVscodeSettings": false in $kFvmConfigFileName).',
      );

      return null;
    }

    // Update project folder settings
    _updateFolderSettings(project);

    // Find and update workspace files if they exist
    final workspace = _findWorkspaceFile(project);
    if (workspace != null) _updateSettings(project, workspace, workspace: true);

    return null;
  }
}
