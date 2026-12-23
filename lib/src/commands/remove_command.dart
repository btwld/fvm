import 'dart:io';

import 'package:io/io.dart';

import '../models/flutter_version_model.dart';
import '../services/cache_service.dart';
import '../utils/constants.dart';
import '../utils/exceptions.dart';
import '../utils/file_utils.dart';
import 'base_command.dart';

/// Removes Flutter SDK
class RemoveCommand extends BaseFvmCommand {
  @override
  final name = 'remove';

  @override
  final description = 'Removes Flutter SDK versions from the cache';

  RemoveCommand(super.context) {
    argParser.addFlag(
      'all',
      abbr: 'a',
      help: 'Removes all cached Flutter SDK versions',
      negatable: false,
    );
  }

  @override
  Future<int> run() async {
    final all = boolArg('all');

    if (all) {
      final confirmRemoval = logger.confirm(
        'Are you sure you want to remove all versions in your $kPackageName cache ?',
        defaultValue: false,
      );
      if (confirmRemoval) {
        final versionsCache = Directory(context.versionsCachePath);
        if (versionsCache.existsSync()) {
          await deleteDirectoryWithRetry(versionsCache);

          logger.success(
            '$kPackageName Directory ${versionsCache.path} has been deleted',
          );
        }
      }

      return ExitCode.success.code;
    }

    final cache = get<CacheService>();
    final name = firstRestArg ??
        logger.cacheVersionSelector(await cache.getAllVersions());
    final version = FlutterVersion.parse(name);
    final directory = cache.getVersionCacheDir(version);
    if (!directory.existsSync()) {
      logger.info('Flutter SDK: ${version.name} is not installed');

      return ExitCode.success.code;
    }

    // A directory can be the cache root or a fork containing several SDKs.
    // Forked releases share their cache slot across channel suffixes.
    final slot =
        version.fromFork && version.isRelease && version.releaseChannel != null
            ? name.substring(0, name.lastIndexOf('@'))
            : name;
    if (Link(directory.path).existsSync() ||
        (version.fromFork && Link(directory.parent.path).existsSync()) ||
        cache.installedVersionAt(directory)?.nameWithAlias != slot) {
      throw AppException(
        'Cannot verify a single installed Flutter SDK for "$name". '
        'Run "fvm list" to check the installed versions.',
      );
    }

    final progress = logger.progress('Removing $name...');
    try {
      await cache.remove(version);
      progress.complete('$name removed.');
    } on Exception {
      progress.fail('Could not remove $name');
      rethrow;
    }

    return ExitCode.success.code;
  }

  @override
  String get invocation => 'fvm remove {version}';
}
