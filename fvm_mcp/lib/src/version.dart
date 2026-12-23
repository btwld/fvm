import 'package:dart_mcp/server.dart';
import 'package:pub_semver/pub_semver.dart';

import 'process_runner.dart';

// Locate candidates, leaving the semver grammar to Version.parse.
const _label = r'fvm(?:\s+version)?(?:\s*:\s*|\s+)';
final _versionLineRe = RegExp(
  '^(?:$_label)?v?(\\d\\S*)\$',
  caseSensitive: false,
);
final _versionInlineRe = RegExp(
  '\\b${_label}v?(\\d[^\\s,)\\]]*)',
  caseSensitive: false,
);

final _jsonApiMin = Version(3, 1, 2);
// 3.2.0 detects the flag but still passes it to the command parser.
final _skipInputMin = Version(3, 2, 1);
final _noSetupMin = Version(4, 0, 1);
final _cleanupApiMin = Version(4, 3, 0);

class FvmVersion {
  final Version? semver;
  final String raw;

  const FvmVersion._({required this.semver, required this.raw});

  const FvmVersion.unknown([this.raw = 'unknown']) : semver = null;

  factory FvmVersion.fromSemver(Version semver) =>
      FvmVersion._(semver: semver, raw: semver.toString());

  bool _isAtLeast(Version min) => semver != null && semver! >= min;

  int get major => semver?.major ?? 0;
  int get minor => semver?.minor ?? 0;
  int get patch => semver?.patch ?? 0;

  bool get isUnknown => semver == null;

  bool get supportsJsonApi => _isAtLeast(_jsonApiMin);
  bool get supportsSkipInput => _isAtLeast(_skipInputMin);
  bool get supportsNoSetup => _isAtLeast(_noSetupMin);
  bool get supportsCleanupApi => _isAtLeast(_cleanupApiMin);

  @override
  String toString() => raw;
}

FvmVersion parseFvmVersionOutput(String output) {
  final lines = output.split('\n').map((line) => line.trim());
  // Prefer standalone versions. In noisy lines only trust the token
  // immediately following the FVM label, never a Dart or Pub version.
  for (final pattern in [_versionLineRe, _versionInlineRe]) {
    for (final line in lines) {
      final candidate = pattern.firstMatch(line)?.group(1);
      if (candidate == null) continue;
      try {
        return FvmVersion.fromSemver(Version.parse(candidate));
      } on FormatException {
        continue;
      }
    }
  }

  return const FvmVersion.unknown();
}

Future<FvmVersion> detectFvmVersion({
  String executable = 'fvm',
  Duration timeout = const Duration(seconds: 10),
}) async {
  final runner = ProcessRunner(exe: executable, hasSkipInput: false);
  final result = await runner.run(
    ['--version'],
    timeout: timeout,
    includeStderr: true,
  );
  if (result.isError == true) return const FvmVersion.unknown();
  return parseFvmVersionOutput((result.content.single as TextContent).text);
}
