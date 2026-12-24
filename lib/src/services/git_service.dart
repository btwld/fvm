import 'dart:convert';
import 'dart:io';

import 'package:git/git.dart';
import 'package:path/path.dart' as path;

import '../models/cache_flutter_version_model.dart';
import '../models/flutter_version_model.dart';
import '../models/git_reference_model.dart';
import '../utils/exceptions.dart';
import '../utils/file_utils.dart';
import 'base_service.dart';
import 'cache_service.dart';
import 'process_service.dart';

/// Cache state for migration decisions.
/// - missing: no cache yet
/// - invalid: recognized cache that failed validation
/// - legacy: non-bare clone (needs migration)
/// - overbroad: valid bare repo but not a heads/tags-only cache
/// - ready: bare heads/tags-only cache, ready for use
enum _GitCacheState { missing, invalid, legacy, overbroad, ready }

/// Manages git cache, cloning, migration, and reference lookups.
class GitService extends ContextualService {
  static const _headsRefspec = '+refs/heads/*:refs/heads/*';
  static const _tagsRefspec = '+refs/tags/*:refs/tags/*';
  static const _allowedRefPrefixes = ['refs/heads/', 'refs/tags/'];

  static final RegExp _gitCacheTempPackPattern = RegExp(
    r'^(tmp_pack_|tmp_idx_|tmp_rev_)',
  );
  static const Duration _staleGitCacheTempAge = Duration(hours: 24);

  /// OS-generated metadata files that tools like macOS Finder and Windows
  /// Explorer drop into directories. They are never valid git refs.
  static const _osMetadataFileNames = {'.DS_Store', 'Thumbs.db', 'desktop.ini'};

  List<GitReference>? _referencesCache;

  GitService(super.context);

  /// Serializes git cache reads and writes through a single file lock.
  Future<T> _withGitCacheLock<T>(Future<T> Function() action) async {
    final lockFile = File('${context.gitCachePath}.lock');
    if (!lockFile.parent.existsSync()) {
      lockFile.parent.createSync(recursive: true);
    }

    RandomAccessFile? lockHandle;
    var lockAcquired = false;
    const retryDelay = Duration(milliseconds: 150);
    const waitLogThreshold = Duration(seconds: 2);
    const maxWait = Duration(minutes: 5);

    try {
      try {
        // The cache path has not been verified yet. Acquire the lock without
        // truncating an existing file beside it.
        lockHandle = await lockFile.open(mode: FileMode.append);

        final lockWaitStart = DateTime.now();
        var waitingLogged = false;

        while (!lockAcquired) {
          try {
            await lockHandle.lock(FileLock.exclusive);
            lockAcquired = true;
          } on FileSystemException catch (error, stackTrace) {
            if (!isFileLockContentionError(error)) {
              Error.throwWithStackTrace(
                AppException(
                  'Failed to acquire git cache lock at ${lockFile.path}: ${error.message}',
                ),
                stackTrace,
              );
            }

            final elapsed = DateTime.now().difference(lockWaitStart);
            if (elapsed > maxWait) {
              Error.throwWithStackTrace(
                AppException(
                  'Timed out waiting for git cache lock at ${lockFile.path} after ${elapsed.inSeconds}s.',
                ),
                stackTrace,
              );
            }

            if (!waitingLogged && elapsed >= waitLogThreshold) {
              waitingLogged = true;
              logger.debug(
                'Waiting for git cache lock at ${lockFile.path}...',
              );
            }

            await Future<void>.delayed(retryDelay);
          }
        }
      } on FileSystemException catch (error, stackTrace) {
        Error.throwWithStackTrace(
          AppException(
            'Failed to acquire git cache lock at ${lockFile.path}: ${error.message}',
          ),
          stackTrace,
        );
      }

      return await action();
    } finally {
      if (lockHandle != null) {
        if (lockAcquired) {
          try {
            await lockHandle.unlock();
          } on FileSystemException catch (error) {
            logger.warn(
              'Failed to unlock git cache lock at ${lockFile.path}: ${error.message}',
            );
          }
        }
        try {
          await lockHandle.close();
        } on FileSystemException catch (error) {
          logger.warn(
            'Failed to close git cache lock at ${lockFile.path}: ${error.message}',
          );
        }
      }
    }
  }

  void _cleanupStaleGitCachePackTemps() {
    final packDir = Directory(
      path.join(context.gitCachePath, 'objects', 'pack'),
    );
    if (!packDir.existsSync()) return;

    final List<FileSystemEntity> entities;
    try {
      entities = packDir.listSync(followLinks: false);
    } on FileSystemException catch (error) {
      logger.warn(
        'Unable to scan git cache temp files in ${packDir.path}: '
        '${error.message}',
      );

      return;
    }

    final cutoff = DateTime.now().subtract(_staleGitCacheTempAge);
    for (final entity in entities) {
      if (entity is! File) continue;

      final name = path.basename(entity.path);
      if (!_gitCacheTempPackPattern.hasMatch(name)) continue;

      final DateTime modified;
      try {
        modified = entity.statSync().modified;
      } on FileSystemException catch (error) {
        logger.warn(
          'Unable to stat git cache temp file ${entity.path}: '
          '${error.message}',
        );
        continue;
      }

      if (!modified.isBefore(cutoff)) continue;

      try {
        entity.deleteSync();
        logger.debug('Removed stale git cache temp file ${entity.path}');
      } on FileSystemException catch (error) {
        logger.warn(
          'Unable to delete stale git cache temp file ${entity.path}: '
          '${error.message}',
        );
      }
    }
  }

  /// Creates a uniquely-named temp directory next to [baseDir] using [suffix]
  /// to distinguish the operation. The parent is created if needed.
  Directory _createTempDir(Directory baseDir, String suffix) {
    if (!baseDir.parent.existsSync()) {
      baseDir.parent.createSync(recursive: true);
    }
    return baseDir.parent
        .createTempSync('${path.basename(baseDir.path)}.$suffix.');
  }

