import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:fvm/fvm.dart';
import 'package:fvm/src/runner.dart';
import 'package:fvm/src/services/flutter_service.dart';
import 'package:fvm/src/services/git_service.dart';
import 'package:io/io.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'testing_helpers/fake_flutter_release_client.dart';
import 'testing_helpers/fake_flutter_service.dart';
import 'testing_helpers/fake_git_service.dart';

export 'testing_helpers/fake_flutter_release_client.dart';
export 'testing_helpers/fake_flutter_sdk_fixture.dart';
export 'testing_helpers/fake_flutter_service.dart';
export 'testing_helpers/fake_git_service.dart';

class TestCommandRunner extends FvmCommandRunner {
  TestCommandRunner(super.context);

  @override
  Future<int> run(Iterable<String> args) async {
    final firstArg = args.first;
    if (firstArg != 'fvm') throw Exception('Include fvm in command');

    final updatedArgs = args.skip(1).toList();

    assert(
      context.isTest == true,
      'Controller must be created with isTest: true',
    );

    return super.run(updatedArgs);
  }

  Future<int> runOrThrow(Iterable<String> args) async {
    final updatedArgs = args.skip(1).toList();
    return await runCommand(parse(updatedArgs)) ?? ExitCode.success.code;
  }
}

const _kTempTestDirPrefix = 'TEST_DIR_';
const _kManagedTempRootPrefix = '${_kTempTestDirPrefix}fvm_';
const _kManagedTempRootMarker = '.fvm_test_temp_root.json';
const _kLegacySystemTempStaleAge = Duration(hours: 4);

final _testTempDirectoryManager = _TestTempDirectoryManager();

Directory createTempDir([String prefix = '']) {
  return _testTempDirectoryManager.create(prefix);
}

int cleanUpStaleFvmTestTempDirs({
  Directory? tempRoot,
  Directory? currentRoot,
  DateTime? createdBefore,
}) {
  return _TestTempDirectoryManager.cleanUpStale(
    tempRoot: tempRoot,
    currentRoot: currentRoot,
    createdBefore: createdBefore,
  );
}

class _TestTempDirectoryManager {
  final DateTime _createdAt = DateTime.now();

  Directory? _root;
  bool _staleDirsCleaned = false;

  Directory create(String prefix) {
    final root = _ensureRoot();
    final dir = root.createTempSync(_childPrefix(prefix));
    _registerCleanup(() => _tryDeleteDirectory(dir));

    return dir;
  }

  static int cleanUpStale({
    Directory? tempRoot,
    Directory? currentRoot,
    DateTime? createdBefore,
  }) {
    final root = tempRoot ?? Directory.systemTemp;
    if (!root.existsSync()) return 0;

    var removed = 0;
    final cutoff = createdBefore ?? DateTime.now();

    for (final entity in root.listSync(followLinks: false)) {
      if (entity is! Directory) continue;
      if (!_isOwnedTestTempDir(root, entity)) continue;
      if (currentRoot != null && p.equals(entity.path, currentRoot.path)) {
        continue;
      }
      if (_isActiveManagedRoot(entity)) continue;

      final DateTime modified;
      try {
        modified = entity.statSync().modified;
      } on FileSystemException {
        continue;
      }
      if (!modified.isBefore(cutoff)) continue;

      if (_tryDeleteDirectory(entity)) {
        removed++;
      }
    }

    return removed;
  }

  Directory _ensureRoot() {
    final currentRoot = _root;
    if (currentRoot != null && currentRoot.existsSync()) return currentRoot;

    final tempRoot = _sharedTempDir;
    tempRoot.createSync(recursive: true);

    final root = tempRoot.createTempSync(_kManagedTempRootPrefix);
    _root = root;
    _writeMarker(root);
    _registerCleanup(() {
      _tryDeleteDirectory(root);
      if (_root != null && p.equals(_root!.path, root.path)) {
        _root = null;
      }
    });

    if (!_staleDirsCleaned) {
      _staleDirsCleaned = true;
      cleanUpStale(
        tempRoot: tempRoot,
        currentRoot: root,
        createdBefore: _createdAt,
      );
      cleanUpStale(
        tempRoot: Directory.systemTemp,
        // Legacy TEST_DIR_* roots have no marker file, so give active old-style
        // test runs a grace period before reaping their directories.
        createdBefore: _createdAt.subtract(_kLegacySystemTempStaleAge),
      );
    }

    return root;
  }

  void _registerCleanup(void Function() callback) {
    try {
      addTearDown(callback);
    } on StateError {
      tearDownAll(callback);
    }
  }

