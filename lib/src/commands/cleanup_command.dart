import 'package:io/io.dart';

import '../services/cleanup_service.dart';
import '../utils/exceptions.dart';
import 'base_command.dart';

/// Shows and optionally applies safe cache cleanup recommendations.
class CleanupCommand extends BaseFvmCommand {
  @override
  final name = 'cleanup';

  @override
  final description =
      'Shows cache cleanup and same-line patch upgrade recommendations';

  CleanupCommand(super.context) {
    argParser
      ..addFlag(
        'remove-unused',
        help: 'Removes unused FVM-managed SDKs, except patches recommended as '
            'upgrade targets',
        negatable: false,
      )
      ..addFlag(
        'yes',
        abbr: 'y',
        help: 'Skips confirmation when removing unused SDKs',
        negatable: false,
      );
  }

  void _printPlan(CleanupPlan plan) {
    final CleanupPlan(:upgrades, :unused, :removable, :usageWarning) = plan;
    if (usageWarning != null) {
      logger.warn(usageWarning);
      if (upgrades.isEmpty) return;
    }
    if (upgrades.isEmpty && unused.isEmpty) {
      logger.info('No patch upgrades or unused SDKs.');

      return;
    }

    if (upgrades.isNotEmpty) {
      logger.info('Cached patch upgrades:');
      for (final upgrade in upgrades) {
        logger.info('  ${upgrade.fromVersion} → ${upgrade.toVersion}');
        for (final action in upgrade.actions) {
          logger.info('    Run: fvm ${action.arguments.join(' ')}');
          if (action.workingDirectory != null) {
            logger.info('    in ${action.workingDirectory}');
          }
        }
      }
      logger.info(
        'Newer cached patches recommended as upgrade targets are not '
        'offered for removal.',
      );
    }

    if (unused.isNotEmpty) {
      if (upgrades.isNotEmpty) logger.info();
      logger.info('Unused SDKs:');
      for (final version in unused) {
        logger.info(
            removable.contains(version) ? '  $version' : '  $version (kept)');
      }
      logger.info(
        'No known project pins these SDKs and they are not selected globally.',
      );
      if (removable.isNotEmpty && !boolArg('remove-unused')) {
        logger.info(
          'Run "fvm cleanup --remove-unused" to review and remove eligible SDKs.',
        );
      }
    }
  }

  Future<void> _removeUnusedSdks(List<String> versions) async {
    if (versions.isEmpty) {
      logger.info('No SDKs are eligible for removal.');

      return;
    }

    final confirmed = boolArg('yes') ||
        logger.confirm(
          'Remove ${versions.length} unused SDK${versions.length == 1 ? '' : 's'}: ${versions.join(', ')}?',
          defaultValue: false,
        );
    if (!confirmed) {
      logger.info('No SDKs were removed.');

      return;
    }

    for (final version in versions) {
      if (await get<CleanupService>().removeIfUnused(version)) {
        logger.success('$version removed.');
      } else {
        logger.warn(
            'Skipping $version because it is no longer eligible for removal.');
      }
    }
  }

  @override
  Future<int> run() async {
    final plan = await get<CleanupService>().plan();

    final remove = boolArg('remove-unused');
    if (remove && plan.usageWarning != null) {
      throw ProjectRegistryException(plan.usageWarning!);
    }
    _printPlan(plan);
    if (remove) {
      await _removeUnusedSdks(plan.removable);
    }

    return ExitCode.success.code;
  }
}
