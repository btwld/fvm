import 'dart:io';

import 'package:dart_mcp/stdio.dart';
import 'package:fvm_mcp/fvm_mcp.dart';

Future<void> main(List<String> arguments) async {
  final readOnly = switch (arguments) {
    [] => false,
    ['--read-only'] => true,
    _ => null,
  };
  if (readOnly == null) {
    stderr.writeln('Usage: fvm_mcp [--read-only]');
    if (arguments case ['--help'] || ['-h']) return;
    exitCode = 64;
    return;
  }

  try {
    final server = await FvmMcpServer.start(
      channel: stdioChannel(input: stdin, output: stdout),
      readOnly: readOnly,
    );
    await server.done;
  } on StateError catch (error) {
    stderr.writeln(error.message);
    exitCode = 1;
  } on Exception {
    stderr.writeln('FVM MCP could not start or lost its connection.');
    exitCode = 1;
  }
}