  void _writeMarker(Directory root) {
    final marker = File(p.join(root.path, _kManagedTempRootMarker));
    marker.writeAsStringSync(
      jsonEncode({
        'pid': pid,
        'createdAt': DateTime.now().toUtc().toIso8601String(),
      }),
    );
  }

  static String _childPrefix(String prefix) {
    final rawPrefix = prefix.isEmpty ? 'dir' : prefix;
    final safePrefix = rawPrefix.replaceAll(RegExp(r'[^A-Za-z0-9_.-]'), '_');

    return '${safePrefix}_';
  }

  static bool _isOwnedTestTempDir(Directory tempRoot, Directory dir) {
    final rootPath = p.normalize(tempRoot.path);
    final dirPath = p.normalize(dir.path);
    final name = p.basename(dirPath);

    return name.startsWith(_kTempTestDirPrefix) &&
        p.equals(p.dirname(dirPath), rootPath);
  }

  static bool _isActiveManagedRoot(Directory dir) {
    final marker = File(p.join(dir.path, _kManagedTempRootMarker));
    if (!marker.existsSync()) return false;

    try {
      final decoded = jsonDecode(marker.readAsStringSync());
      if (decoded is! Map<String, dynamic>) return false;
      final ownerPid = decoded['pid'];
      final ownerPidValue =
          ownerPid is int ? ownerPid : int.tryParse(ownerPid?.toString() ?? '');
      if (ownerPidValue == null) return false;

      return _isProcessAlive(ownerPidValue);
    } on FormatException {
      return false;
    } on FileSystemException {
      return false;
    }
  }

  static bool _isProcessAlive(int ownerPid) {
    if (ownerPid == pid) return true;
    if (Platform.isWindows) return true;

    final result = Process.runSync('kill', ['-0', '$ownerPid']);

    return result.exitCode == 0;
  }

  static bool _tryDeleteDirectory(Directory dir) {
    if (!dir.existsSync()) return true;

    try {
      dir.deleteSync(recursive: true);

      return true;
    } on FileSystemException {
      return false;
    }
  }
}

File createPubspecYaml(
  Directory directory, {
  String? name,
  String? sdkConstraint,
}) {
  name ??= _generateUuid();

  // environment:
  //  sdk: ">=2.17.0 <4.0.0"

  final file = File(p.join(directory.path, 'pubspec.yaml'));

  final content = StringBuffer();
  content.writeln('name: $name');
  content.writeln('');

  if (sdkConstraint != null) {
    content.writeln('environment:');
    content.writeln(' sdk: "$sdkConstraint"');
  }

  file.writeAsStringSync(content.toString());
  return file;
}

File createProjectConfig(ProjectConfig config, Directory directory) {
  final file = File(p.join(directory.path, '.fvmrc'));
  file.writeAsStringSync(config.toJson());
  return file;
}

/// Creates a temp directory holding a pubspec and an `.fvmrc`, so tests that
/// need several FVM projects do not repeat the three-call setup each time.
Directory createConfiguredProject({
  required String name,
  String flutter = 'stable',
  Map<String, String>? flavors,
}) {
  final directory = createTempDir(name);
  createPubspecYaml(directory, name: name);
  createProjectConfig(
      ProjectConfig(flutter: flutter, flavors: flavors), directory);

  return directory;
}

String _generateUuid() {
  final random = Random();
  const hexDigits = '0123456789abcdef';
  final uuid = List.filled(36, '', growable: false);

  for (var i = 0; i < 36; i++) {
    if (i == 8 || i == 13 || i == 18 || i == 23) {
      uuid[i] = '-';
    } else if (i == 14) {
      uuid[i] = '4';
    } else if (i == 19) {
      uuid[i] = hexDigits[(random.nextInt(4) + 8)];
    } else {
      uuid[i] = hexDigits[random.nextInt(16)];
    }
  }

  return uuid.join();
}

String _replaceTempDirectory(String path) {
  return path.substring(
    path.indexOf(_kTempTestDirPrefix) + _kTempTestDirPrefix.length,
  );
}

Matcher isProjectMatcher({
  Directory? expectedDirectory,
  bool hasConfig = true,
}) =>
    _ProjectHasConfigMatcher(
      expectedDirectory: expectedDirectory,
      hasConfig: hasConfig,
    );

class _ProjectHasConfigMatcher extends Matcher {
  final Directory? _expectedDirectory;

  final bool _hasConfig;
  _ProjectHasConfigMatcher({
    Directory? expectedDirectory,
    required bool hasConfig,
  })  : _expectedDirectory = expectedDirectory,
        _hasConfig = hasConfig;