  /// Runs [action] in a temp directory, cleaning up on failure.
  Future<Directory> _withTempDir(
    Directory baseDir,
    String suffix,
    Future<void> Function(Directory tempDir) action,
  ) async {
    final tempDir = _createTempDir(baseDir, suffix);
    try {
      await action(tempDir);

      return tempDir;
    } catch (_) {
      if (tempDir.existsSync()) {
        await _deleteDirectoryWithRetry(tempDir, requireSuccess: false);
      }
      rethrow;
    }
  }

  Future<void> _createLocalGitCache() async {
    final gitCacheDir = Directory(context.gitCachePath);

    final tempDir = await _withTempDir(gitCacheDir, 'tmp', (dir) async {
      await _createHeadsTagsCacheInto(dir, sourceUrl: context.flutterUrl);
    });

    await _replaceGitCacheWith(
      targetPath: gitCacheDir.path,
      replacementDir: tempDir,
    );

    logger.info('Local git cache created successfully!');
  }

  Future<Directory> _createHeadsTagsCacheInto(
    Directory gitCacheDir, {
    required String sourceUrl,
  }) async {
    logger.info('Creating local git cache...');
    gitCacheDir.createSync(recursive: true);

    final processService = get<ProcessService>();
    await processService.run(
      'git',
      args: ['init', '--bare', gitCacheDir.path],
    );

    await _configureHeadsTagsRemote(gitCacheDir, sourceUrl);
    await _fetchHeadsTags(gitCacheDir);
    await _setBareHeadFromRemote(gitCacheDir, sourceUrl);
    await _validateGitCache(gitCacheDir);

    if (!await _isBareRepository(gitCacheDir.path)) {
      throw const ProcessException(
        'git',
        ['config', '--bool', 'core.bare'],
        'Git cache is not bare after creation',
        1,
      );
    }

    return gitCacheDir;
  }

  /// Removes OS-generated metadata files from the repository's refs tree so
  /// that `git fsck` does not treat them as invalid ref names. macOS Finder
  /// creates `.DS_Store` in any directory it visits; Windows Explorer writes
  /// `Thumbs.db` and `desktop.ini`. These names are never valid Flutter refs,
  /// so removing them cannot delete a real branch or tag.
  ///
  /// Handles both repository layouts: a bare cache keeps refs at `<repo>/refs`,
  /// while a non-bare SDK clone keeps them at `<repo>/.git/refs`.
  Future<void> _purgeOsMetadataFromRefs(Directory repository) async {
    final refsDirs = [
      Directory(path.join(repository.path, 'refs')),
      Directory(path.join(repository.path, '.git', 'refs')),
    ];

    for (final refsDir in refsDirs) {
      if (!refsDir.existsSync()) continue;

      try {
        await for (final entity
            in refsDir.list(recursive: true, followLinks: false)) {
          if (entity is! File) continue;
          if (!_osMetadataFileNames.contains(path.basename(entity.path))) {
            continue;
          }
          try {
            entity.deleteSync();
            logger.debug('Removed OS metadata file: ${entity.path}');
          } on FileSystemException catch (error) {
            logger.debug(
              'Could not remove OS metadata file ${entity.path}: '
              '${error.message}',
            );
          }
        }
      } on FileSystemException catch (error) {
        logger.debug(
          'Could not scan refs directory ${refsDir.path} for OS metadata: '
          '${error.message}',
        );
      }
    }
  }

  /// Purges OS metadata from the refs tree, then verifies object connectivity
  /// with `git fsck`. Throws a [ProcessException] if the repository is corrupt.
  Future<void> _validateGitCache(Directory directory) async {
    await _purgeOsMetadataFromRefs(directory);
    await get<ProcessService>().run(
      'git',
      args: ['fsck', '--connectivity-only'],
      workingDirectory: directory.path,
    );
  }

