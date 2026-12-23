import 'dart:io';

import '../models/cache_flutter_version_model.dart';
import '../services/cache_service.dart';
import '../services/flutter_service.dart';
import '../services/process_service.dart';
import '../services/project_service.dart';
import '../utils/constants.dart';
import 'ensure_cache.workflow.dart';
import 'validate_flutter_version.workflow.dart';
import 'workflow.dart';

/// Runs a command with the project or global Flutter SDK configuration.
///
/// Healthy SDK execution does not maintain the shared git cache. This keeps
/// `fvm flutter`, `fvm dart`, and `fvm exec` off the cache-validation hot path;
/// cache misses still prepare the shared cache before installing the SDK.
class RunConfiguredFlutterWorkflow extends Workflow {
  const RunConfiguredFlutterWorkflow(super.context);

  Future<ProcessResult> call(String cmd, {required List<String> args}) async {
    // Try to select a version: project version has priority, then global.

    CacheFlutterVersion? selectedVersion;
    final projectVersion = get<ProjectService>().findVersion();

    if (projectVersion != null) {
      final version = get<ValidateFlutterVersionWorkflow>().call(
        projectVersion,
      );
      selectedVersion = await get<EnsureCacheWorkflow>().call(
        version,
        maintainGitCacheOnHit: false,
      );
      logger.debug(
        '$kPackageName: Running Flutter from version "$projectVersion"',
      );
    } else {
      final globalVersion = get<CacheService>().getGlobal();
      if (globalVersion != null) {
        selectedVersion = await get<EnsureCacheWorkflow>().call(
          globalVersion,
          maintainGitCacheOnHit: false,
        );
        logger.debug(
          '$kPackageName: Running Flutter from global version "${globalVersion.flutterSdkVersion}"',
        );
      }
    }

    // Execute using the selected version if available.
    if (selectedVersion != null) {
      return get<FlutterService>().run(
        cmd,
        args,
        selectedVersion,
        isProjectCommand: true,
      );
    }

    // Fallback: run using the system's PATH.
    logger.debug('$kPackageName: Running Flutter version configured in PATH.');
    logger.debug('');

    return get<ProcessService>().run(
      cmd,
      args: args,
      echoOutput: true,
      throwOnError: false,
      isProjectCommand: true,
    );
  }
}
