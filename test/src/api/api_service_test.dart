import 'dart:convert';
import 'dart:io';

import 'package:fvm/fvm.dart';
import 'package:fvm/src/api/api_service.dart';
import 'package:fvm/src/api/models/json_response.dart';
import 'package:fvm/src/services/flutter_service.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import '../../mocks.dart';
import '../../testing_utils.dart';

void main() {
  late FvmContext context;

  setUpAll(() {
    // Register any custom fallbacks for mocktail
    registerFallbackValue(MockFvmDirectory());
  });

  setUp(() {
    // Initialize all mocks

    context = TestFactory.fastContext(
      generators: {ProjectService: (_) => MockProjectService()},
    );
  });

  group('getContext', () {
    FvmContext isolatedContext(AppConfig config) => FvmContext.raw(
          debugLabel: 'private-label',
          workingDirectory: 'project',
          config: config,
          appConfigPath: 'settings',
          environment: const {'CI': 'true', 'TOKEN': 'private-token'},
          generators: {},
        );

    test('compact and pretty JSON expose only the public fields', () {
      final isolated = isolatedContext(
        AppConfig(
          cachePath: 'cache',
          flutterUrl: 'https://private-user@example.com/flutter.git',
          lastUpdateCheck: DateTime.utc(2026),
          forks: {
            const FlutterFork(
                name: 'private-fork', url: 'git@example.com:sdk.git'),
          },
        ),
      );
      final response = ApiService(isolated).getContext();
      final expected = {
        'context': {
          'fvmVersion': isolated.fvmVersion,
          'workingDirectory': 'project',
          'fvmDir': 'cache',
          'gitCachePath': isolated.gitCachePath,
          'globalCacheLink': isolated.globalCacheLink,
          'globalCacheBinPath': isolated.globalCacheBinPath,
          'versionsCachePath': isolated.versionsCachePath,
          'projectsRegistryPath': isolated.projectsRegistryPath,
          'appConfigPath': 'settings',
          'isTest': false,
          'gitCache': false,
          'runPubGetOnSdkChanges': true,
          'lastUpdateCheck': '2026-01-01T00:00:00.000Z',
          'updateCheckDisabled': false,
          'privilegedAccess': true,
          'isCI': true,
          'skipInputRequested': false,
          'skipInput': true,
          'stdinHasTerminal': true,
          'logLevel': 'info',
        },
      };

      for (final json in [response.toJson(), response.toPrettyJson()]) {
        expect(jsonDecode(json), expected);
        expect(GetContextResponse.fromJson(json).context, expected['context']);
      }
    });

    test('retains the default remote and omits URL-shaped cache paths', () {
      final isolated = isolatedContext(
        const AppConfig(cachePath: 'https://private-token@example.com/cache'),
      );
      final response = ApiService(isolated).getContext();

      expect(response.context, containsPair('flutterUrl', kDefaultFlutterUrl));
      expect(response.context, containsPair('lastUpdateCheck', null));
      expect(response.context, isNot(contains('fvmDir')));
      expect(response.context, isNot(contains('versionsCachePath')));
      expect(response.toJson(), isNot(contains('private-token')));
    });
  });

  group('getProject', () {
    test('returns project for null directory', () {
      // Set up
      final mockProject = MockProject();
      when(
        () => context.get<ProjectService>().findAncestor(directory: null),
      ).thenReturn(mockProject);

      // Execute
      final result = context.get<ApiService>().getProject();

      // Verify
      expect(result, isA<GetProjectResponse>());
      expect(result.project, equals(mockProject));
      verify(
        () => context.get<ProjectService>().findAncestor(directory: null),
      ).called(1);
    });

    test('returns project for specified directory', () {
      // Set up
      final directory = Directory('/test/path');
      final mockProject = MockProject();
      when(
        () => context.get<ProjectService>().findAncestor(directory: directory),
      ).thenReturn(mockProject);

      // Execute
      final result = context.get<ApiService>().getProject(directory);

      // Verify
      expect(result, isA<GetProjectResponse>());
      expect(result.project, equals(mockProject));
      verify(
        () => context.get<ProjectService>().findAncestor(directory: directory),
      ).called(1);
    });
  });

  group('getCachedVersions', () {
    setUp(() {
      // Usage reporting folds in the current project, so the mock has to
      // answer the ancestor lookup. An unconfigured project contributes none.
      when(
        () => context.get<ProjectService>().findAncestor(directory: null),
      ).thenReturn(
        Project(config: null, path: createTempDir('api').path, pubspec: null),
      );
    });

    test('returns versions with directories', () async {
      await context.get<FlutterService>().install(FlutterVersion.parse('beta'));

      await context.get<FlutterService>().install(
            FlutterVersion.parse('stable'),
          );

      final stableDir = context.get<CacheService>().getVersionCacheDir(
            FlutterVersion.parse('stable'),
          );
      final flutter3Dir = context.get<CacheService>().getVersionCacheDir(
            FlutterVersion.parse('beta'),
          );

      // Verify directories exist instead of checking sizes
      expect(
        stableDir.existsSync(),
        isTrue,
        reason: 'Stable directory should exist',
      );
      expect(
        flutter3Dir.existsSync(),
        isTrue,
        reason: 'Beta directory should exist',
      );

      final cachedVersionsResponse =
          await context.get<CacheService>().getAllVersions();

      // Execute
      final result = await context.get<ApiService>().getCachedVersions();

      // Verify
      expect(result, isA<GetCacheVersionsResponse>());
      expect(result.versions, equals(cachedVersionsResponse));
      // Only check that the size format is correct, not the exact value
      expect(result.size, matches(RegExp(r'^\d+(\.\d+)? [KMGT]?B$')));
    });

    test(
      'returns versions without size calculation when skipCacheSizeCalculation is true',
      () async {
        await context.get<FlutterService>().install(
              FlutterVersion.parse('3.0.0'),
            );

        await context.get<FlutterService>().install(
              FlutterVersion.parse('stable'),
            );

        final cachedVersionsResponse =
            await context.get<CacheService>().getAllVersions();

        // Execute
        final result = await context.get<ApiService>().getCachedVersions(
              skipCacheSizeCalculation: true,
            );

        // Verify
        expect(result, isA<GetCacheVersionsResponse>());
        expect(result.versions, equals(cachedVersionsResponse));
        expect(result.size, equals(formatFriendlyBytes(0)));
      },
    );
  });

  group('getReleases', () {
    late FlutterReleasesResponse releasesResponse;

    setUp(() async {
      releasesResponse =
          await context.get<FlutterReleaseClient>().fetchReleases();
    });

    test('returns all releases when no filters applied', () async {
      // Execute
      final result = await context.get<ApiService>().getReleases();

      // Verify
      expect(result, isA<GetReleasesResponse>());
      expect(result.versions, equals(releasesResponse.versions));
      expect(result.channels, equals(releasesResponse.channels));
    });

    test('returns limited releases when limit is specified', () async {
      // Execute
      final result = await context.get<ApiService>().getReleases(limit: 2);

      // Verify
      expect(result, isA<GetReleasesResponse>());
      expect(result.versions.length, equals(2));
      expect(result.channels, equals(releasesResponse.channels));
    });

    test('returns filtered releases when channel is specified', () async {
      // Execute
      final result = await context.get<ApiService>().getReleases(
            channelName: 'stable',
          );

      // Verify
      expect(result, isA<GetReleasesResponse>());
      expect(result.versions.every((v) => v.channel.name == 'stable'), isTrue);
      expect(result.channels, equals(releasesResponse.channels));
    });

    test(
      'returns limited and filtered releases when both limit and channel specified',
      () async {
        // Execute
        final result = await context.get<ApiService>().getReleases(
              limit: 1,
              channelName: 'stable',
            );

        // Verify
        expect(result, isA<GetReleasesResponse>());
        expect(result.versions.length, equals(1));
        expect(result.versions.first.channel.name, equals('stable'));
        expect(result.channels, equals(releasesResponse.channels));
      },
    );
  });
}
