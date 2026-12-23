import 'dart:async';
import 'dart:convert';

import 'package:async/async.dart' show StreamSinkTransformer;
import 'package:dart_mcp/server.dart';
import 'package:stream_channel/stream_channel.dart';

import 'tools.dart';
import 'version.dart';

const String _serverVersion = String.fromEnvironment(
  'FVM_MCP_VERSION',
  defaultValue: '0.0.1-alpha.1',
);

typedef _Json = Map<String, Object?>;

final class _Pending {
  final cancelled = Completer<void>();
  late final Future<void> done;

  void cancel() {
    if (!cancelled.isCompleted) cancelled.complete();
  }
}

/// MCP transport for the same tools that Dart agents can use in process.
base class FvmMcpServer extends MCPServer with ToolsSupport {
  final FvmVersion fvm;
  bool _initializeSucceeded = false;
  final _pending = <Object, _Pending>{};
  // Associate each SDK callback with its request even when arguments match.
  final _cancellation = Map<CallToolRequest, Future<void>>.identity();

  FvmMcpServer._(super.channel, FvmTools tools)
    : fvm = tools.fvm,
      super.fromStreamChannel(
        implementation: Implementation(
          name: 'fvm-mcp',
          version: _serverVersion,
        ),
        instructions:
            'Use the listed fvm.* tools with FVM ${tools.fvm}. '
            'Check project and SDK selection before changing state.',
      ) {
    for (final tool in tools.tools) {
      // The library validates every call, including calls made without MCP.
      registerTool(
        tool,
        (request) => tools.callTool(request, cancelled: _cancellation[request]),
        validateArguments: false,
      );
    }
  }

  /// Start a server with the standalone tool set. Set [readOnly] to disable
  /// both mutations and arbitrary command execution.
  static Future<FvmMcpServer> start({
    required StreamChannel<String> channel,
    String executable = 'fvm',
    bool readOnly = false,
  }) async {
    late final FvmMcpServer server;
    final tools = await FvmTools.discover(
      executable: executable,
      readOnly: readOnly,
      onProgress: (notification) => server.notifyProgress(notification),
    );
    server = FvmMcpServer._(
      channel
          .changeStream(
            (input) =>
                input.where((line) => server._forward(line, channel.sink)),
          )
          .transformSink(
            StreamSinkTransformer<String, String>.fromHandlers(
              handleData: _writeSdkMessage,
            ),
          ),
      tools,
    );
    return server;
  }

  @override
  Future<InitializeResult> initialize(InitializeRequest request) async {
    final result = await super.initialize(request);
    _initializeSucceeded = true;
    return result;
  }

  // SDK errors can contain the original request and stack traces, including
  // for methods (e.g. initialize) handled outside the tool dispatcher.
  static void _writeSdkMessage(String line, EventSink<String> output) {
    final envelope = line.contains('"error"') ? jsonDecode(line) : null;
    if (envelope case {'error': {'code': final int code}, 'id': final id}) {
      final message = switch (code) {
        -32700 => 'Parse error',
        -32600 => 'Invalid request',
        -32601 => 'Method not found',
        -32602 => 'Invalid params',
        _ => 'Server error',
      };
      _error(output, id, code, message);
      return;
    }
    output.add(line);
  }

  // dart_mcp 0.5.2 drops the JSON-RPC id before calling tool handlers.
  // Retain it for cancellation, and reject malformed calls before the SDK
  // can echo the request or internal exceptions in a protocol error.
  bool _forward(String line, StreamSink<String> output) {
    final Object? message;
    try {
      message = jsonDecode(line);
    } on FormatException {
      _error(output, null, -32700, 'Parse error');
      return false;
    }
    if (message is! _Json || message['jsonrpc'] != '2.0') {
      _error(output, null, -32600, 'Invalid request');
      return false;
    }
    final method = message['method'];
    final id = message['id'];
    final params = message['params'];
    if (method == InitializedNotification.methodName ||
        method == CancelledNotification.methodName) {
      if (message.containsKey('id')) {
        _error(output, id, -32600, 'Invalid request');
        return false;
      }
      if (method == InitializedNotification.methodName) {
        // The SDK's ready flag records only the acknowledgement.
        return _initializeSucceeded && !ready;
      }
      final target = params is _Json ? params['requestId'] : null;
      if (target is int || target is String) _pending[target]?.cancel();
      return false;
    }
    if (method != InitializeRequest.methodName &&
        method != ListToolsRequest.methodName &&
        method != CallToolRequest.methodName) {
      return true;
    }
    if (!message.containsKey('id')) return false;
    if (id == null ||
        (id is! String && id is! int) ||
        _pending.containsKey(id)) {
      _error(output, null, -32600, 'Invalid request');
      return false;
    }
    if (method == InitializeRequest.methodName) {
      if (params case {
        'protocolVersion': String(),
        'capabilities': _Json(),
        'clientInfo': {'name': String(), 'version': String()},
      }) {
        return true;
      }
      _error(output, id, -32602, 'Invalid params');
      return false;
    }
    if (!ready) {
      _error(output, id, -32600, 'Server not initialized');
      return false;
    }
    if (method == ListToolsRequest.methodName) return true;
    if (params is! _Json ||
        params['name'] is! String ||
        (params.containsKey('arguments') && params['arguments'] is! _Json) ||
        (params.containsKey('_meta') && params['_meta'] is! _Json)) {
      _error(output, id, -32602, 'Invalid tool parameters');
      return false;
    }
    final pending = _pending[id] = _Pending();
    pending.done = _dispatch(id, params, pending, output);
    return false;
  }

  Future<void> _dispatch(
    Object id,
    _Json params,
    _Pending pending,
    StreamSink<String> output,
  ) async {
    try {
      final name = params['name'] as String;
      final meta = params['_meta'] as _Json?;
      final token = meta?['progressToken'];
      final tools = await listTools();
      if (pending.cancelled.isCompleted) return;
      if (token != null && token is! String && token is! int) {
        _error(output, id, -32602, 'Invalid progress token');
        return;
      }
      if (!tools.tools.any((tool) => tool.name == name)) {
        _error(output, id, -32602, 'Unknown tool');
        return;
      }
      final request = CallToolRequest(
        name: name,
        arguments: params['arguments'] as _Json?,
        meta: meta == null ? null : MetaWithProgressToken.fromMap(meta),
      );
      _cancellation[request] = pending.cancelled.future;
      final result = await callTool(request).whenComplete(() {
        _cancellation.remove(request);
      });
      if (!pending.cancelled.isCompleted) {
        output.add(
          jsonEncode(<String, Object?>{
            'jsonrpc': '2.0',
            'id': id,
            'result': result,
          }),
        );
      }
    } catch (_) {
      if (!pending.cancelled.isCompleted) {
        _error(output, id, -32603, 'Tool dispatch failed');
      }
    } finally {
      _pending.remove(id);
    }
  }

  static void _error(
    EventSink<String> output,
    Object? id,
    int code,
    String message,
  ) {
    output.add(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': id is String || id is int ? id : null,
        'error': {'code': code, 'message': message},
      }),
    );
  }

  @override
  Future<void> shutdown() async {
    for (final request in _pending.values) {
      request.cancel();
    }
    await Future.wait(_pending.values.map((request) => request.done));
    await super.shutdown();
  }
}
