@TestOn('windows')
library;

import 'dart:io';

import 'package:fvm_mcp/fvm_mcp.dart';
import 'package:fvm_mcp/src/process_runner.dart';
import 'package:test/test.dart';

void main() {
  late Directory dir;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('FVM (SDK) ');
    addTearDown(() => dir.delete(recursive: true));
  });

  test('PATH lookup selects a native executable and bypasses cmd', () async {
    expect(
      ProcessRunner.resolveExecutable('cmd').toLowerCase(),
      endsWith(r'\cmd.exe'),
    );
    final exe = ProcessRunner.resolveExecutable(Platform.resolvedExecutable);
    final runner = ProcessRunner(exe: exe, hasSkipInput: false);
    final echo = File('${dir.path}\\echo.dart');
    await echo.writeAsString(
      'void main(List<String> args) => print(args.single);',
    );
    const value = r'R&D (project) 100%';
    final result = await runner.run(['--disable-dart-dev', echo.path, value]);
    expect((result.content.single as TextContent).text, value);
  });

  for (final ext in ['cmd', 'bat']) {
    test('a missing $ext launcher keeps paths and arguments private', () async {
      final wrapper = File('${dir.path}\\private-fvm.$ext');
      await wrapper.writeAsString('@echo off');
      final exe = ProcessRunner.resolveExecutable(wrapper.path);
      await wrapper.delete();
      final result = await ProcessRunner(
        exe: exe,
        hasSkipInput: false,
      ).run(['--token=private-arg']);
      expect(result.isError, isTrue);
      expect(
        (result.content.single as TextContent).text,
        isNot(contains('private')),
      );
    });

    test('$ext preserves ordinary paths and refuses shell syntax', () async {
      final path = '${dir.path}\\fvm';
      final wrapper = File('$path.$ext');
      await wrapper.writeAsString(
        '''
@echo off
if "%1"=="--version" echo 4.3.2
if "%1"=="--version" exit /b 0
echo %*>>"%~dp0calls.txt"
echo {"project":{"name":"sample","path":"C:/Project (demo)/test"}}
'''
            .replaceAll('\n', '\r\n'),
      );
      final agent = await FvmTools.discover(executable: path);
      Future<CallToolResult> project(String folder) => agent.callTool(
        CallToolRequest(name: 'fvm.api.project', arguments: {'path': folder}),
      );
      const folder = r'C:\Project (demo)\test';
      final safe = await project(folder);
      expect(safe.isError, isNot(true));
      expect((safe.content.single as TextContent).text, contains('sample'));
      for (final symbol in ['&', '|', '%', '^', '!', '"', '<', '>', '\n']) {
        final result = await project('private$symbol');
        expect(result.isError, isTrue);
        expect(
          (result.content.single as TextContent).text,
          isNot(contains('private')),
        );
      }
      final calls = await File('${dir.path}\\calls.txt').readAsLines();
      expect(calls.single, contains(folder));
    });
  }
}
