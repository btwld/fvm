import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Fake FVM CLI used in tests to exercise [ProcessRunner].
Future<void> main(List<String> args) async {
  if (args.firstOrNull == '--version') {
    stdout.writeln(
      File('${Platform.resolvedExecutable}.version').readAsStringSync(),
    );
    return;
  }
  final response = File('${Platform.resolvedExecutable}.response');
  if (response.existsSync()) {
    File('${Platform.resolvedExecutable}.calls').writeAsStringSync(
      '${jsonEncode([Directory.current.path, ...args])}\n',
      mode: FileMode.append,
    );
    if (args.first == 'api') {
      stdout.write(response.readAsStringSync());
      return;
    }
  }
  if (args case ['api', 'project', ...]) {
    stdout.write(
      jsonEncode({
        'project': {
          'name': 'sample',
          'unknown': 'private',
          'path':
              args
                  .where((arg) => arg.startsWith('--path='))
                  .firstOrNull
                  ?.substring(7) ??
              Directory.current.path,
          'config': {
            'flutter': 'stable',
            'unknown': 'private',
            'useGitCache': {'unexpected': 'private'},
            'flutterUrl': 'https://private@host',
            'cachePath': 'https://private/path',
          },
          'pubspec': jsonEncode({
            'name': 'sample',
            'dependencies': {'a': 'private'},
            'environment': {'sdk': '^3.10.0', 'unknown': 'private'},
          }),
        },
      }),
    );
    return;
  }
  if (args case ['api', 'list' || 'releases' || 'cleanup', ...]) {
    switch (args.elementAtOrNull(2)) {
      case 'warning':
        stdout.writeln('private FVM_HOME warning');
      case 'malformed':
        stdout.write('{"private":');
        return;
      case 'empty':
        return;
      case 'stderr':
        stderr.write('{"versions":[],"size":"private"}');
        return;
      case 'wrong-shape':
        stdout.write('{"private":true}');
        return;
    }
    stdout.write(
      jsonEncode({
        'argv': args,
        if (args[1] == 'list') 'size': '0 B',
        if (args[1] == 'releases') 'channels': <String, Object?>{},
        if (args[1] != 'cleanup') 'versions': <Object?>[],
        if (args[1] == 'cleanup') ...{
          'upgrades': <Object?>[],
          'unused': <String>[],
          'removable': <String>[],
        },
      }),
    );
    return;
  }
  if (args case ['--fvm-skip-input', 'exec', 'slow', final String marker]) {
    File(marker).writeAsStringSync(pid.toString());
    await Future<void>.delayed(const Duration(seconds: 2));
    File(marker).writeAsStringSync('finished');
    return;
  }
  if (const {'flutter', 'dart', 'exec', 'spawn'}.contains(args.firstOrNull) ||
      args.firstOrNull == '--fvm-skip-input' &&
          const {
            'use',
            'remove',
            'install',
            'global',
            'exec',
            'flutter',
            'dart',
            'spawn',
          }.contains(args.elementAtOrNull(1))) {
    stdout.write(jsonEncode({'argv': args, 'cwd': Directory.current.path}));
    return;
  }
  final hadSkipInput = args.isNotEmpty && args.first == '--fvm-skip-input';
  if (hadSkipInput) args = args.skip(1).toList();
  if (args.isEmpty) {
    stderr.writeln('expected mode argument');
    exit(2);
  }

  final mode = args.first;
  final rest = args.skip(1).toList();

  switch (mode) {
    case 'api':
      if (rest.contains('invalid')) stdout.add([0xff]);
      stdout.write(
        jsonEncode({
          'context': {
            'environment': 'private-stdout',
            'fvmVersion': '4.3.2',
            'workingDirectory': '/project',
            'isCI': true,
            'unknown': 'private-extra',
            'gitCache': {'nested': 'private-type'},
            'config': {'url': 'private-raw'},
            'flutterUrl': 'https://private@host',
            'gitCachePath': 'https://private@host/path',
          },
        }),
      );
      stderr.write('private-stderr');
      await Future.wait([stdout.flush(), stderr.flush()]);
      if (rest.contains('slow')) {
        await Future<void>.delayed(const Duration(seconds: 5));
      }
      exitCode = rest.contains('fail') ? 1 : 0;
    case 'read_stdin':
      await stdin.drain<void>();
      stdout.write('EOF');
    case 'two_streams':
      stdout.writeln('notice');
      stderr.writeln('4.3.2');
    case 'bad_utf8':
      stdout.add([...utf8.encode('before'), 0xff, ...utf8.encode('after')]);
    case 'echo':
      stdout.write(rest.join(' '));
      exit(0);
    case 'echo_args_json':
      stdout.write(jsonEncode({'hadSkipInput': hadSkipInput, 'args': rest}));
      exit(0);
    case 'stderr':
      stderr.write(rest.isEmpty ? 'error' : rest.join(' '));
      exit(1);
    case 'exit':
      final code = rest.isEmpty ? 1 : int.parse(rest.first);
      exit(code);
    case 'sleep':
      final seconds = rest.isEmpty ? 1 : int.parse(rest.first);
      await Future<void>.delayed(Duration(seconds: seconds));
      stdout.write('awake');
      exit(0);
    default:
      stderr.writeln('unknown mode: $mode');
      exit(3);
  }
}
