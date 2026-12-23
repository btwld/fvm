import 'dart:io';

import 'package:fvm_mcp/fvm_mcp.dart';

/// Inspect the cache from a Dart agent without starting an MCP server.
Future<void> main() async {
  final agent = await FvmTools.discover();
  const name = 'fvm.api.list';
  if (!agent.tools.any((tool) => tool.name == name)) {
    stderr.writeln('FVM 3.1.2 or later is required to list cached SDKs.');
    exitCode = 1;
    return;
  }
  final result = await agent.callTool(CallToolRequest(name: name));
  final text = (result.content.single as TextContent).text;
  if (result.isError == true) {
    stderr.writeln(text);
    exitCode = 1;
    return;
  }
  stdout.writeln(text);
}
