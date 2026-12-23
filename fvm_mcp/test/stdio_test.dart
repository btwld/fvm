import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'fixture.dart';

typedef _Json = Map<String, Object?>;

void main() {
  late Directory bin;
  late String executable;
  const initParams = {
    'protocolVersion': '2025-11-25',
    'clientInfo': {'name': 'stdio-test', 'version': '1'},
    'capabilities': <String, Object?>{},
  };

  setUpAll(() async {
    final fvm = await compileFakeFvm();
    await File('$fvm.version').writeAsString('4.3.3');
    bin = File(fvm).parent;
    executable = '${bin.path}/fvm_mcp${Platform.isWindows ? '.exe' : ''}';
    final result = await Process.run(Platform.resolvedExecutable, [
      'compile',
      'exe',
      'bin/fvm_mcp.dart',
      '-o',
      executable,
    ]);
    expect(result.exitCode, 0, reason: result.stderr.toString());
  });

  Future<_Client> launch({bool readOnly = true, bool initialize = true}) async {
    final process = await Process.start(
      executable,
      [if (readOnly) '--read-only'],
      environment: {'PATH': bin.path},
    );
    addTearDown(() => process.kill());
    final client = _Client(process);
    if (!initialize) return client;
    client.send('initialize', id: 1, params: initParams);
    final init = await client.next();
    expect(init['id'], 1);
    expect(init['result'], containsPair('protocolVersion', '2025-11-25'));
    client.send('notifications/initialized');
    return client;
  }

  _Json slowExec(File marker) => {
    'name': 'fvm.exec',
    'arguments': {
      'command': 'slow',
      'args': [marker.path],
    },
  };

  Future<void> expectToolsBlocked(_Client client, int id) async {
    final marker = File('${bin.path}/blocked-$id');
    client.send('tools/call', id: id, params: slowExec(marker));
    final response = await client.next();
    expect(await marker.exists(), isFalse);
    expect(response['id'], id);
    expect(response['error'], containsPair('code', -32600));
    client.send('tools/list', id: 'list-$id');
    expect((await client.next())['error'], containsPair('code', -32600));
  }

  test('an early notification cannot acknowledge a later initialize', () async {
    final client = await launch(readOnly: false, initialize: false);
    client.send('notifications/initialized');
    await expectToolsBlocked(client, 1);
    client.send('initialize', id: 2, params: initParams);
    expect((await client.next())['result'], contains('protocolVersion'));
    await expectToolsBlocked(client, 3);
    client.send('notifications/initialized', id: 4);
    expect((await client.next())['error'], containsPair('code', -32600));
    await expectToolsBlocked(client, 5);
    client.send('notifications/initialized');
    client.send('tools/call', id: 6, params: {'name': 'fvm.api.list'});
    expect((await client.next())['result'], contains('content'));
    await client.close();
  });

  test('initialize requires a request id and client details', () async {
    final client = await launch(readOnly: false, initialize: false);
    client.send('initialize', params: initParams);
    client.send('initialize', id: 1.5, params: initParams);
    final badId = await client.next();
    expect(badId['id'], isNull);
    expect(badId['error'], containsPair('code', -32600));
    client.send(
      'initialize',
      id: 1,
      params: {
        ...initParams,
        'clientInfo': {'name': 'partial'},
      },
    );
    expect((await client.next())['error'], containsPair('code', -32602));
    client.send('notifications/initialized');
    await expectToolsBlocked(client, 6);
    await client.close();
  });

  test('acknowledging a failed initialize cannot launch commands', () async {
    final client = await launch(readOnly: false, initialize: false);
    client.send(
      'initialize',
      id: 1,
      params: {
        ...initParams,
        'capabilities': {
          'roots': {'listChanged': 'private'},
        },
      },
    );
    final failure = await client.next();
    expect(failure['error'], contains('code'));
    expect(failure.toString(), isNot(matches('private|package:|stack|data:')));
    client.send('notifications/initialized');
    await expectToolsBlocked(client, 2);
    await client.close();
  });

  test(
    'compiled launcher speaks only JSON-RPC on cold and warm starts',
    () async {
      for (var i = 0; i < 2; i++) {
        final client = await launch();
        client.send('tools/list', id: 2);
        final list = (await client.next())['result'] as _Json;
        expect(list['tools'], hasLength(5));
        await client.close();
      }
    },
  );

  test(
    'malformed and unavailable calls return sanitized protocol errors',
    () async {
      final client = await launch();
      var id = 1;
      for (final params in <Object?>[
        null,
        [],
        {},
        {'name': 5},
        {'name': 'private'},
        {
          'name': 'fvm.exec',
          'arguments': {'command': 'private'},
        },
        {'name': 'fvm.api.context', 'arguments': 'private'},
        {
          'name': 'fvm.api.list',
          '_meta': {
            'progressToken': ['private'],
          },
        },
      ]) {
        client.send('tools/call', id: ++id, params: params);
        final response = await client.next();
        expect(response['id'], id);
        expect(response['error'], containsPair('code', -32602));
        expect(
          response.toString(),
          isNot(matches('private|package:|stack|data:')),
        );
      }
      client.send(
        'tools/call',
        id: ++id,
        params: {
          'name': 'fvm.api.list',
          'arguments': {'private': 'private'},
        },
      );
      final invalid = await client.next();
      expect(invalid['result'], containsPair('isError', true));
      expect(invalid.toString(), isNot(contains('private')));
      await client.close();
    },
  );

  test('SDK errors omit request data and stack traces', () async {
    for (final (method, params) in <(String, Object)>[
      ('initialize', {'clientInfo': 'private'}),
      ('tools/list', ['private']),
      ('private/unknown', {'value': 'private'}),
    ]) {
      final client = await launch(initialize: method != 'initialize');
      client.send(method, id: 'bad', params: params);
      final response = await client.next();
      expect(response['id'], 'bad');
      expect(response['error'], contains('code'));
      expect(
        response.toString(),
        isNot(matches('private|package:|stack|data:')),
      );
      await client.close();
    }
  });

  test('cancellation with an id is an invalid request', () async {
    final client = await launch();
    client.send('notifications/cancelled', id: 2, params: {'requestId': 1});
    client.send('notifications/cancelled', id: ['private']);
    client.send('tools/list', id: 3);
    final response = await client.next();
    expect(response['id'], 2);
    expect(response['error'], containsPair('code', -32600));
    expect(await client.next(), containsPair('id', null));
    expect((await client.next())['id'], 3);
    await client.close();
  });

  for (final disconnect in [false, true]) {
    final event = disconnect ? 'disconnect' : 'cancellation';
    test('$event stops the matching command without late success', () async {
      final client = await launch(readOnly: false);
      final marker = File('${bin.path}/$event');
      client.send(
        'tools/call',
        id: 'slow',
        params: {
          ...slowExec(marker),
          '_meta': {'progressToken': 7},
        },
      );
      final progress = await client.next();
      expect(progress['params'], containsPair('progress', 0));
      while (!await marker.exists()) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      if (!disconnect) {
        client.send('notifications/cancelled', params: {'requestId': 'slow'});
        client.send('tools/call', id: 3, params: {'name': 'fvm.api.list'});
        final other = await client.next();
        expect(other['id'], 3);
        expect(other['result'], contains('content'));
      } else {
        await client.close();
      }
      // The fixture overwrites this file if its process outlives cancellation.
      await Future<void>.delayed(const Duration(milliseconds: 2200));
      expect(await marker.readAsString(), isNot('finished'));
      if (!disconnect) await client.close();
    });
  }
}

final class _Client {
  final Process process;
  final StreamIterator<String> lines;
  final Future<String> errors;

  _Client(this.process)
    : lines = StreamIterator(
        process.stdout.transform(utf8.decoder).transform(const LineSplitter()),
      ),
      errors = process.stderr.transform(utf8.decoder).join();

  void send(String method, {Object? id, Object? params}) {
    process.stdin.writeln(
      jsonEncode({
        'jsonrpc': '2.0',
        'method': method,
        'id': ?id,
        'params': ?params,
      }),
    );
  }

  Future<_Json> next() async {
    expect(await lines.moveNext(), isTrue);
    final message = jsonDecode(lines.current) as _Json;
    expect(message['jsonrpc'], '2.0');
    return message;
  }

  Future<void> close() async {
    await process.stdin.close();
    expect(await lines.moveNext(), isFalse, reason: 'Unexpected stdout');
    expect(await process.exitCode, 0, reason: await errors);
  }
}
