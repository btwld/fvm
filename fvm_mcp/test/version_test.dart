import 'dart:io';

import 'package:fvm_mcp/src/version.dart';
import 'package:test/test.dart';

void main() {
  test('parses semver', () {
    final v = parseFvmVersionOutput('3.2.1');
    expect(v.supportsJsonApi, isTrue); // >= 3.1.2
    expect(v.supportsSkipInput, isTrue); // >= 3.2.0
  });

  test('gates for old versions', () {
    final v = parseFvmVersionOutput('3.0.0');
    expect(v.supportsJsonApi, isFalse);
    expect(v.supportsSkipInput, isFalse);
  });

  test('prerelease does not satisfy exact stable threshold', () {
    final v = parseFvmVersionOutput('3.2.0-rc.1');
    expect(v.supportsJsonApi, isTrue); // > 3.1.2
    expect(v.supportsSkipInput, isFalse); // prerelease of 3.2.0
  });

  test('cleanup preview requires FVM 4.3.0 or newer', () {
    expect(parseFvmVersionOutput('4.2.9').supportsCleanupApi, isFalse);
    expect(parseFvmVersionOutput('4.3.0-rc.1').supportsCleanupApi, isFalse);
    expect(parseFvmVersionOutput('4.3.0').supportsCleanupApi, isTrue);
    expect(parseFvmVersionOutput('5.0.0').supportsCleanupApi, isTrue);
  });

  test('parseFvmVersionOutput handles prefixed version text', () {
    final v = parseFvmVersionOutput('FVM version: v4.0.5+hotfix.1');
    expect(v.major, 4);
    expect(v.minor, 0);
    expect(v.patch, 5);
    expect(v.raw, '4.0.5+hotfix.1');
  });

  test('parseFvmVersionOutput prefers inline version on FVM line', () {
    final v = parseFvmVersionOutput('''
FINE: Pub 3.10.1
FVM version: 4.0.5
''');
    expect(v.major, 4);
    expect(v.minor, 0);
    expect(v.patch, 5);
    expect(v.raw, '4.0.5');
  });

  test('parseFvmVersionOutput handles noisy output', () {
    final v = parseFvmVersionOutput('''
FINE: Pub 3.10.1
FINE: Package Config up to date.
4.0.5
IO  : writing logs...
''');
    expect(v.major, 4);
    expect(v.minor, 0);
    expect(v.patch, 5);
    expect(v.raw, '4.0.5');
  });

  test('inline version must follow the FVM label', () {
    final v = parseFvmVersionOutput(
      'Dart 3.10.0, FVM version: v4.3.1 (stable)',
    );
    expect(v.raw, '4.3.1');
    for (final line in [
      'Pub 3.10.0: resolving dependencies for fvm',
      'FVM is using Flutter 3.41.1',
      'FVM 4.3.0.1',
      'FVM 4.3.0-',
    ]) {
      expect(parseFvmVersionOutput(line).isUnknown, isTrue, reason: line);
    }
  });

  test('parseFvmVersionOutput ignores non-FVM semver in logs', () {
    final v = parseFvmVersionOutput('''
FINE: Pub 3.10.1
FINE: Package Config up to date.
''');
    expect(v.isUnknown, isTrue);
  });

  test('parseFvmVersionOutput returns unknown when no semver is present', () {
    final v = parseFvmVersionOutput('''
something unexpected
no version here
''');
    expect(v.isUnknown, isTrue);
  });

  group('detectFvmVersion', () {
    late File executable;

    setUp(() async {
      final dir = await Directory.systemTemp.createTemp('fvm probe ');
      addTearDown(() => dir.delete(recursive: true));
      executable = File('${dir.path}/fvm${Platform.isWindows ? '.cmd' : ''}');
    });

    Future<void> writeProbe(String script) async {
      await executable.writeAsString(
        Platform.isWindows ? script : '#!/bin/sh\n$script',
      );
      if (!Platform.isWindows) {
        final result = await Process.run('chmod', ['+x', executable.path]);
        expect(result.exitCode, 0, reason: result.stderr.toString());
      }
    }

    test('uses the given executable and accepts versions on stderr', () async {
      await writeProbe(
        Platform.isWindows
            ? '@echo off\r\nif not "%1"=="--version" exit /b 1\r\necho warning\r\necho 4.3.2 1>&2\r\n'
            : r'''
[ "$1" = "--version" ] || exit 1
echo warning
echo 4.3.2 >&2
''',
      );
      final v = await detectFvmVersion(executable: executable.path);
      expect(v.raw, '4.3.2');
    });

    test('a failed probe cannot enable tools', () async {
      await writeProbe(
        Platform.isWindows
            ? '@echo 4.3.2\r\n@exit /b 1\r\n'
            : 'echo 4.3.2\nexit 1',
      );
      final v = await detectFvmVersion(executable: executable.path);
      expect(v.isUnknown, isTrue);
    });

    test('a missing executable is unknown', () async {
      final v = await detectFvmVersion(executable: executable.path);
      expect(v.isUnknown, isTrue);
    });

    test(
      'a stalled probe cannot enable tools with partial output',
      () async {
        await writeProbe('echo 4.3.2\nexec sleep 5');
        final v = await detectFvmVersion(
          executable: executable.path,
          timeout: const Duration(milliseconds: 150),
        );
        expect(v.isUnknown, isTrue);
      },
      skip: Platform.isWindows,
    );
  });
}