  String? get expectedConfigPath => p.join(_expectedDirectory!.path, '.fvmrc');

  @override
  bool matches(item, Map matchState) {
    if (item is! Project) return false;
    if (!item.hasConfig && _hasConfig == true) return false;
    if (item.hasConfig && _hasConfig == false) return false;

    if (expectedConfigPath != null) {
      if (item.configPath != expectedConfigPath) {
        matchState['expected'] = expectedConfigPath;
        matchState['found'] = item.configPath;
        return false;
      }
    }
    if (_hasConfig == false) {
      if (File(item.configPath).existsSync()) {
        matchState['expected'] = 'no config file';
        matchState['found'] = 'has config file';
        return false;
      }
    }
    if (_hasConfig == true) {
      if (!File(item.configPath).existsSync()) {
        matchState['expected'] = 'has config file';
        matchState['found'] = 'no config file';
        return false;
      }
    }
    return true;
  }

  @override
  Description describe(Description description) {
    if (expectedConfigPath != null) {
      return description.add(
        'a Project with config at "${_replaceTempDirectory(expectedConfigPath!)}"',
      );
    }
    return description.add('a Project with a valid config');
  }

  @override
  Description describeMismatch(
    item,
    Description mismatchDescription,
    Map matchState,
    bool verbose,
  ) {
    if (item is! Project) {
      return mismatchDescription.add('is not a Project');
    }
    if (!item.hasConfig) {
      return mismatchDescription.add('does not have a config');
    }
    if (expectedConfigPath != null && item.configPath != expectedConfigPath) {
      return mismatchDescription.add(
        'has config at "${_replaceTempDirectory(item.configPath)}" instead of "${_replaceTempDirectory(matchState['expected'] as String)}"',
      );
    }
    final configFileExists = File(item.configPath).existsSync();
    if (_hasConfig == true && !configFileExists) {
      return mismatchDescription.add('config file does not exist');
    }
    if (_hasConfig == false && configFileExists) {
      return mismatchDescription.add('config file exists');
    }

    return mismatchDescription;
  }
}

class TestFactory {
  const TestFactory._();

  static TestCommandRunner commandRunner({FvmContext? context}) {
    return TestCommandRunner(context ?? TestFactory.context());
  }

  static TestCommandRunner fastCommandRunner({FvmContext? context}) {
    return TestCommandRunner(context ?? TestFactory.fastContext());
  }

  static FvmContext fastContext({
    String? debugLabel,
    bool? privilegedAccess,
    Map<Type, Generator>? generators,
    bool? skipInput,
    bool? stdinHasTerminal,
    Map<String, String>? environmentOverrides,
    String? workingDirectoryOverride,
    String? appConfigPath,
  }) {
    return context(
      debugLabel: debugLabel,
      privilegedAccess: privilegedAccess,
      skipInput: skipInput,
      stdinHasTerminal: stdinHasTerminal,
      environmentOverrides: environmentOverrides,
      workingDirectoryOverride: workingDirectoryOverride,
      appConfigPath: appConfigPath,
      generators: {
        FlutterService: (context) => FakeFlutterService(context),
        FlutterReleaseClient: (context) => FakeFlutterReleaseClient(context),
        GitService: (context) => FakeGitService(context),
        ...?generators,
      },
    );
  }

  static FvmContext context({
    String? debugLabel,
    bool? privilegedAccess,
    Map<Type, Generator>? generators,
    bool? skipInput,
    bool? stdinHasTerminal,
    Map<String, String>? environmentOverrides,
    String? workingDirectoryOverride,
    String? appConfigPath,
  }) {
    debugLabel ??= _generateUuid();

    final contextRoot = createTempDir(debugLabel);
    final cacheDir = Directory(p.join(contextRoot.path, 'cache'))
      ..createSync(recursive: true);
    final configFilePath =
        appConfigPath ?? p.join(contextRoot.path, 'config', kFvmConfigFileName);
    final workingDir = Directory(p.join(contextRoot.path, 'workspace'))
      ..createSync(recursive: true);

    final globalConfig = LocalAppConfig.read(path: configFilePath);

    final config = AppConfig(
      cachePath: cacheDir.path,
      gitCachePath: _sharedGitCacheDir.path,
      privilegedAccess: privilegedAccess,
      useGitCache: true,
      forks: globalConfig.forks,
    );

    final testContext = FvmContext.create(
      debugLabel: debugLabel,
      configOverrides: config,
      logLevel: Level.verbose,
      workingDirectoryOverride: workingDirectoryOverride ?? workingDir.path,
      appConfigPath: configFilePath,
      isTest: true,
      skipInput: skipInput ?? false,
      stdinHasTerminal: stdinHasTerminal,
      environmentOverrides: environmentOverrides,
      generatorsOverride: {FlutterService: _mockFlutterService, ...?generators},
    );

    return testContext;
  }

