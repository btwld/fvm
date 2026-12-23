import 'package:pub_semver/pub_semver.dart';

import '../models/cache_flutter_version_model.dart';
import '../models/cleanup_model.dart';
import '../models/project_registry_model.dart';
import '../utils/exceptions.dart';
import 'base_service.dart';
import 'cache_service.dart';
import 'git_service.dart';
import 'project_registry_service.dart';
import 'project_service.dart';

/// Builds a cache cleanup plan from installed SDKs and known project usage.
///
/// Patch upgrades cover exact stable releases on the same fork and major/minor
/// line, and only when a project or the global setting still pins the older
/// SDK. [CleanupPlan.unused] is the same unpinned set as `fvm list`.
/// [CleanupPlan.removable] includes only verified managed SDKs and excludes
/// recommended upgrade targets.
class CleanupService extends ContextualService {
  const CleanupService(super.context);

  List<PatchUpgrade> _patchUpgrades(
    List<CacheFlutterVersion> versions,
    CacheProjectUsage usage,
  ) {
    final candidatesByLine = <String, List<_PatchCandidate>>{};

    for (final cached in versions) {
      final candidate = _PatchCandidate.tryParse(cached);
      if (candidate == null) continue;
      candidatesByLine.putIfAbsent(candidate.line, () => []).add(candidate);
    }

    final ranked = <({PatchUpgrade upgrade, Version version})>[];
    for (final candidates in candidatesByLine.values) {
      candidates.sort((a, b) => b.version.compareTo(a.version));
      final latest = candidates.first;
      final toVersion = latest.cached.nameWithAlias;

      for (final candidate in candidates.skip(1)) {
        if (candidate.version == latest.version) continue;
        final fromVersion = candidate.cached.nameWithAlias;
        final actions = _upgradeActions(
          currentVersion: fromVersion,
          targetVersion: toVersion,
          usage: usage,
        );
        if (actions.isEmpty) continue;

        ranked.add(
          (
            upgrade: PatchUpgrade(
              fromVersion: fromVersion,
              toVersion: toVersion,
              reason:
                  'A newer cached patch release is available in the ${candidate.version.major}.${candidate.version.minor} line.',
              actions: actions,
            ),
            version: candidate.version,
          ),
        );
      }
    }

    ranked.sort((a, b) => b.version.compareTo(a.version));

    return [for (final item in ranked) item.upgrade];
  }

  List<CleanupAction> _upgradeActions({
    required String currentVersion,
    required String targetVersion,
    required CacheProjectUsage usage,
  }) {
    final actions = <CleanupAction>[];

    if (usage.globalVersion == currentVersion) {
      actions.add(CleanupAction(arguments: ['global', targetVersion]));
    }

    for (final reference in usage.referencesFor(currentVersion)) {
      actions.add(
        CleanupAction(
          arguments: [
            'use',
            targetVersion,
            if (reference.flavor != null) ...['--flavor', reference.flavor!],
          ],
          workingDirectory: reference.projectPath,
        ),
      );
    }

    return actions;
  }

  /// Read pins after any asynchronous checks so changes made during a prompt
  /// or a Git check can still protect an SDK.
  ({
    List<PatchUpgrade> upgrades,
    List<String> unused,
    Set<String> candidates,
    String? warning,
  }) _recommendations(List<CacheFlutterVersion> versions) {
    final usage = get<ProjectRegistryService>().calculateUsage(
      installed: versions,
      includeCurrent: get<ProjectService>().tryFindAncestor(),
    );
    final upgrades = _patchUpgrades(versions, usage);
    final unused = usage.unusedNames([
      for (final version in versions) version.nameWithAlias,
    ]);
    final candidates = unused.toSet()
      ..removeAll(upgrades.map((upgrade) => upgrade.toVersion));
    return (
      upgrades: upgrades,
      unused: unused,
      candidates: candidates,
      warning: usage.warning
    );
  }

  /// Cached patch upgrades to run by hand, and unused SDK names.
  Future<CleanupPlan> plan() async {
    final versions = await get<CacheService>().getAllVersions();
    final recommendations = _recommendations(versions);
    final removable = [
      for (final version in versions)
        if (recommendations.candidates.contains(version.nameWithAlias) &&
            await get<GitService>().canRemoveSdk(version))
          version.nameWithAlias,
    ]..sort();

    return CleanupPlan(
      upgrades: recommendations.upgrades,
      unused: recommendations.unused,
      removable: removable,
      usageWarning: recommendations.warning,
    );
  }

  /// Revalidate only the requested SDK's ownership, but refresh all pins and
  /// patch targets for every deletion, including noninteractive cleanup.
  Future<bool> removeIfUnused(String name) async {
    final cache = get<CacheService>();
    final versions = await cache.getAllVersions();
    final version = versions.where((v) => v.nameWithAlias == name).firstOrNull;
    if (version == null || !await get<GitService>().canRemoveSdk(version)) {
      return false;
    }

    final recommendations = _recommendations(versions);
    if (recommendations.warning case final warning?) {
      throw ProjectRegistryException(warning);
    }
    if (!recommendations.candidates.contains(name)) return false;

    await cache.remove(version);
    return true;
  }
}

/// Result of [CleanupService.plan].
class CleanupPlan {
  /// Same-line cached patch upgrades. Never applied automatically.
  final List<PatchUpgrade> upgrades;

  /// Unpinned installed names; same set as `fvm list` Unused.
  final List<String> unused;

  /// Verified managed SDKs in [unused], excluding [upgrades] targets.
  final List<String> removable;

  /// Why removal is blocked, if project usage could not be verified.
  final String? usageWarning;

  const CleanupPlan({
    required this.upgrades,
    required this.unused,
    required this.removable,
    this.usageWarning,
  });
}

class _PatchCandidate {
  final CacheFlutterVersion cached;
  final Version version;

  const _PatchCandidate({required this.cached, required this.version});

  static _PatchCandidate? tryParse(CacheFlutterVersion cached) {
    if (!cached.isRelease || cached.releaseChannel != null) return null;

    final value = cached.version;
    final normalized = value.startsWith('v') ? value.substring(1) : value;
    final Version version;
    try {
      version = Version.parse(normalized);
    } on FormatException {
      return null;
    }
    if (version.preRelease.isNotEmpty || version.build.isNotEmpty) return null;

    return _PatchCandidate(cached: cached, version: version);
  }

  String get line => '${cached.fork ?? ''}|${version.major}.${version.minor}';
}
