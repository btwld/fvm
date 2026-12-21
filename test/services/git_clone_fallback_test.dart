@Tags(['git'])
import 'dart:io';

import 'package:fvm/src/models/config_model.dart';
import 'package:fvm/src/services/git_service.dart';
import 'package:fvm/src/utils/context.dart';
import 'package:fvm/src/utils/exceptions.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../testing_utils.dart';

Future<List<String>> _gitRefs(String repoPath) async {
  final result = await runGitCommand(
    ['for-each-ref', '--format=%(refname)'],
    workingDirectory: repoPath,
  );

  return result.stdout
      .toString()
      .split('\n')
      .map((line) => line.trim())
      .where((line) => line.isNotEmpty)
      .toList();
}

void main() {
  group('Git cache auto-migration', () {
    late Directory tempDir;
    late Directory remoteDir;
    late FvmContext context;
    late GitService gitService;

    setUp(() async {
      tempDir = createTempDir('fvm_git_cache_test');

      remoteDir = await createLocalRemoteRepository(
        root: tempDir,
        name: 'flutter_remote',
      );

      context = FvmContext.create(
        isTest: true,
        configOverrides: AppConfig(
          cachePath: p.join(tempDir.path, '.fvm'),
          gitCachePath: p.join(tempDir.path, 'cache.git'),
          flutterUrl: Uri.file(remoteDir.path).toString(),
          useGitCache: true,
        ),
      );

      gitService = GitService(context);
    });

    tearDown(() {
      if (tempDir.existsSync()) {
        tempDir.deleteSync(recursive: true);
      }
    });

    test('migrates working-tree cache to heads/tags cache and dissociates SDK',
        () async {
      Directory(context.gitCachePath).parent.createSync(recursive: true);
      await runGitCommand(['clone', remoteDir.path, context.gitCachePath]);

      final versionDir = Directory(p.join(context.versionsCachePath, 'master'));
      versionDir.parent.createSync(recursive: true);

      await runGitCommand([
        'clone',
        '--reference',
        context.gitCachePath,
        remoteDir.path,
        versionDir.path,
      ]);

      File(p.join(versionDir.path, 'version')).writeAsStringSync('master');

      final alternatesFile = File(
        p.join(versionDir.path, '.git', 'objects', 'info', 'alternates'),
      );
      expect(alternatesFile.existsSync(), isTrue);

      await gitService.updateLocalMirror();

      // After migration, the cache should be bare
      expect(await isBareGitRepository(context.gitCachePath), isTrue);

      final refs = await _gitRefs(context.gitCachePath);
      expect(
        refs.every(
          (ref) =>
              ref.startsWith('refs/heads/') || ref.startsWith('refs/tags/'),
        ),
        isTrue,
      );

      // FVM-owned alternates are removed after objects are repacked locally.
      expect(alternatesFile.existsSync(), isFalse);
      await runGitCommand(
        ['fsck', '--connectivity-only'],
        workingDirectory: versionDir.path,
      );

      final legacyArtifacts = Directory(
        context.gitCachePath,
      ).parent.listSync().where((entity) => entity.path.contains('.legacy-'));
      expect(legacyArtifacts, isEmpty);
    });

    test(
      'does not remove alternates that point outside cache path boundary',
      () async {
        Directory(context.gitCachePath).parent.createSync(recursive: true);
        await runGitCommand(['clone', remoteDir.path, context.gitCachePath]);

        final versionDir = Directory(
          p.join(context.versionsCachePath, 'stable'),
        );
        versionDir.createSync(recursive: true);

        final alternatesFile = File(
          p.join(versionDir.path, '.git', 'objects', 'info', 'alternates'),
        )..createSync(recursive: true);

        final backupObjectsPath = p.join(
          '${context.gitCachePath}.backup-custom',
          'objects',
        );
        alternatesFile.writeAsStringSync('$backupObjectsPath\n');

        File(p.join(versionDir.path, 'version')).writeAsStringSync('stable');

        await gitService.updateLocalMirror();

        expect(
          alternatesFile.readAsStringSync().trim(),
          equals(backupObjectsPath),
        );
      },
    );

    test(
      'removes only FVM-owned entries from multi-line alternates file',
      () async {
        Directory(context.gitCachePath).parent.createSync(recursive: true);
        await runGitCommand(['clone', remoteDir.path, context.gitCachePath]);

        final versionDir = Directory(
          p.join(context.versionsCachePath, 'beta'),
        );
        versionDir.parent.createSync(recursive: true);

        await runGitCommand([
          'clone',
          '--reference',
          context.gitCachePath,
          remoteDir.path,
          versionDir.path,
        ]);

        final externalRepo = Directory(p.join(tempDir.path, 'external.git'));
        await runGitCommand(['init', '--bare', externalRepo.path]);
        final externalObjectsPath = p.join(externalRepo.path, 'objects');

        final alternatesFile = File(
          p.join(
            versionDir.path,
            '.git',
            'objects',
            'info',
            'alternates',
          ),
        );
        final fvmAlternateLine = alternatesFile.readAsStringSync().trim();
        final relativeFvmAlternateLine = p.relative(
          fvmAlternateLine,
          from: p.join(versionDir.path, '.git', 'objects'),
        );
        alternatesFile.writeAsStringSync(
          '$relativeFvmAlternateLine\n$externalObjectsPath\n',
        );

        File(p.join(versionDir.path, 'version')).writeAsStringSync('beta');

        await gitService.updateLocalMirror();

        expect(alternatesFile.existsSync(), isTrue);
        final retainedLines = alternatesFile
            .readAsLinesSync()
            .where((line) => line.trim().isNotEmpty)
            .toList();
        expect(retainedLines, equals([externalObjectsPath]));
        expect(
          retainedLines.any((line) => line.contains(context.gitCachePath)),
          isFalse,
        );
        await runGitCommand(
          ['fsck', '--connectivity-only'],
          workingDirectory: versionDir.path,
        );
      },
    );

    group('dependent SDK preservation', () {
      late Directory sdk;
      late File alternates;
      late String original;
      late List<String> refs;

      setUp(() async {
        await runGitCommand(['clone', remoteDir.path, context.gitCachePath]);
        refs = await _gitRefs(context.gitCachePath);
        sdk = Directory(p.join(context.versionsCachePath, 'beta'));
        sdk.parent.createSync(recursive: true);
        await runGitCommand([
          'clone',
          '--reference',
          context.gitCachePath,
          remoteDir.path,
          sdk.path,
        ]);
        File(p.join(sdk.path, 'version')).writeAsStringSync('beta');
        alternates = File(
          p.join(sdk.path, '.git', 'objects', 'info', 'alternates'),
        );
        // A failed operation should preserve the exact file contents.
        original = alternates.readAsStringSync().trimRight();
        alternates.writeAsStringSync(original);
      });

      Future<void> expectPreserved() async {
        expect(await isBareGitRepository(context.gitCachePath), isFalse);
        expect(await _gitRefs(context.gitCachePath), refs);
        expect(File(p.join(sdk.path, 'version')).readAsStringSync(), 'beta');
        expect(
          tempDir.listSync().whereType<Directory>().where(
                (dir) => dir.path.startsWith('${context.gitCachePath}.'),
              ),
          isEmpty,
        );
      }

      for (final slot in [
        'broken',
        '.fvm-recovery-old/beta',
        'fork/.fvm-recovery-old/beta'
      ]) {
        test('protects an unlisted borrower in $slot', () async {
          final target = p.join(context.versionsCachePath, slot);
          Directory(target).parent.createSync(recursive: true);
          final moved = sdk.renameSync(target);
          if (slot == 'broken') {
            File(p.join(moved.path, 'version')).deleteSync();
          }
          final alternate =
              File(p.join(target, '.git', 'objects', 'info', 'alternates'));
          await expectLater(
            slot == 'broken'
                ? gitService.removeLocalMirror()
                : gitService.updateLocalMirror(),
            throwsA(isA<GitCacheDependentSdkRemovalException>()),
          );
          expect(alternate.readAsStringSync(), original);
          expect(await _gitRefs(context.gitCachePath), refs);
          await runGitCommand(['cat-file', '-e', 'HEAD'],
              workingDirectory: target);
        });
      }

      test('does not mistake a parent repository for the SDK', () async {
        await runGitCommand(['init', sdk.parent.path]);
        File(p.join(sdk.path, '.git', 'HEAD')).deleteSync();
        await expectLater(
          gitService.removeLocalMirror(),
          throwsA(isA<GitCacheDependentSdkRemovalException>()),
        );
        await expectPreserved();
        expect(alternates.readAsStringSync(), original);
      });

      test('blocks explicit mirror removal on failed repack', () async {
        File(p.join(sdk.path, '.git', 'refs', 'heads', 'broken'))
          ..createSync(recursive: true)
          ..writeAsStringSync('1111111111111111111111111111111111111111\n');
        await expectLater(
          gitService.removeLocalMirror(),
          throwsA(isA<GitCacheDependentSdkRemovalException>()
              .having((error) => error.message, 'command', contains('repack'))),
        );
        await expectPreserved();
        expect(alternates.readAsStringSync(), original);
      });

      test('restores alternates when connectivity validation fails', () async {
        await runGitCommand(
          ['config', 'fsck.skipList', 'missing-skip-list'],
          workingDirectory: sdk.path,
        );
        await expectLater(
          gitService.updateLocalMirror(),
          throwsA(isA<GitCacheDependentSdkRemovalException>()
              .having((error) => error.message, 'command', contains('fsck'))),
        );
        await expectPreserved();
        expect(alternates.readAsStringSync(), original);
      });

      test('blocks migration on undecodable alternates', () async {
        const bytes = [0xff, 0xfe];
        alternates.writeAsBytesSync(bytes);
        await expectLater(
          gitService.updateLocalMirror(),
          throwsA(isA<GitCacheDependentSdkRemovalException>()),
        );
        await expectPreserved();
        expect(alternates.readAsBytesSync(), bytes);
      });

      test(
        'cannot assume inaccessible alternates are absent',
        () async {
          final infoDir = alternates.parent.path;
          await Process.run('chmod', ['000', infoDir]);
          try {
            if (alternates.existsSync()) {
              markTestSkipped('Current user can bypass directory permissions');
              return;
            }
            await expectLater(
              gitService.updateLocalMirror(),
              throwsA(isA<GitCacheDependentSdkRemovalException>()),
            );
          } finally {
            await Process.run('chmod', ['700', infoDir]);
          }
          await expectPreserved();
          expect(alternates.readAsStringSync(), original);
        },
        skip: Platform.isWindows ? 'POSIX file permissions required' : false,
      );

      test('blocks migration on an unexpected alternates directory', () async {
        alternates.deleteSync();
        final directory = Directory(alternates.path)..createSync();
        await expectLater(
          gitService.updateLocalMirror(),
          throwsA(isA<GitCacheDependentSdkRemovalException>()),
        );
        await expectPreserved();
        expect(directory.existsSync(), isTrue);
      });
    });
  });
}
