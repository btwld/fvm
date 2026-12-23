import 'dart:async';
import 'dart:convert';

import 'package:dart_mcp/server.dart';

import 'arg_utils.dart';
import 'process_runner.dart';
import 'public_json.dart';
import 'version.dart';

typedef _Handler =
    FutureOr<CallToolResult> Function(CallToolRequest, Future<void>?);

/// A version-aware set of FVM tools for a Dart agent or MCP server.
///
/// Use [discover] once per trusted FVM executable. Only JSON queries are
/// enabled by default. Enabling writes also permits arbitrary process execution.
final class FvmTools {
  final FvmVersion fvm;
  final ProcessRunner _runner;
  final _tools = <String, ({Tool definition, _Handler run})>{};

  FvmTools._(this.fvm, this._runner, {required bool readOnly}) {
    if (fvm.supportsJsonApi) _registerQueries(readOnly: readOnly);
    if (!readOnly) {
      if (fvm.supportsSkipInput) _registerMutations();
      _registerProxies();
    }
  }

  /// Detect an installed FVM. Pass a trusted absolute [executable] to avoid
  /// relying on PATH. Discovery never runs a project command.
  static Future<FvmTools> discover({
    String executable = 'fvm',
    bool readOnly = true,
    void Function(ProgressNotification)? onProgress,
  }) async {
    executable = ProcessRunner.resolveExecutable(executable);
    final version = await detectFvmVersion(executable: executable);
    if (version.isUnknown) {
      throw StateError('Cannot detect FVM. Check that fvm --version works.');
    }
    final runner = ProcessRunner(
      exe: executable,
      hasSkipInput: version.supportsSkipInput,
    );
    if (onProgress != null) runner.bindNotifier(onProgress);
    return FvmTools._(version, runner, readOnly: readOnly);
  }

  /// Tool descriptions and JSON input schemas for this installation.
  /// The returned schemas are detached so an adapter can safely modify them.
  Iterable<Tool> get tools => _tools.values.map(
    (entry) => Tool.fromMap(
      jsonDecode(jsonEncode(entry.definition)) as Map<String, Object?>,
    ),
  );

  /// Validate and dispatch a request. A tool that is not listed cannot run.
  /// Complete [cancelled] to stop the running command.
  Future<CallToolResult> callTool(
    CallToolRequest request, {
    Future<void>? cancelled,
  }) async {
    try {
      final entry = _tools[request.name];
      if (entry == null) return _error('This FVM tool is unavailable.');
      final errors = entry.definition.inputSchema.validate(
        request.arguments ?? const <String, Object?>{},
      );
      if (errors.isNotEmpty) {
        // The library's full diagnostics may include user-provided values.
        final error = errors.first;
        return _error('Invalid arguments (${error.error.name}).');
      }
      return await entry.run(request, cancelled);
    } on ArgumentError {
      return _error('Invalid FVM arguments.');
    } on TypeError {
      return _error('Invalid FVM arguments.');
    } catch (_) {
      // Never expose stack traces or raw process exceptions to an agent.
      return _error('Unable to complete the FVM tool call.');
    }
  }

  void _tool(
    String name,
    String description,
    Map<String, Schema> properties,
    _Handler run, {
    List<String>? required,
    bool readOnly = false,
    bool openWorld = true,
  }) {
    final tool = Tool(
      name: 'fvm.$name',
      description: description,
      inputSchema: ObjectSchema(
        properties: properties,
        required: required,
        additionalProperties: false,
      ),
      annotations: ToolAnnotations(
        readOnlyHint: readOnly,
        destructiveHint: !readOnly,
        idempotentHint: readOnly,
        openWorldHint: openWorld,
      ),
    );
    _tools[tool.name] = (definition: tool, run: run);
  }

  void _registerQueries({required bool readOnly}) {
    void query(
      String name,
      String description, {
      Map<String, Schema> properties = const {},
      bool mayMigrate = false,
      List<String> Function(CallToolRequest)? arguments,
      String Function(String, {required bool compress})? sanitize,
    }) {
      _tool(
        'api.$name',
        description,
        {
          'compress': BooleanSchema(description: 'Return compact JSON'),
          ...properties,
        },
        (call, cancelled) => _runner.runJsonApi(
          [
            'api',
            name,
            ...?arguments?.call(call),
            ...flag(call, 'compress', '--compress'),
          ],
          meta: call.meta,
          cancelled: cancelled,
          sanitize: sanitize == null
              ? null
              : (text) =>
                    sanitize(text, compress: boolArg(call, 'compress') == true),
        ),
        readOnly: !mayMigrate,
        openWorld: name == 'releases',
      );
    }

    query(
      'list',
      'List cached Flutter SDKs and project usage as JSON',
      properties: {
        'skip_size_calculation': BooleanSchema(
          description: 'Skip disk size calculation for large caches',
        ),
      },
      arguments: (call) =>
          flag(call, 'skip_size_calculation', '--skip-size-calculation'),
    );
    query(
      'releases',
      'Fetch available Flutter releases as JSON',
      properties: {
        'limit': IntegerSchema(minimum: 1),
        'filter_channel': UntitledSingleSelectEnumSchema(
          values: const ['stable', 'beta', 'dev'],
        ),
      },
      arguments: (call) => [
        ...opt<num>(call, 'limit', (v) => ['--limit', '${v.toInt()}']),
        ...opt<String>(call, 'filter_channel', (v) => ['--filter-channel', v]),
      ],
    );
    query(
      'context',
      'Show public FVM settings and local paths as JSON',
      sanitize: publicContext,
    );
    // FVM 3.x may write .fvmrc while loading a legacy project.
    final mayMigrate = fvm.major < 4;
    if (!readOnly || !mayMigrate) {
      query(
        'project',
        'Show FVM project settings. Verify the returned project path before making changes.',
        mayMigrate: mayMigrate,
        properties: {
          'path': StringSchema(
            minLength: 1,
            description: 'Flutter project directory',
          ),
        },
        arguments: (call) => opt<String>(call, 'path', (v) => ['--path=$v']),
        sanitize: publicProject,
      );
    }
    if (fvm.supportsCleanupApi) {
      query(
        'cleanup',
        'Preview cached upgrades and unused or removable SDKs. Deletes nothing.',
      );
    }
  }

