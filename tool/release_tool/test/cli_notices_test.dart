import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import '../tool/cli_notices.dart';

void main() {
  late Directory root;
  late Directory tool;
  late File notices;
  late File transitive;

  setUp(() {
    root = Directory.systemTemp.createTempSync('fvm notices ');
    addTearDown(() => root.deleteSync(recursive: true));
    tool = Directory.fromUri(root.uri.resolve('tool/'))..createSync();
    notices = File.fromUri(tool.uri.resolve('LICENSE'));
    void writePackages(String name, List<Map<String, Object>> packages) {
      File.fromUri(root.uri.resolve('.dart_tool/$name.json'))
        ..createSync(recursive: true)
        ..writeAsStringSync(jsonEncode({'packages': packages}));
    }

    writePackages('package_graph', [
      {
        'name': 'fvm',
        'dependencies': ['direct'],
        'devDependencies': ['dev'],
      },
      {
        'name': 'direct',
        'version': '1.0.0',
        'dependencies': ['indirect'],
      },
      {'name': 'indirect', 'version': '2.0.0', 'dependencies': <String>[]},
    ]);
    writePackages('package_config', [
      {'name': 'direct', 'rootUri': '../direct'},
      {'name': 'indirect', 'rootUri': root.uri.resolve('indirect/').toString()},
    ]);
    File.fromUri(root.uri.resolve('direct/LICENSE'))
      ..createSync(recursive: true)
      ..writeAsStringSync('First notice');
    transitive = File.fromUri(root.uri.resolve('indirect/LICENSE'))
      ..createSync(recursive: true)
      ..writeAsStringSync('Second notice');
  });

  test(
    'includes direct and transitive runtime notices during packaging',
    () async {
      await withCliNotices(root, tool, () async {
        final text = notices.readAsStringSync();
        expect(text, contains('direct 1.0.0\n\nFirst notice'));
        expect(text, contains('indirect 2.0.0\n\nSecond notice'));
        expect(text, isNot(contains('dev')));
      });
      expect(notices.existsSync(), isFalse);
    },
  );

  test('rejects a missing dependency license before packaging', () async {
    transitive.deleteSync();
    await expectLater(
      withCliNotices(root, tool, () async => fail('must not package')),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'name',
          contains('indirect'),
        ),
      ),
    );
    expect(notices.existsSync(), isFalse);
  });

  test('cleans up on failure and leaves existing files alone', () async {
    await expectLater(
      withCliNotices(root, tool, () async => throw StateError('failed')),
      throwsStateError,
    );
    expect(notices.existsSync(), isFalse);
    notices.writeAsStringSync('original');
    await expectLater(
      withCliNotices(root, tool, () async => fail('must not package')),
      throwsA(isA<FileSystemException>()),
    );
    expect(notices.readAsStringSync(), 'original');
  });
}