  static MockFlutterService _mockFlutterService(FvmContext context) {
    return MockFlutterService(context);
  }
}

Future<List<String>> runnerZoned(
  FvmCommandRunner runner,
  List<String> args,
) async {
  final printed = <String>[];
  await runZoned(
    () async {
      await runner.run(args);
    },
    zoneSpecification: ZoneSpecification(
      print: (_, __, ___, String message) {
        printed.add(message);
      },
    ),
  );
  return printed;
}

class _IsExpectedJson extends Matcher {
  final String expected;

  _IsExpectedJson(this.expected);

  @override
  bool matches(item, Map matchState) {
    try {
      String jsonString;
      if (item is List<String>) {
        jsonString = item.join();
      } else {
        jsonString = item;
      }
      final decoded = jsonDecode(jsonString);

      final expectedDecoded = jsonDecode(expected);
      expect(decoded, equals(expectedDecoded));
      return true;
    } catch (e) {
      return false;
    }
  }

  @override
  Description describe(Description description) {
    return description.add(expected);
  }
}

Matcher isExpectedJson(String expected) {
  return _IsExpectedJson(expected);
}

class TempDirectoryTracker {
  final _dirs = <Directory>[];

  Directory create() {
    final dir = createTempDir();
    _dirs.add(dir);
    return dir;
  }

  void cleanUp() {
    for (final dir in _dirs) {
      _TestTempDirectoryManager._tryDeleteDirectory(dir);
    }
    _dirs.clear();
  }
}

Future<ProcessResult> runGitCommand(
  List<String> args, {
  String? workingDirectory,
}) async {
  final result = await Process.run(
    'git',
    args,
    workingDirectory: workingDirectory,
    runInShell: true,
  );

  if (result.exitCode != ExitCode.success.code) {
    throw ProcessException(
      'git',
      args,
      (result.stderr ?? result.stdout).toString(),
      result.exitCode,
    );
  }

  return result;
}

Future<Directory> createLocalRemoteRepository({
  required Directory root,
  String name = 'remote',
  String branch = 'master',
}) async {
  final remoteDir = Directory(p.join(root.path, '$name.git'));
  if (!remoteDir.existsSync()) {
    remoteDir.createSync(recursive: true);
  }

  await runGitCommand(['init', '--bare', remoteDir.path]);

  final seedDir = Directory(p.join(root.path, '${name}_seed'));
  seedDir.createSync(recursive: true);

  try {
    await runGitCommand(['init'], workingDirectory: seedDir.path);
    await runGitCommand([
      'config',
      'user.email',
      'tests@fvm.app',
    ], workingDirectory: seedDir.path);
    await runGitCommand([
      'config',
      'user.name',
      'FVM Tests',
    ], workingDirectory: seedDir.path);
    File(p.join(seedDir.path, 'README.md')).writeAsStringSync('seed data');
    await runGitCommand(['add', '.'], workingDirectory: seedDir.path);
    await runGitCommand([
      'commit',
      '-m',
      'seed',
    ], workingDirectory: seedDir.path);
    await runGitCommand([
      'branch',
      '-M',
      branch,
    ], workingDirectory: seedDir.path);
    await runGitCommand([
      'remote',
      'add',
      'origin',
      remoteDir.path,
    ], workingDirectory: seedDir.path);
    await runGitCommand([
      'push',
      'origin',
      branch,
    ], workingDirectory: seedDir.path);
  } finally {
    if (seedDir.existsSync()) {
      seedDir.deleteSync(recursive: true);
    }
  }

  return remoteDir;
}

Future<bool> isBareGitRepository(String repoPath) async {
  final result = await runGitCommand([
    'rev-parse',
    '--is-bare-repository',
  ], workingDirectory: repoPath);

  return result.stdout.toString().trim() == 'true';
}

class MockFlutterService extends FlutterService {
  MockFlutterService(super.context) {
    if (!_sharedTestFvmDir.existsSync()) {
      _sharedTestFvmDir.createSync(recursive: true);
    }
  }
}

final _sharedTestFvmDir = Directory(p.join(kUserHome, 'fvm_test_cache'));
final _sharedTempDir = Directory(p.join(_sharedTestFvmDir.path, 'tmp'));
final _sharedGitCacheDir = Directory(
  p.join(_sharedTestFvmDir.path, 'gitcache'),
);
