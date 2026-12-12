import 'package:dart_mcp/server.dart';
import 'package:stream_channel/stream_channel.dart';

import 'tools.dart';
import 'version.dart';

const String _serverVersion = String.fromEnvironment(
  'FVM_MCP_VERSION',
  defaultValue: '0.0.1-alpha.1',
);

/// MCP transport for the same tools that Dart agents can use in process.
base class FvmMcpServer extends MCPServer with ToolsSupport {
  final FvmVersion fvm;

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
      registerTool(tool, tools.callTool, validateArguments: false);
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
    server = FvmMcpServer._(channel, tools);
    return server;
  }
}
