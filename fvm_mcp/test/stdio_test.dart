import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'fixture.dart';

typedef _Json = Map<String, Object?>;

void main() {
  late Directory bin;
  late String executable;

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

  Future<_Client> launch({bool readOnly = true}) async {
    final process = await Process.start(
      executable,
      [if (readOnly) '--read-only'],
      environment: {'PATH': bin.path},
    );
    addTearDown(() => process.kill());
    final client = _Client(process);
    client.send(
      'initialize',
      id: 1,
      params: {
        'protocolVersion': '2025-11-25',
        'clientInfo': {'name': 'stdio-test', 'version': '1'},
        'capabilities': <String, Object?>{},
      },
    );
    final init = await client.next();
    expect(init['id'], 1);
    expect(init['result'], containsPair('protocolVersion', '2025-11-25'));
    client.send('notifications/initialized');
    return client;
  }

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

  for (final disconnect in [false, true]) {
    final event = disconnect ? 'disconnect' : 'cancellation';
    test('$event stops the matching command without late success', () async {
      final client = await launch(readOnly: false);
      final marker = File('${bin.path}/$event');
      client.send(
        'tools/call',
        id: 'slow',
        params: {
          'name': 'fvm.exec',
          'arguments': {
            'command': 'slow',
            'args': [marker.path],
          },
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
