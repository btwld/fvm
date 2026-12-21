import 'dart:io';

import 'package:fvm/src/models/flutter_version_model.dart';
import 'package:fvm/src/services/cache_service.dart';
import 'package:fvm/src/services/flutter_service.dart';
import 'package:fvm/src/services/project_service.dart';
import 'package:fvm/src/services/releases_service/releases_client.dart';
import 'package:fvm/src/utils/helpers.dart';
import 'package:io/io.dart';
import 'package:test/test.dart';

import '../testing_utils.dart';

void main() {
  // Define variables we'll use across tests
  late TestCommandRunner testRunner;
  const channel = 'stable'; // Set your desired channel

  setUp(() {
    testRunner = TestFactory.fastCommandRunner();
  });

  // Tests for Flutter commands
  group('Flutter command:', () {
    // Test 1: On cache version
    test('On cache version', () async {
      // Run the command to use a specific channel
      // Use --force to bypass project verification prompt
      await testRunner.run(['fvm', 'use', channel, '--force']);

      // Get project and cache version
      final project = testRunner.context.get<ProjectService>().findAncestor();
      final cacheVersion = testRunner.context.get<CacheService>().getVersion(
            FlutterVersion.parse(channel),
          );

      // Assertions on project version
      expect(project.pinnedVersion?.name, channel);

      // Assertions on cache version
      expect(
        cacheVersion?.isNotSetup,
        false,
        reason: 'Version should be setup',
      );
      expect(
        cacheVersion?.isChannel,
        true,
        reason: 'Version should be channel',
      );
      expect(
        cacheVersion?.flutterSdkVersion,
        isNotNull,
        reason: 'Version should have flutter sdk version',
      );
      expect(
        cacheVersion?.dartSdkVersion,
        isNotNull,
        reason: 'Version should have dart sdk version',
      );

      // Run FVM commands and check exit codes
      final dartVersionExitCode = await testRunner.run([
        'fvm',
        'dart',
        '--version',
      ]);
      final flutterVersionExitCode = await testRunner.run([
        'fvm',
        'flutter',
        '--version',
      ]);

      expect(dartVersionExitCode, ExitCode.success.code);
      expect(flutterVersionExitCode, ExitCode.success.code);

      // Run commands with the specific version and check outputs
      final dartVersionResult = await testRunner.context
          .get<FlutterService>()
          .run('dart', ['--version'], cacheVersion!);

      final flutterVersionResult = await testRunner.context
          .get<FlutterService>()
          .run('flutter', ['--version'], cacheVersion);

      // Extract and verify version information
      final flutterVersion = extractFlutterVersionOutput(
        flutterVersionResult.stdout,
      );
      final dartVersion = extractDartVersionOutput(dartVersionResult.stdout);

      expect(dartVersion, _dartVersion(cacheVersion.dartSdkVersion));
      expect(flutterVersion.channel, channel);
      expect(
        flutterVersion.dartBuildVersion,
        _dartBuildVersion(cacheVersion.dartSdkVersion),
      );
      expect(flutterVersion.flutterVersion, cacheVersion.flutterSdkVersion);
    });

    // Test 2: On global version
    test('On global version', () async {
      final testRunner = TestFactory.commandRunner();
      // This test actually boots the tool, including on Apple Silicon.
      const releaseVersion = '3.38.1';
      const installVersion = '$releaseVersion@stable';

      // Install specific version
      final installed = await testRunner
          .runOrThrow(['fvm', 'install', installVersion, '--setup']);
      expect(installed, ExitCode.success.code);
      final cacheVersion = testRunner.context.get<CacheService>().getVersion(
            FlutterVersion.parse(installVersion),
          );

      // Update environment variables
      final updatedEnvironments = updateEnvironmentVariables([
        cacheVersion!.binPath,
        cacheVersion.dartBinPath,
      ], Platform.environment);

      // Run commands directly with updated environment
      final dartVersionResult = await Process.run(
        'dart',
        ['--version'],
        runInShell: true,
        environment: updatedEnvironments,
      );

      final flutterVersionResult = await Process.run(
        'flutter',
        ['--version'],
        runInShell: true,
        environment: updatedEnvironments,
      );

      expect(dartVersionResult.exitCode, 0,
          reason: dartVersionResult.stderr.toString());
      expect(flutterVersionResult.exitCode, 0,
          reason: flutterVersionResult.stderr.toString());

      // Get release information
      final release = await testRunner.context
          .get<FlutterReleaseClient>()
          .getReleaseByVersion(releaseVersion);

      // Extract version information
      final dartVersionOut = dartVersionResult.stdout.toString().isEmpty
          ? dartVersionResult.stderr
          : dartVersionResult.stdout;

      final flutterVersion = extractFlutterVersionOutput(
        flutterVersionResult.stdout,
      );
      final dartVersion = extractDartVersionOutput(dartVersionOut);
      final expectedChannel =
          release?.channel.name ?? cacheVersion.releaseChannel?.name;
      final parsedChannel = flutterVersion.channel;

      // Verify version information
      expect(dartVersion, _dartVersion(cacheVersion.dartSdkVersion));
      expect(parsedChannel, isNotEmpty);
      expect(isFlutterChannel(parsedChannel!), isTrue);
      if (expectedChannel != null) {
        expect(parsedChannel, expectedChannel);
      }
      expect(
        flutterVersion.dartBuildVersion,
        _dartBuildVersion(cacheVersion.dartSdkVersion),
      );
      expect(flutterVersion.flutterVersion, cacheVersion.flutterSdkVersion);
    }, tags: ['sdk']);

    // Test 3: Exec command
    test('Exec command', () async {
      final versionNumber = "3.10.5";

      // Pin the fixture so exec cannot fall back to Flutter on the host PATH.
      await testRunner.runOrThrow(['fvm', 'use', versionNumber, '--force']);
      final cacheVersion = testRunner.context.get<CacheService>().getVersion(
            FlutterVersion.parse(versionNumber),
          );

      expect(cacheVersion, isNotNull);

      // Run exec command and check exit code
      final exitCode = await testRunner.runOrThrow([
        'fvm',
        'exec',
        'flutter',
        '--version',
      ]);
      expect(exitCode, ExitCode.success.code);
      final flutter =
          testRunner.context.get<FlutterService>() as FakeFlutterService;
      expect(flutter.runCalls.last.version, versionNumber);

      // Test usage error
      final usageExitCode = await testRunner.run(['fvm', 'exec']);
      expect(usageExitCode, ExitCode.usage.code);

      // Run commands with the version
      final flutterVersionResult = await testRunner.context
          .get<FlutterService>()
          .run('flutter', ['--version'], cacheVersion!);

      final dartVersionResult = await testRunner.context
          .get<FlutterService>()
          .run('dart', ['--version'], cacheVersion);

      // Extract and verify version information
      final flutterVersion = extractFlutterVersionOutput(
        flutterVersionResult.stdout,
      );
      final dartVersion = extractDartVersionOutput(dartVersionResult.stdout);

      final release = await testRunner.context
          .get<FlutterReleaseClient>()
          .getReleaseByVersion(versionNumber);

      expect(dartVersion, _dartVersion(cacheVersion.dartSdkVersion));
      expect(flutterVersion.channel, release!.channel.name);
      expect(
        flutterVersion.dartBuildVersion,
        _dartBuildVersion(cacheVersion.dartSdkVersion),
      );
      expect(flutterVersion.flutterVersion, cacheVersion.flutterSdkVersion);
    });
  });
}

String _dartVersion(String? dartSdkVersion) {
  return dartSdkVersion?.split(' ').first ?? '';
}

String _dartBuildVersion(String? dartSdkVersion) {
  final value = dartSdkVersion ?? '';
  final buildMatch = RegExp(r'\(build ([^)]+)\)').firstMatch(value);

  return buildMatch?.group(1) ?? _dartVersion(value);
}
