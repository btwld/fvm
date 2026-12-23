# fvm_mcp

Use [Flutter Version Manager](https://github.com/btwld/fvm) from an MCP client over stdio or directly from a Dart agent. Both entry points share the same tool descriptions, argument validation and FVM version checks.

Install FVM on `PATH` first. Building from source and using the Dart library require Dart 3.9 or later, below 4.0.

## Run the server

Build the executable from the repository root. On Windows, name the output `build/fvm_mcp.exe`.

```sh
cd fvm_mcp
dart pub get --enforce-lockfile
mkdir -p build
dart compile exe bin/fvm_mcp.dart -o build/fvm_mcp
```

Set the client's command to the absolute path of the compiled executable.

```json
{
  "command": "/absolute/path/to/fvm_mcp/build/fvm_mcp",
  "args": ["--read-only"]
}
```

The server reads newline-delimited JSON-RPC messages on stdin. Stdout is reserved for protocol messages. Dart 3.9 and 3.10 can print dependency diagnostics to stdout when launching a globally activated path package. The compiled executable avoids this startup output.

Use a client that supports the MCP `initialize` handshake through revision `2025-11-25`. Clients using `server/discover` must support falling back to that handshake.

**Omitting `--read-only` preserves full access.** Full access includes `fvm.exec`, which can run arbitrary commands with the server user's permissions. Use it only with trusted clients and projects. Prefer a trusted native `fvm.exe` on Windows. Batch launchers reject shell-sensitive arguments.

## Use the Dart agent library

From a Dart package, point `fvm_mcp` at this source tree.

```yaml
dependencies:
  fvm_mcp:
    path: ../fvm/fvm_mcp
```

Import the public library. Call `FvmTools.discover()` once and offer only the returned `tools` to the agent. A host may supply an absolute path to a trusted executable through `executable`.

```dart
import 'package:fvm_mcp/fvm_mcp.dart';

Future<CallToolResult> inspectCache() async {
  final agent = await FvmTools.discover();
  return agent.callTool(CallToolRequest(
    name: 'fvm.api.list',
    arguments: {'skip_size_calculation': true},
  ));
}
```

Run [the example](example/agent.dart) with `dart run example/agent.dart`. No model credentials or background service are required. The library defaults to read-only. Pass `readOnly: false` only when your host authorizes mutations and arbitrary commands. Check `result.isError == true` before consuming text as JSON.

Hosts that already have an MCP stream can use `FvmMcpServer.start(channel: channel, readOnly: true)` and await `server.done`. As with the standalone binary, omitting the flag on this transport preserves full access.

## Tool availability

| FVM | Tools | Access |
| --- | --- | --- |
| 3.1.2+ | `fvm.api.list`, `fvm.api.releases`, `fvm.api.context` | Queries |
| 4.0+ | `fvm.api.project` | Query. With 3.1.2–3.x this needs full access because loading a legacy project can migrate its config. |
| 4.3.0+ | `fvm.api.cleanup` | Preview upgrades, unused versions and removal candidates. No SDK is removed. |
| 3.2.1+ | `fvm.install`, `fvm.remove`, `fvm.use`, `fvm.global` | Full access, with `--fvm-skip-input` |
| All detected versions | `fvm.flutter`, `fvm.dart`, `fvm.exec`, `fvm.spawn` | Full access |

- `fvm.remove` checks the cache in the requested working directory and requires one exact installed SDK name, such as `stable` or `team/stable`. FVM 3.x also requires SDK version metadata. Bulk removal is unavailable. For `fvm.global` choose one of `version` or `unlink: true`.
- `fvm.api.context` includes selected settings and paths. Environment variables, raw configuration and private remotes are omitted even when the installed CLI predates this protection.
- `fvm.api.project` omits the configured Flutter remote and reduces the pubspec to name, version and SDK constraints. Always check the returned project path. FVM can resolve an ancestor or fall back to the working directory.
- Read-only mode restricts callable tools. It does not isolate local files or the network. Paths may identify users and projects, release lookups can contact Flutter, and older FVM versions can perform startup checks. Proxy output comes from the invoked program and may contain sensitive data.
- FVM 3.2.0 rejects `--fvm-skip-input`. Its proxies run without the flag. Use FVM 4.3.2+ for PATH fallback when no project or global SDK is selected. On 4.0.0, 4.3.0 and 4.3.1 a successful `fvm.exec` can return empty stdout in this case.
- JSON tools report an error on malformed stdout, including legacy warnings before the JSON. Check for a deprecated `FVM_HOME` setting if this occurs.
- Supply a progress token for updates on mutations and proxy commands. Send `notifications/cancelled` with the original request ID to cancel one running command. Dart hosts can pass `cancelled: completer.future` to `callTool` and complete it to request cancellation. Disconnects cancel outstanding server calls.
- Cancellation and timeouts stop the direct child. On POSIX the server requests signal forwarding from compatible FVM versions. Older CLIs, wrappers and detached descendants may leave processes running. Check project state before retrying a write. Cancellation cannot undo changes already made.

## Development and release

```sh
dart pub get --enforce-lockfile
dart format --output=none --set-exit-if-changed .
dart analyze --fatal-infos
dart test
mkdir -p build
dart compile exe bin/fvm_mcp.dart -o build/fvm_mcp
```

The [release workflow](../.github/workflows/release-fvm-mcp.yml) currently builds Linux x64 archives and SHA256 checksums. A release tag `fvm-mcp-v<version>` must match the package version, the server's default `FVM_MCP_VERSION` and a [changelog](CHANGELOG.md) heading.

## License

MIT
