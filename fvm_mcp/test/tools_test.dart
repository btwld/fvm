import 'dart:convert';
import 'dart:io';

import 'package:dart_mcp/client.dart';
import 'package:fvm_mcp/fvm_mcp.dart';
import 'package:stream_channel/stream_channel.dart';
import 'package:test/test.dart';

import 'fixture.dart';

String textOf(CallToolResult result) =>
    (result.content.single as TextContent).text;

void main() {
  late final String exe;
  Future<void> version(String value) =>
      File('$exe.version').writeAsString(value);
  setUpAll(() async {
    exe = await compileFakeFvm();
  });
  setUp(() => version('4.3.2'));

  test(
    'agents default to queries and cannot dispatch unlisted tools',
    () async {
      final agent = await FvmTools.discover(executable: exe);
      expect(
        agent.tools.map((tool) => tool.name),
        unorderedEquals([
          'fvm.api.list',
          'fvm.api.context',
          'fvm.api.releases',
          'fvm.api.project',
          'fvm.api.cleanup',
        ]),
      );
      for (final tool in agent.tools) {
        expect(tool.toolAnnotations!.readOnlyHint, isTrue);
      }
      for (final name in [
        'fvm.exec',
        'fvm.install',
        'fvm.remove',
        'fvm.flutter',
      ]) {
        final result = await agent.callTool(CallToolRequest(name: name));
        expect(result.isError, isTrue);
        expect(textOf(result), contains('unavailable'));
      }
      final result = await agent.callTool(
        CallToolRequest(name: 'fvm.api.cleanup'),
      );
      expect(
        jsonDecode(textOf(result)),
        containsPair('argv', ['api', 'cleanup']),
      );
    },
  );

  test('version gates also apply to direct agent calls', () async {
    for (final (release, expected) in [
      ('3.1.1', 4),
      ('3.1.2', 8),
      ('3.2.0', 8),
      ('3.2.1', 12),
      ('4.3.0-rc.1', 12),
      ('4.3.0', 13),
    ]) {
      await version(release);
      final agent = await FvmTools.discover(executable: exe, readOnly: false);
      expect(agent.tools, hasLength(expected), reason: release);
      final result = await agent.callTool(
        CallToolRequest(name: 'fvm.api.cleanup'),
      );
      expect(result.isError == true, release != '4.3.0');
    }
    await version('unknown');
    await expectLater(FvmTools.discover(executable: exe), throwsStateError);
  });

  test('3.2.0 hides writes and proxies without the broken flag', () async {
    await version('3.2.0');
    final agent = await FvmTools.discover(executable: exe, readOnly: false);
    final names = agent.tools.map((tool) => tool.name);
    for (final name in ['install', 'remove', 'use', 'global']) {
      expect(names, isNot(contains('fvm.$name')));
    }
    for (final name in ['flutter', 'dart', 'exec', 'spawn']) {
      final args = <String, Object?>{
        if (name == 'exec') 'command': 'example',
        if (name == 'spawn') 'version': 'stable',
      };
      final result = await agent.callTool(
        CallToolRequest(name: 'fvm.$name', arguments: args),
      );
      expect(
        jsonDecode(textOf(result)),
        containsPair('argv', [name, ...args.values]),
      );
    }
  });

  test(
    'only full access can load projects that may trigger migration',
    () async {
      await version('3.2.1');
      final agent = await FvmTools.discover(executable: exe);
      final project = CallToolRequest(name: 'fvm.api.project');
      expect((await agent.callTool(project)).isError, isTrue);
      final full = await FvmTools.discover(executable: exe, readOnly: false);
      final tool = full.tools.singleWhere((t) => t.name == project.name);
      expect(tool.toolAnnotations!.readOnlyHint, isFalse);
      expect((await full.callTool(project)).isError, isNot(true));
    },
  );

  test('adapting a public schema cannot change dispatch validation', () async {
    final agent = await FvmTools.discover(executable: exe, readOnly: false);
    final remove = agent.tools.singleWhere((t) => t.name == 'fvm.remove');
    remove.inputSchema.properties!['version'] = StringSchema();
    final call = CallToolRequest(
      name: remove.name,
      arguments: {'version': '--all'},
    );
    expect((await agent.callTool(call)).isError, isTrue);
  });

  test('read-only MCP server rejects writes before invoking FVM', () async {
    final channels = StreamChannelController<String>();
    final server = await FvmMcpServer.start(
      channel: channels.local,
      executable: exe,
      readOnly: true,
    );
    final listed = await server.listTools();
    expect(listed.tools, hasLength(5));
    expect(
      listed.tools.every((t) => t.toolAnnotations!.readOnlyHint == true),
      isTrue,
    );
    final exec = await server.callTool(
      CallToolRequest(name: 'fvm.exec', arguments: {'command': 'dart'}),
    );
    expect(exec.isError, isTrue);
    await channels.foreign.sink.close();
    await server.done;
  });

  test('legacy context and project metadata omit private content', () async {
    final agent = await FvmTools.discover(executable: exe);
    for (final compact in [true, false]) {
      for (final name in ['context', 'project']) {
        final result = await agent.callTool(
          CallToolRequest(
            name: 'fvm.api.$name',
            arguments: {
              'compress': compact,
              if (name == 'project') 'path': '/test project',
            },
          ),
        );
        final text = textOf(result);
        expect(result.isError, isNot(true), reason: text);
        expect(text, isNot(contains('private')));
        expect(text.contains('\n'), !compact);
        final data = jsonDecode(text) as Map<String, Object?>;
        if (name == 'context') {
          expect(data['context'], {
            'fvmVersion': '4.3.2',
            'workingDirectory': '/project',
            'isCI': true,
          });
        } else {
          expect(data['project'], containsPair('path', '/test project'));
          expect(
            data['project'],
            containsPair('config', {'flutter': 'stable'}),
          );
        }
      }
    }
  });

  test(
    'invalid inputs cannot add options or silently change commands',
    () async {
      final agent = await FvmTools.discover(executable: exe, readOnly: false);
      for (final (name, args) in <(String, Map<String, Object?>)>[
        ('remove', {}),
        ('remove', {'version': '--all'}),
        ('remove', {'version': 'stable', 'all': true}),
        ('use', {'version': '--force'}),
        ('use', {'flavor': 'a', 'env': 'b'}),
        ('install', {'version': ' '}),
        ('global', {}),
        ('global', {'version': 'beta', 'unlink': true}),
        ('spawn', {'version': ''}),
        ('exec', {'command': ' '}),
        (
          'flutter',
          {
            'args': ['test', 1],
          },
        ),
        ('api.list', {'unknown': 'private'}),
        ('api.releases', {'limit': 0}),
        ('api.releases', {'filter_channel': 'private'}),
      ]) {
        final result = await agent.callTool(
          CallToolRequest(name: 'fvm.$name', arguments: args),
        );
        expect(result.isError, isTrue, reason: '$name $args');
        expect(textOf(result), isNot(contains('private')));
      }
    },
  );

  test(
    'dispatch preserves the CLI argument boundaries and working directory',
    () async {
      final agent = await FvmTools.discover(executable: exe, readOnly: false);
      final cwd = File(exe).parent.resolveSymbolicLinksSync();
      for (final (name, args, command)
          in <(String, Map<String, Object?>, List<String>)>[
            (
              'api.list',
              {'skip_size_calculation': true},
              ['api', 'list', '--skip-size-calculation'],
            ),
            (
              'api.releases',
              {'limit': 2.0, 'filter_channel': 'stable'},
              ['api', 'releases', '--limit', '2', '--filter-channel', 'stable'],
            ),
            (
              'install',
              {'version': 'stable', 'setup': false},
              ['install', 'stable', '--no-setup'],
            ),
            (
              'use',
              {'env': 'main', 'skip_setup': true},
              ['use', '--flavor=main', '--skip-setup'],
            ),
            ('remove', {'version': 'team/stable'}, ['remove', 'team/stable']),
            ('global', {'unlink': true}, ['global', '--unlink']),
            (
              'exec',
              {
                'command': 'tool',
                'args': ['a b', '--arg'],
              },
              ['exec', 'tool', 'a b', '--arg'],
            ),
            (
              'spawn',
              {
                'version': 'stable',
                'flutter_args': ['doctor'],
              },
              ['spawn', 'stable', 'doctor'],
            ),
            (
              'dart',
              {
                'cwd': cwd,
                'args': ['pub', 'get'],
              },
              ['dart', 'pub', 'get'],
            ),
            (
              'flutter',
              {
                'args': ['test'],
              },
              ['flutter', 'test'],
            ),
          ]) {
        final result = await agent.callTool(
          CallToolRequest(name: 'fvm.$name', arguments: args),
        );
        expect(result.isError, isNot(true), reason: textOf(result));
        final data = jsonDecode(textOf(result)) as Map<String, Object?>;
        expect(data['argv'], [
          if (!name.startsWith('api.')) '--fvm-skip-input',
          ...command,
        ]);
        if (args.containsKey('cwd')) expect(data['cwd'], cwd);
      }
    },
  );

  test('a real MCP client negotiates, lists, calls and disconnects', () async {
    final channels = StreamChannelController<String>();
    final server = await FvmMcpServer.start(
      channel: channels.local,
      executable: exe,
    );
    final client = MCPClient(Implementation(name: 'test-agent', version: '1'));
    addTearDown(client.shutdown);
    final connection = client.connectServer(channels.foreign);
    final init = await connection.initialize(
      InitializeRequest(
        protocolVersion: ProtocolVersion.latestSupported,
        capabilities: client.capabilities,
        clientInfo: client.implementation,
      ),
    );
    expect(init.protocolVersion, ProtocolVersion.latestSupported);
    expect(init.serverInfo.name, 'fvm-mcp');
    connection.notifyInitialized();
    expect((await connection.listTools()).tools, hasLength(13));
    final context = await connection.callTool(
      CallToolRequest(name: 'fvm.api.context'),
    );
    expect(textOf(context), contains('4.3.2'));
    expect(textOf(context), isNot(contains('private')));
    final invalid = await connection.callTool(
      CallToolRequest(name: 'fvm.global'),
    );
    expect(invalid.isError, isTrue);
    final request = CallToolRequest(
      name: 'fvm.dart',
      arguments: {
        'args': ['--version'],
      },
      meta: MetaWithProgressToken(progressToken: ProgressToken(5)),
    );
    final progress = connection
        .onProgress(request)
        .take(2)
        .map((e) => e.progress)
        .toList();
    expect((await connection.callTool(request)).isError, isNot(true));
    expect(await progress, [0, 100]);
    await connection.shutdown();
    await server.done;
  });
}