  /// Only a missing or empty path can be initialized without proof of origin.
  /// Keep an unknown directory intact, even when its config looks like ours.
  Future<bool> _hasManagedCache(
    Directory cache, {
    bool skipUnrecognized = false,
  }) async {
    final type = FileSystemEntity.typeSync(cache.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return false;
    if (type == FileSystemEntityType.directory) {
      if (await cache.list(followLinks: false).isEmpty) return false;
      if (await _isManagedRepository(cache)) return true;
    }
    if (skipUnrecognized) return false;

    throw AppException(
      'Cannot verify the Git cache at ${cache.path}. Move it aside or '
      'choose a different gitCachePath before retrying.',
    );
  }

  /// Git resolves commands through repository discovery (upward directory
  /// walk, gitfile redirects, `core.worktree`), so a command run inside a
  /// cache directory that is not a repository rooted at that exact path can
  /// silently target an unrelated repository. Verify the discovered
  /// repository actually lives at [gitCacheDir] before trusting any other
  /// git output about it.
  Future<bool> _isManagedRepository(Directory gitCacheDir) async {
    final String absoluteGitDir;
    final bool bare;
    try {
      final result = await get<ProcessService>().run(
        'git',
        args: ['rev-parse', '--is-bare-repository', '--absolute-git-dir'],
        workingDirectory: gitCacheDir.path,
      );
      final lines = (result.stdout as String).trimRight().split('\n');
      if (lines.length != 2) return false;
      bare = lines.first.trim() == 'true';
      absoluteGitDir = lines.last;
    } on ProcessException {
      return false;
    }

    // `--absolute-git-dir` output is canonicalized, so resolve symlinks on
    // our side too (e.g. `/var` -> `/private/var` on macOS).
    final resolvedGitDir = _normalizeComparablePath(
      _resolveExistingPathOrNormalize(absoluteGitDir),
    );
    final resolvedCacheDir = _normalizeComparablePath(
      _resolveExistingPathOrNormalize(gitCacheDir.path),
    );

    // A checkout's .git directory also resolves to itself. It cannot be
    // managed independently of its parent working tree.
    if (bare) {
      return resolvedGitDir == resolvedCacheDir &&
          await _matchesCacheOrigin(absoluteGitDir) &&
          !_hasWorktrees(absoluteGitDir);
    }

    // Legacy clone: the git dir must be a real `.git` directory directly
    // under the cache path. A `.git` file or symlink redirects elsewhere.
    final dotGitPath = path.join(gitCacheDir.path, '.git');
    if (FileSystemEntity.typeSync(dotGitPath, followLinks: false) !=
        FileSystemEntityType.directory) {
      return false;
    }
    final resolvedDotGit = _normalizeComparablePath(
      _resolveExistingPathOrNormalize(dotGitPath),
    );
    if (resolvedGitDir != resolvedDotGit) return false;

    // `core.worktree` can still point the work tree at another directory,
    // so any work-tree command run against the cache would mutate that
    // directory instead.
    try {
      final result = await get<ProcessService>().run(
        'git',
        args: ['rev-parse', '--show-toplevel'],
        workingDirectory: gitCacheDir.path,
      );
      final resolvedTopLevel = _normalizeComparablePath(
        _resolveExistingPathOrNormalize((result.stdout as String).trim()),
      );

      return resolvedTopLevel == resolvedCacheDir &&
          await _matchesCacheOrigin(absoluteGitDir) &&
          await _canMigrateCheckout(gitCacheDir) &&
          !_hasWorktrees(absoluteGitDir);
    } on ProcessException {
      return false;
    }
  }

  /// Replacing a repository also discards the Git metadata for its linked
  /// worktrees. Keep even stale registrations, e.g. on an unmounted drive.
  bool _hasWorktrees(String gitDir) {
    final registrations = Directory(path.join(gitDir, 'worktrees'));
    final type =
        FileSystemEntity.typeSync(registrations.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return false;
    if (type != FileSystemEntityType.directory) return true;
    try {
      return registrations.listSync(followLinks: false).isNotEmpty;
    } on FileSystemException {
      return true;
    }
  }

  /// A matching checkout can still contain user work. Migration discards
  /// its working tree, index, stashes and any commits outside origin's refs.
  Future<bool> _canMigrateCheckout(Directory checkout) async {
    final git = get<ProcessService>();
    final status = await git.run(
      'git',
      args: [
        '--no-optional-locks',
        'status',
        '--porcelain',
        '--ignored',
        '--untracked-files=normal',
        '--ignore-submodules=none',
      ],
      workingDirectory: checkout.path,
    );
    if ((status.stdout as String).isNotEmpty) return false;

    final local = await git.run(
      'git',
      // Release tags can outlive the upstream branch that contained them.
      // Check tag identity against the replacement before the swap instead.
      args: [
        'rev-list',
        '--max-count=1',
        '--exclude=refs/tags/*',
        '--all',
        '--not',
        '--remotes=origin'
      ],
      workingDirectory: checkout.path,
    );
    return (local.stdout as String).isEmpty;
  }

  /// Require one effective origin, declared in this repository's own file.
  /// A second value from an include or global config can change the fetch URL.
  Future<bool> _matchesCacheOrigin(String gitDir) async {
    final config = path.join(gitDir, 'config');
    if (FileSystemEntity.typeSync(config, followLinks: false) !=
        FileSystemEntityType.file) {
      return false;
    }
    final result = await get<ProcessService>().run(
      'git',
      args: [
        '--git-dir=$gitDir',
        'config',
        '--show-origin',
        '--includes',
        '--null',
        '--get-all',
        'remote.origin.url',
      ],
      runInShell: false,
      throwOnError: false,
    );
    if (result.exitCode != 0) return false;
    final values = (result.stdout as String).split('\x00');
    if (values.length != 3 ||
        !values.first.startsWith('file:') ||
        _normalizeComparablePath(values.first.substring(5)) !=
            _normalizeComparablePath(config) ||
        values[1].isEmpty ||
        values.last.isNotEmpty) {
      return false;
    }

    // Older local clones may store an absolute path instead of a file URI.
    String identity(String value) {
      final uri = Uri.tryParse(value);
      if (uri != null && uri.isScheme('file') && uri.host.isEmpty) {
        return _normalizeComparablePath(uri.toFilePath());
      }
      return path.isAbsolute(value) ? _normalizeComparablePath(value) : value;
    }

    try {
      return identity(values[1]) == identity(context.flutterUrl);
    } on UnsupportedError {
      return false; // Invalid file URI for this platform.
    }
  }

  Future<bool> _isBareRepository(String path) async {
    final result = await get<ProcessService>().run(
      'git',
      args: ['config', '--bool', 'core.bare'],
      workingDirectory: path,
    );

    return (result.stdout as String?)?.trim().toLowerCase() == 'true';
  }

  Future<void> _runGitIgnoringFailure(
    Directory repository,
    List<String> args,
  ) async {
    try {
      await get<ProcessService>().run(
        'git',
        args: args,
        workingDirectory: repository.path,
      );
    } on ProcessException catch (error) {
      logger.debug(
        'Ignoring git ${args.join(' ')} failure in ${repository.path}: '
        '${error.message}',
      );
    }
  }

  Future<void> _ensureOriginRemote(Directory repository, String url) async {
    try {
      await setOriginUrl(repositoryPath: repository.path, url: url);
    } on ProcessException {
      await get<ProcessService>().run(
        'git',
        args: ['remote', 'add', 'origin', url],
        workingDirectory: repository.path,
      );
    }
  }

  Future<void> _configureHeadsTagsRemote(
    Directory repository,
    String url,
  ) async {
    final processService = get<ProcessService>();

    await _ensureOriginRemote(repository, url);
    await _runGitIgnoringFailure(
      repository,
      ['config', '--unset-all', 'remote.origin.mirror'],
    );
    await _runGitIgnoringFailure(
      repository,
      ['config', '--unset-all', 'remote.origin.fetch'],
    );

    await processService.run(
      'git',
      args: ['config', '--add', 'remote.origin.fetch', _headsRefspec],
      workingDirectory: repository.path,
    );
    await processService.run(
      'git',
      args: ['config', '--add', 'remote.origin.fetch', _tagsRefspec],
      workingDirectory: repository.path,
    );
    await processService.run(
      'git',
      args: ['config', 'remote.origin.tagOpt', '--no-tags'],
      workingDirectory: repository.path,
    );
  }

  Future<void> _fetchHeadsTags(Directory repository) async {
    await get<ProcessService>().run(
      'git',
      args: ['fetch', '--prune', '--no-tags', 'origin'],
      workingDirectory: repository.path,
    );
  }

  Future<void> _fetchLegacyRemoteTrackingHeads(
    Directory targetRepository,
    Directory legacyRepository,
  ) async {
    const originPrefix = 'refs/remotes/origin/';
    final legacyRefs = await _listRefs(legacyRepository);
    final originBranchRefs = legacyRefs.where(
      (ref) => ref.startsWith(originPrefix) && ref != '${originPrefix}HEAD',
    );

    for (final ref in originBranchRefs) {
      final branchName = ref.substring(originPrefix.length);
      if (branchName.isEmpty) continue;

      await get<ProcessService>().run(
        'git',
        args: [
          'fetch',
          '--no-tags',
          legacyRepository.path,
          '+$ref:refs/heads/$branchName',
        ],
        workingDirectory: targetRepository.path,
      );
    }
  }

  Future<List<String>> _configValues(Directory repository, String key) async {
    try {
      final result = await get<ProcessService>().run(
        'git',
        args: ['config', '--get-all', key],
        workingDirectory: repository.path,
      );

      return (result.stdout as String)
          .split('\n')
          .map((line) => line.trim())
          .where((line) => line.isNotEmpty)
          .toList();
    } on ProcessException catch (error) {
      if (error.errorCode == 1) return [];
      rethrow;
    }
  }

  Future<bool> _hasExactCacheRefspecs(Directory repository) async {
    final refspecs = await _configValues(repository, 'remote.origin.fetch');

    return refspecs.length == 2 &&
        refspecs.contains(_headsRefspec) &&
        refspecs.contains(_tagsRefspec);
  }

  Future<bool> _hasNoTagsTagOpt(Directory repository) async {
    final values = await _configValues(repository, 'remote.origin.tagOpt');

    return values.length == 1 && values.single == '--no-tags';
  }

  Future<bool> _hasNoMirrorConfig(Directory repository) async {
    final values = await _configValues(repository, 'remote.origin.mirror');

    return values.isEmpty;
  }

  Future<List<String>> _listRefs(Directory repository) async {
    final result = await get<ProcessService>().run(
      'git',
      args: ['for-each-ref', '--format=%(refname)'],
      workingDirectory: repository.path,
    );

    return (result.stdout as String)
        .split('\n')
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty)
        .toList();
  }

  bool _isAllowedCacheRef(String ref) {
    return _allowedRefPrefixes.any(ref.startsWith);
  }

  bool _isAllowedCacheHeadRef(String ref) {
    return ref.startsWith('refs/heads/');
  }

  Future<List<String>> _disallowedRefs(Directory repository) async {
    final refs = await _listRefs(repository);

    return refs.where((ref) => !_isAllowedCacheRef(ref)).toList();
  }

  Future<bool> _refExists(Directory repository, String ref) async {
    try {
      await get<ProcessService>().run(
        'git',
        args: ['show-ref', '--verify', '--quiet', ref],
        workingDirectory: repository.path,
      );

      return true;
    } on ProcessException {
      return false;
    }
  }

  Future<String?> _remoteHeadRef(String url) async {
    try {
      final result = await get<ProcessService>().run(
        'git',
        args: ['ls-remote', '--symref', url, 'HEAD'],
      );

      final lines = (result.stdout as String).split('\n');
      for (final line in lines) {
        final trimmed = line.trim();
        if (!trimmed.startsWith('ref:')) continue;

        final parts = trimmed.split(RegExp(r'\s+'));
        if (parts.length >= 2 && _isAllowedCacheHeadRef(parts[1])) {
          return parts[1];
        }
      }
    } on ProcessException catch (error) {
      logger.debug(
        'Unable to resolve remote HEAD for $url: ${error.message}',
      );
    }

    return null;
  }

  Future<void> _setBareHeadFromRemote(
    Directory repository,
    String sourceUrl,
  ) async {
    final remoteHead = await _remoteHeadRef(sourceUrl);
    final candidates = [
      if (remoteHead != null) remoteHead,
      'refs/heads/master',
      'refs/heads/main',
    ];

    for (final candidate in candidates) {
      if (await _refExists(repository, candidate)) {
        await get<ProcessService>().run(
          'git',
          args: ['symbolic-ref', 'HEAD', candidate],
          workingDirectory: repository.path,
        );

        return;
      }
    }

    throw AppException(
      'Git cache has no valid HEAD. Expected remote HEAD, master, or main.',
    );
  }

  Future<bool> _hasValidBareHead(Directory repository) async {
    try {
      final result = await get<ProcessService>().run(
        'git',
        args: ['symbolic-ref', '--quiet', 'HEAD'],
        workingDirectory: repository.path,
      );
      final headRef = (result.stdout as String).trim();

      return _isAllowedCacheHeadRef(headRef) &&
          await _refExists(repository, headRef);
    } on ProcessException {
      return false;
    }
  }

  Future<bool> _hasHeadsTagsCacheShape(Directory repository) async {
    if (!await _isBareRepository(repository.path)) return false;
    if (!await _hasExactCacheRefspecs(repository)) return false;
    if (!await _hasNoTagsTagOpt(repository)) return false;
    if (!await _hasNoMirrorConfig(repository)) return false;
    if (!await _hasValidBareHead(repository)) return false;
    if ((await _disallowedRefs(repository)).isNotEmpty) return false;

    return true;
  }

  Future<List<GitReference>> _fetchGitReferences() async {
    if (_referencesCache != null) return _referencesCache!;

    try {
      final result = await get<ProcessService>().run(
        'git',
        args: ['ls-remote', '--tags', '--branches', context.flutterUrl],
      );

      return _referencesCache = GitReference.parseGitReferences(
        result.stdout as String,
      );
    } on ProcessException catch (error, stackTrace) {
      logger.debug('ProcessException while fetching git references: $error');
      Error.throwWithStackTrace(
        AppException(
          'Failed to fetch git references from ${context.flutterUrl}. '
          'Ensure git is installed and the URL is accessible.',
        ),
        stackTrace,
      );
    }
  }

  Future<void> _deleteDirectoryWithRetry(
    Directory directory, {
    bool requireSuccess = true,
  }) async {
    await deleteDirectoryWithRetry(
      directory,
      requireSuccess: requireSuccess,
      onFinalError: requireSuccess
          ? null
          : (error) {
              logger.warn(
                'Unable to delete ${directory.path}: ${error.message}',
              );
            },
    );
  }

  Future<_GitCacheState> _determineCacheShapeState(
    Directory gitCacheDir, {
    bool skipUnrecognized = false,
  }) async {
    if (!await _hasManagedCache(
      gitCacheDir,
      skipUnrecognized: skipUnrecognized,
    )) {
      return _GitCacheState.missing;
    }

    try {
      if (!await _isBareRepository(gitCacheDir.path)) {
        return _GitCacheState.legacy;
      }

      return await _hasHeadsTagsCacheShape(gitCacheDir)
          ? _GitCacheState.ready
          : _GitCacheState.overbroad;
    } on ProcessException catch (error) {
      logger.debug(
        'Git cache at ${gitCacheDir.path} is invalid (${error.message}).',
      );

      return _GitCacheState.invalid;
    }
  }

  Future<_GitCacheState> _determineCacheState(Directory gitCacheDir) async {
    final cacheState = await _determineCacheShapeState(
      gitCacheDir,
      skipUnrecognized: true,
    );

    return _withConnectivityCheckedState(gitCacheDir, cacheState);
  }

  Future<_GitCacheState> _withConnectivityCheckedState(
    Directory gitCacheDir,
    _GitCacheState cacheState,
  ) async {
    switch (cacheState) {
      case _GitCacheState.ready:
      case _GitCacheState.overbroad:
        try {
          await _validateGitCache(gitCacheDir);
        } on ProcessException catch (error) {
          logger.debug(
            'Git cache at ${gitCacheDir.path} failed fsck '
            '(${error.message}).',
          );

          return _GitCacheState.invalid;
        }

        return cacheState;
      case _GitCacheState.missing:
      case _GitCacheState.legacy:
      case _GitCacheState.invalid:
        return cacheState;
    }
  }

  Future<void> _refreshExistingGitCache(Directory gitCacheDir) async {
    try {
      await _syncGitCacheWithRemote(gitCacheDir);
      logger.debug('Local git cache updated successfully');
    } on ProcessException catch (error) {
      logger.warn(
        'Local git cache update failed (${error.message}). Attempting repair...',
      );
      try {
        await _validateGitCache(gitCacheDir);
        await _syncGitCacheWithRemote(gitCacheDir);
        logger.info('Git cache repaired successfully');
      } on ProcessException {
        logger.warn('Repair failed, recreating git cache from scratch...');
        await _createLocalGitCache();
      }
    }
  }

  String _normalizeComparablePath(String value) {
    final normalized = path.normalize(value);

    return Platform.isWindows ? normalized.toLowerCase() : normalized;
  }

  String _resolveExistingPathOrNormalize(String value) {
    final normalized = path.normalize(value);
    final type = FileSystemEntity.typeSync(normalized, followLinks: true);
    if (type == FileSystemEntityType.notFound) return normalized;

    return switch (type) {
      FileSystemEntityType.directory =>
        Directory(normalized).resolveSymbolicLinksSync(),
      FileSystemEntityType.file => File(normalized).resolveSymbolicLinksSync(),
      FileSystemEntityType.link => Link(normalized).resolveSymbolicLinksSync(),
      _ => normalized,
    };
  }

  String _resolvedCachePath() {
    return _resolveExistingPathOrNormalize(context.gitCachePath);
  }

  bool _isWithinResolvedCachePath(String candidate, String cachePath) {
    final comparableCandidate = _normalizeComparablePath(candidate);
    final comparableCachePath = _normalizeComparablePath(cachePath);

    return comparableCandidate == comparableCachePath ||
        path.isWithin(comparableCachePath, comparableCandidate);
  }

  String _resolveAlternatePath(File alternatesFile, String line) {
    final trimmed = line.trim();
    final objectDatabasePath = alternatesFile.parent.parent.path;
    final alternatePath = path.isAbsolute(trimmed)
        ? trimmed
        : path.join(objectDatabasePath, trimmed);

    return _resolveExistingPathOrNormalize(alternatePath);
  }

  void _writeAlternateLines(File alternatesFile, List<String> lines) {
    if (lines.isEmpty) {
      if (alternatesFile.existsSync()) {
        alternatesFile.deleteSync();
      }

      return;
    }

    alternatesFile.writeAsStringSync('${lines.join('\n')}\n');
  }

  Future<void> _dissociateVersionFromGitCache(
    Directory sdk,
    String cachePath, {
    required bool recovery,
  }) async {
    final name = path.relative(sdk.path, from: context.versionsCachePath);
    final alternatesFile = File(
      path.join(sdk.path, '.git', 'objects', 'info', 'alternates'),
    );
    List<int>? restoreBytes;
    try {
      final type = FileSystemEntity.typeSync(
        alternatesFile.path,
        followLinks: false,
      );
      if (type != FileSystemEntityType.file &&
          type != FileSystemEntityType.notFound) {
        throw FileSystemException(
          'Expected a regular file',
          alternatesFile.path,
        );
      }

      // typeSync also returns notFound when a parent is inaccessible.
      // Only a missing file is safe to skip.
      final List<int> original;
      try {
        original = alternatesFile.readAsBytesSync();
      } on PathNotFoundException {
        return;
      }
      final originalLines = const LineSplitter().convert(utf8.decode(original));
      final retainedLines = <String>[];
      var hasFvmOwnedAlternate = false;

      for (final line in originalLines) {
        final trimmed = line.trim();
        if (trimmed.isEmpty) continue;

        final resolvedAlternate =
            _resolveAlternatePath(alternatesFile, trimmed);
        if (_isWithinResolvedCachePath(resolvedAlternate, cachePath)) {
          hasFvmOwnedAlternate = true;
        } else {
          retainedLines.add(line);
        }
      }

      if (!hasFvmOwnedAlternate) return;

      final CacheFlutterVersion? installed =
          recovery ? null : get<CacheService>().installedVersionAt(sdk);
      if (installed == null) {
        throw const AppException(
            'A recovery copy or incomplete checkout still needs the Git cache.');
      }
      await verifyWorkingTreeRoot(installed.directory);
      await get<ProcessService>().run(
        'git',
        args: ['repack', '-a'],
        workingDirectory: installed.directory,
      );

      // Nothing needs restoring if the read or repack failed.
      restoreBytes = original;
      _writeAlternateLines(alternatesFile, retainedLines);

      await _validateGitCache(sdk);

      logger.info('Dissociated $name from local git cache.');
    } catch (error, stackTrace) {
      if (restoreBytes != null) {
        try {
          alternatesFile.writeAsBytesSync(restoreBytes);
        } catch (restoreError) {
          logger.warn(
            'Unable to restore alternates for $name: $restoreError',
          );
        }
      }
      Error.throwWithStackTrace(
        GitCacheDependentSdkRemovalException(
          'Unable to detach Flutter SDK $name from the '
          'local git cache. Kept both the SDK and the cache. '
          'Check ${sdk.path} before retrying. Error: $error',
        ),
        stackTrace,
      );
    }
  }

  Future<void> _dissociateInstalledSdksFromGitCache() async {
    // The public SDK list deliberately hides recovery copies and damaged
    // installations. Inspect Git metadata in cache slots and fork slots
    // directly, without descending into SDK contents or following aliases.
    final root = Directory(context.versionsCachePath);
    final cachePath = _resolvedCachePath();
    Future<void> inspect(Directory parent,
        {bool fork = false, bool recovery = false}) async {
      final List<FileSystemEntity> entries;
      try {
        entries = parent.listSync(followLinks: false);
      } on PathNotFoundException {
        // Before the first install there is no versions directory. Windows
        // reports a wildcard in the error path, so use the directory passed
        // to listSync. A nested disappearance is an incomplete scan.
        if (parent == root) return;
        rethrow;
      }
      for (final slot in entries.whereType<Directory>()) {
        if (!recovery &&
            path.basename(slot.path).startsWith('.fvm-recovery-')) {
          await inspect(slot, recovery: true);
          continue;
        }
        final gitDir = path.join(slot.path, '.git');
        final type = FileSystemEntity.typeSync(gitDir, followLinks: false);
        if (type == FileSystemEntityType.notFound && !fork && !recovery) {
          await inspect(slot, fork: true);
          continue;
        }
        if (type != FileSystemEntityType.directory &&
            type != FileSystemEntityType.notFound) {
          throw FileSystemException(
              'Cannot inspect redirected Git metadata', gitDir);
        }
        await _dissociateVersionFromGitCache(slot, cachePath,
            recovery: recovery);
      }
    }

    try {
      if (Link(root.path).existsSync()) {
        throw FileSystemException('Linked versions directory', root.path);
      }
      await inspect(root);
    } on FileSystemException catch (error) {
      throw GitCacheDependentSdkRemovalException(
        'Unable to check SDK dependencies. Kept the Git cache. $error',
      );
    }
  }

  Future<void> _syncGitCacheWithRemote(Directory gitCacheDir) async {
    logger.debug('Updating local git cache from ${context.flutterUrl}');
    await _configureHeadsTagsRemote(gitCacheDir, context.flutterUrl);
    await _fetchHeadsTags(gitCacheDir);
    await _setBareHeadFromRemote(gitCacheDir, context.flutterUrl);
    await _validateGitCache(gitCacheDir);

    final extraRefs = await _disallowedRefs(gitCacheDir);
    if (extraRefs.isNotEmpty) {
      throw AppException(
        'Git cache contains unsupported refs: ${extraRefs.join(', ')}',
      );
    }
  }

  /// Use a private backup directory. A neighboring directory with a
  /// temporary-looking name might contain unrelated files.
  Future<void> _atomicDirectorySwap({
    required String targetPath,
    required Directory replacementDir,
  }) async {
    final target = Directory(targetPath);
    if (!target.existsSync()) {
      replacementDir.renameSync(targetPath);
      return;
    }

    final backupRoot = _createTempDir(target, 'backup');
    final backup = Directory(path.join(backupRoot.path, 'previous'));
    try {
      target.renameSync(backup.path);
      replacementDir.renameSync(targetPath);
    } catch (_) {
      if (backup.existsSync() && !target.existsSync()) {
        try {
          backup.renameSync(targetPath);
        } on FileSystemException catch (error) {
          logger
              .warn('Previous cache kept at ${backup.path}: ${error.message}');
        }
      }
      // Keep the backup intact if restoration failed.
      if (!backup.existsSync()) {
        await _deleteDirectoryWithRetry(backupRoot, requireSuccess: false);
      }
      rethrow;
    }
    await _deleteDirectoryWithRetry(backupRoot, requireSuccess: false);
  }

  Future<Set<String>> _tagIdentities(Directory repository) async {
    final result = await get<ProcessService>().run(
      'git',
      args: ['for-each-ref', '--format=%(objectname) %(refname)', 'refs/tags'],
      workingDirectory: repository.path,
    );
    return (result.stdout as String)
        .split('\n')
        .where((ref) => ref.isNotEmpty)
        .toSet();
  }

  Future<void> _prepareForCacheRemoval(Directory cache,
      {Directory? replacement}) async {
    if (!await _hasManagedCache(cache)) return;
    await _dissociateInstalledSdksFromGitCache();
    // A dedicated legacy checkout may contain release commits reachable
    // through tags only. A local rebuild copies those tags without a fetch.
    if (!await _isBareRepository(cache.path)) {
      if (replacement == null) {
        final local = await get<ProcessService>().run(
          'git',
          args: [
            'rev-list',
            '--max-count=1',
            '--tags',
            '--not',
            '--remotes=origin'
          ],
          workingDirectory: cache.path,
        );
        if ((local.stdout as String).isNotEmpty) {
          throw AppException('Preserving tag-only commits in ${cache.path}.');
        }
      } else {
        final tags = await _tagIdentities(replacement);
        if (!tags.containsAll(await _tagIdentities(cache))) {
          throw AppException(
              'The replacement would lose tags from ${cache.path}.');
        }
      }
    }
    // Repacking can take time. Git worktree operations do not hold FVM's lock.
    await _hasManagedCache(cache);
  }

  Future<void> _replaceGitCacheWith({
    required String targetPath,
    required Directory replacementDir,
  }) async {
    try {
      // Recheck the target after the potentially long fetch.
      await _prepareForCacheRemoval(Directory(targetPath),
          replacement: replacementDir);

      await _atomicDirectorySwap(
        targetPath: targetPath,
        replacementDir: replacementDir,
      );
    } catch (_) {
      if (replacementDir.existsSync()) {
        await _deleteDirectoryWithRetry(replacementDir, requireSuccess: false);
      }
      rethrow;
    }
  }

  /// Rebuilds a clean heads/tags-only cache, optionally using the current
  /// cache as the source to avoid a remote fetch during lightweight migration.
  Future<void> _rebuildHeadsTagsGitCache(
    Directory currentDir, {
    bool updateRemote = true,
  }) async {
    logger.info('Rebuilding local git cache as heads/tags-only...');

    final sourceUrl = updateRemote ? context.flutterUrl : currentDir.path;
    final preserveLegacyRemoteTrackingRefs =
        !updateRemote && !await _isBareRepository(currentDir.path);
    final tempBareDir = await _withTempDir(
      currentDir,
      'heads-tags-tmp',
      (dir) async {
        await _createHeadsTagsCacheInto(dir, sourceUrl: sourceUrl);

        if (preserveLegacyRemoteTrackingRefs) {
          await _fetchLegacyRemoteTrackingHeads(dir, currentDir);
          await _validateGitCache(dir);
        }

        if (!updateRemote) {
          await setOriginUrl(repositoryPath: dir.path, url: context.flutterUrl);
        }

        if (!await _hasHeadsTagsCacheShape(dir)) {
          throw AppException('Rebuilt git cache is not ready for use.');
        }
      },
    );

    await _replaceGitCacheWith(
      targetPath: currentDir.path,
      replacementDir: tempBareDir,
    );

    logger.info('Local git cache rebuilt successfully!');
  }

  /// Migrates an existing non-bare cache clone to a heads/tags-only bare cache.
  Future<void> _migrateCacheCloneToGitCache(
    Directory legacyDir, {
    bool updateRemote = true,
  }) async {
    logger.info('Migrating cache clone to heads/tags-only git cache...');

    await _rebuildHeadsTagsGitCache(legacyDir, updateRemote: updateRemote);
  }

  /// Resolves [version] to a [GitDir] for the cached SDK directory.
  Future<GitDir> _resolveGitDir(String version) async {
    final flutterVersion = FlutterVersion.parse(version);
    final versionDir = get<CacheService>().getVersionCacheDir(flutterVersion);

    if (!await GitDir.isGitDir(versionDir.path)) {
      throw Exception('Not a git directory');
    }

    return GitDir.fromExisting(versionDir.path);
  }

  Future<void> setOriginUrl({
    required String repositoryPath,
    required String url,
  }) {
    return get<ProcessService>().run(
      'git',
      args: ['remote', 'set-url', 'origin', url],
      workingDirectory: repositoryPath,
    );
  }

  /// Acquires the git cache lock, cleans stale pack temp files, then runs
  /// [cloneAction] before releasing the lock.
  Future<T> withPreparedGitCacheForClone<T>(
    Future<T> Function() cloneAction,
  ) {
    return _withGitCacheLock(() async {
      if (await _hasManagedCache(Directory(context.gitCachePath))) {
        _cleanupStaleGitCachePackTemps();
      }

      return cloneAction();
    });
  }

  Future<bool> removeLocalMirror({
    bool requireSuccess = false,
    void Function(FileSystemException error)? onFinalError,
  }) {
    return _withGitCacheLock(() async {
      final cacheDir = Directory(context.gitCachePath);
      await _prepareForCacheRemoval(cacheDir);

      return deleteDirectoryWithRetry(
        cacheDir,
        requireSuccess: requireSuccess,
        onFinalError: onFinalError ??
            (error) {
              logger.warn(
                'Unable to delete local git cache at ${cacheDir.path}: ${error.message}',
              );
            },
      );
    });
  }

  Future<bool> isGitReference(String version) async {
    final references = await _fetchGitReferences();

    return references.any((reference) => reference.name == version);
  }

  /// Only repair or clean up an SDK in its own cache slot with a matching
  /// local origin. Neither a version file nor a directory name proves ownership.
  Future<bool> isManagedSdk(CacheFlutterVersion version) async {
    if (version.isCustom) {
      return false;
    }

    try {
      final slot = get<CacheService>().getVersionCacheDir(version);
      final gitDir = path.join(slot.path, '.git');
      if (!path.equals(slot.path, version.directory) ||
          !path.isWithin(context.versionsCachePath, slot.path)) {
        return false;
      }
      for (final dir in [
        context.versionsCachePath,
        slot.parent.path,
        slot.path,
        gitDir,
      ]) {
        if (FileSystemEntity.typeSync(dir, followLinks: false) !=
            FileSystemEntityType.directory) {
          return false;
        }
      }
      // A move can break relative alternates immediately. Even absolute
      // alternates can strand a backup when the Git cache is replaced.
      // Leave shared object stores and linked worktrees in place.
      for (final name in [
        'worktrees',
        'commondir',
        path.join('objects', 'info', 'alternates'),
      ]) {
        if (FileSystemEntity.typeSync(path.join(gitDir, name),
                followLinks: false) !=
            FileSystemEntityType.notFound) {
          return false;
        }
      }
      if (FileSystemEntity.typeSync(path.join(gitDir, 'config'),
              followLinks: false) !=
          FileSystemEntityType.file) {
        return false;
      }
      final expected = version.fromFork
          ? context.getForkUrl(version.fork!)
          : context.flutterUrl;
      final result = await get<ProcessService>().run(
        'git',
        args: ['rev-parse', '--show-toplevel'],
        workingDirectory: slot.path,
      );
      if (!FileSystemEntity.identicalSync(
          (result.stdout as String).trimRight(), slot.path)) {
        return false;
      }
      return await _matchesLocalOrigin(slot.path, expected);
    } on Exception {
      return false;
    }
  }

  Future<bool> _matchesLocalOrigin(String directory, String expected) async {
    final origin = await get<ProcessService>().run(
      'git',
      args: [
        'config',
        '--local',
        '--no-includes',
        '--null',
        '--get-all',
        'remote.origin.url'
      ],
      workingDirectory: directory,
    );
    return expected.isNotEmpty && origin.stdout == '$expected\x00';
  }

  // Release tags can outlive the branches they were built from. Only use
  // them as evidence of recoverable history when the local mirror still
  // holds the same refs and objects. Never fetch during a cleanup preview.
  Future<bool> _mirrorHasSdkTags(CacheFlutterVersion sdk) async {
    final mirror = Directory(context.gitCachePath);
    if (sdk.fromFork ||
        !context.gitCache ||
        FileSystemEntity.typeSync(mirror.path, followLinks: false) !=
            FileSystemEntityType.directory ||
        !await _isBareRepository(mirror.path) ||
        !await _matchesLocalOrigin(mirror.path, context.flutterUrl)) {
      return false;
    }

    Future<Set<String>> tags(String directory) async {
      final result = await get<ProcessService>().run(
        'git',
        args: [
          'for-each-ref',
          '--format=%(objecttype) %(objectname) %(refname)',
          'refs/tags'
        ],
        workingDirectory: directory,
      );
      return (result.stdout as String)
          .split('\n')
          .where((s) => s.isNotEmpty)
          .toSet();
    }

    final expected = await tags(sdk.directory);
    return expected.isNotEmpty &&
        (await tags(mirror.path)).containsAll(expected);
  }

  /// Bulk removal needs stronger evidence than a matching origin. A clean
  /// index alone misses local branches, detached commits and stashes.
  Future<bool> canRemoveSdk(CacheFlutterVersion version) async {
    if (!await isManagedSdk(version)) return false;
    final git = get<ProcessService>();
    try {
      final status = await git.run('git',
          args: [
            '--no-optional-locks',
            'status',
            '--porcelain',
            '--untracked-files=normal',
            '--ignore-submodules=none'
          ],
          workingDirectory: version.directory);
      if ((status.stdout as String).isNotEmpty) return false;
      Future<bool> hasLocalCommits({bool includeTags = false}) async {
        final result = await git.run('git',
            args: [
              'rev-list',
              '--max-count=1',
              'HEAD',
              '--all',
              '--not',
              '--remotes=origin',
              if (includeTags) '--tags'
            ],
            workingDirectory: version.directory);
        return (result.stdout as String).isNotEmpty;
      }

      if (!await hasLocalCommits()) return true;
      return !await hasLocalCommits(includeTags: true) &&
          await _mirrorHasSdkTags(version);
    } on Exception {
      return false;
    }
  }

  /// Verifies [path] is the root of a git working tree.
  ///
  /// Replaces the validation `GitDir.fromExisting` performed for the call
  /// sites converted to [ProcessService]: without it, running a mutating
  /// git command in a directory that is not a repository root would let
  /// repository discovery walk up and target an ancestor repository.
  Future<void> verifyWorkingTreeRoot(String path) async {
    final result = await get<ProcessService>().run(
      'git',
      args: ['rev-parse', '--git-dir'],
      workingDirectory: path,
    );
    if ((result.stdout as String).trim() != '.git') {
      throw AppException(
        'Directory $path is not the root of a git repository.',
      );
    }
  }

  /// Resets to specific reference
  Future<void> resetHard(String path, String reference) async {
    await verifyWorkingTreeRoot(path);
    await get<ProcessService>().run(
      'git',
      args: ['reset', '--hard', reference],
      workingDirectory: path,
    );
  }

  Future<void> updateLocalMirror() {
    return _withGitCacheLock(() async {
      final gitCacheDir = Directory(context.gitCachePath);

      var cacheState = await _determineCacheShapeState(gitCacheDir);
      if (cacheState != _GitCacheState.ready) {
        cacheState = await _withConnectivityCheckedState(
          gitCacheDir,
          cacheState,
        );
      }

      switch (cacheState) {
        case _GitCacheState.ready:
          await _refreshExistingGitCache(gitCacheDir);
          break;
        case _GitCacheState.overbroad:
          await _rebuildHeadsTagsGitCache(gitCacheDir);
          break;
        case _GitCacheState.legacy:
          await _migrateCacheCloneToGitCache(gitCacheDir);
          break;
        case _GitCacheState.invalid:
          logger.warn('Git cache is invalid; recreating from scratch...');
          await _createLocalGitCache();
          break;
        case _GitCacheState.missing:
          logger.debug('Git cache not found. Creating heads/tags cache...');
          await _createLocalGitCache();
          break;
      }
    });
  }

  /// Migrates a legacy or overbroad cache to a heads/tags-only bare cache if
  /// present. Does not create or refresh the cache from remote.
  Future<void> ensureBareCacheIfPresent() {
    return _withGitCacheLock(() async {
      final gitCacheDir = Directory(context.gitCachePath);
      if (!gitCacheDir.existsSync()) return;

      final cacheState = await _determineCacheState(gitCacheDir);
      switch (cacheState) {
        case _GitCacheState.ready:
        case _GitCacheState.missing:
          break;
        case _GitCacheState.overbroad:
          await _rebuildHeadsTagsGitCache(gitCacheDir, updateRemote: false);
          break;
        case _GitCacheState.legacy:
          await _migrateCacheCloneToGitCache(gitCacheDir, updateRemote: false);
          break;
        case _GitCacheState.invalid:
          // Defer handling to install/update workflows to avoid heavy work here.
          logger.debug(
            'Git cache is invalid; skipping migration. It will be recreated on next install.',
          );
          break;
      }
    });
  }

  /// Returns the branch name for a cached [version].
  Future<String?> getBranch(String version) async {
    final gitDir = await _resolveGitDir(version);
    final result = await gitDir.currentBranch();

    return result.branchName;
  }

  /// Returns the exact tag for a cached [version], or null if none matches.
  Future<String?> getTag(String version) async {
    final gitDir = await _resolveGitDir(version);

    try {
      final pr = await gitDir.runCommand([
        'describe',
        '--tags',
        '--exact-match',
      ]);

      return (pr.stdout as String).trim();
    } on ProcessException catch (e) {
      if (e.message.toLowerCase().contains('no tag exactly matches')) {
        logger.debug('No exact tag match for version "$version".');

        return null;
      }
      logger.err('Failed to get tag for version "$version": ${e.message}');
      rethrow;
    } catch (e) {
      logger.err('Unexpected error getting tag for version "$version": $e');
      rethrow;
    }
  }
}
