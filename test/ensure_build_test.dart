import 'dart:io';

import 'package:build_verify/build_verify.dart';
import 'package:test/test.dart';

void main() {
  test('generated mappers and package version are committed and current',
      () async {
    const outputs = [':(glob)lib/**/*.mapper.dart', 'lib/src/version.dart'];
    await expectBuildClean(gitDiffPathArguments: outputs);

    // build_verify uses git diff, which omits newly generated files.
    final untracked = await Process.run('git', [
      'ls-files',
      '--others',
      '--exclude-standard',
      '--',
      ...outputs,
    ]);
    expect(untracked.exitCode, 0, reason: untracked.stderr.toString());
    expect(untracked.stdout, isEmpty, reason: 'Commit new generated files.');
  });
}
