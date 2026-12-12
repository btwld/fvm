import 'dart:io';

import 'package:test/test.dart';

Future<String> compileFakeFvm() async {
  final tmp = await Directory.systemTemp.createTemp('fvm test ');
  addTearDown(() async {
    if (await tmp.exists()) {
      await tmp.delete(recursive: true);
    }
  });
  final outName = Platform.isWindows ? 'fake_fvm.exe' : 'fake_fvm';
  final outPath = '${tmp.path}/$outName';

  final result = await Process.run(Platform.resolvedExecutable, [
    'compile',
    'exe',
    'test/bin/fake_fvm.dart',
    '-o',
    outPath,
  ], runInShell: Platform.isWindows);
  if (result.exitCode != 0) {
    throw StateError(
      'Failed to compile fake_fvm:\n${result.stdout}\n${result.stderr}',
    );
  }
  return outPath;
}