  void _registerMutations() {
    _tool(
      'install',
      'Install a Flutter SDK or the version configured in the project',
      {
        'version': _version(),
        'setup': BooleanSchema(
          description: 'Download SDK dependencies after installation',
        ),
        'skip_pub_get': BooleanSchema(),
        'cwd': _cwd(),
      },
      (call, cancelled) => _run(call, cancelled, 'install', [
        ...maybeOne(call, 'version'),
        ...opt<bool>(
          call,
          'setup',
          (setup) => [setup ? '--setup' : '--no-setup'],
        ),
        ...flag(call, 'skip_pub_get', '--skip-pub-get'),
      ], minutes: 15),
    );
    _tool(
      'remove',
      'Remove one named SDK from the cache',
      {
        'version': _version(),
        'all': BooleanSchema(
          description: 'Only false is accepted for compatibility',
        ),
        'cwd': _cwd(),
      },
      (call, cancelled) {
        if (boolArg(call, 'all') == true) {
          return _error('Only individual SDK removal is supported.');
        }
        return _run(call, cancelled, 'remove', [
          stringArg(call, 'version')!,
        ], minutes: 5);
      },
      required: ['version'],
      openWorld: false,
    );
    _tool(
      'use',
      'Set the Flutter SDK for a project or flavor',
      {
        'version': _version(),
        'force': BooleanSchema(),
        'pin': BooleanSchema(
          description: 'Pin a channel to its current version',
        ),
        'flavor': StringSchema(minLength: 1),
        'env': StringSchema(minLength: 1, description: 'Alias for flavor'),
        'skip_setup': BooleanSchema(),
        'skip_pub_get': BooleanSchema(),
        'cwd': _cwd(),
      },
      (call, cancelled) {
        final flavor = stringArg(call, 'flavor');
        final env = stringArg(call, 'env');
        if (flavor != null && env != null && flavor != env) {
          return _error('Supply either flavor or its alias env.');
        }
        return _run(call, cancelled, 'use', [
          ...maybeOne(call, 'version'),
          ...flag(call, 'force', '--force'),
          ...flag(call, 'pin', '--pin'),
          if ((flavor ?? env) case final value?) '--flavor=$value',
          ...flag(call, 'skip_setup', '--skip-setup'),
          ...flag(call, 'skip_pub_get', '--skip-pub-get'),
        ]);
      },
    );
    _tool(
      'global',
      'Set the global SDK version or unlink it',
      {
        'version': _version(),
        'force': BooleanSchema(),
        'unlink': BooleanSchema(),
      },
      (call, cancelled) {
        final unlink = boolArg(call, 'unlink') == true;
        final version = stringArg(call, 'version');
        if (unlink == (version != null)) {
          return _error('Supply exactly one of version or unlink=true.');
        }
        return _run(call, cancelled, 'global', [
          version ?? '--unlink',
          ...flag(call, 'force', '--force'),
        ], minutes: 2);
      },
    );
  }

  void _registerProxies() {
    for (final command in ['flutter', 'dart', 'exec', 'spawn']) {
      final prefix = switch (command) {
        'exec' => 'command',
        'spawn' => 'version',
        _ => null,
      };
      final args = command == 'spawn' ? 'flutter_args' : 'args';
      _tool(
        command,
        switch (command) {
          'exec' =>
            'Execute an arbitrary command in the project SDK environment',
          'spawn' => 'Run Flutter with a specified SDK version',
          _ => 'Run $command with the resolved project SDK',
        },
        {
          if (command == 'exec') 'command': StringSchema(pattern: r'\S'),
          if (command == 'spawn') 'version': _version(),
          args: ListSchema(items: StringSchema()),
          'cwd': _cwd(),
        },
        (call, cancelled) => _run(call, cancelled, command, [
          if (prefix != null) stringArg(call, prefix)!,
          ...listArg(call, args),
        ]),
        required: prefix == null ? null : [prefix],
      );
    }
  }

  Future<CallToolResult> _run(
    CallToolRequest call,
    Future<void>? cancelled,
    String command,
    List<String> args, {
    int minutes = 10,
  }) => _runner.run(
    [command, ...args],
    cwd: stringArg(call, 'cwd'),
    timeout: Duration(minutes: minutes),
    progressLabel: command,
    cancelled: cancelled,
    meta: call.meta,
  );
}

// FVM parses leading dashes as CLI options, including remove --all.
StringSchema _version() => StringSchema(
  pattern: r'^[^-\s]\S*$',
  description: 'Flutter version, channel or fork/version',
);

StringSchema _cwd() => StringSchema(
  pattern: r'\S',
  description: 'Working directory for the command',
);

CallToolResult _error(String message) =>
    CallToolResult(isError: true, content: [TextContent(text: message)]);
