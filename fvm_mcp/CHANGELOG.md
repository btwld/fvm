# Changelog

All notable changes to `fvm_mcp` will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## Unreleased

- Documented a compiled stdio launcher, corrected tool availability for FVM 3.2.0 and verified API output before returning success.
- Added request cancellation and disconnect cleanup. Malformed calls and unknown tools return sanitized JSON-RPC errors.
- Upgraded `dart_mcp` to 0.5.2 and added strict package analysis and a CI compilation check.
- Added the public `FvmTools` Dart library, a read-only server option and a cleanup preview for FVM 4.3.0 and newer.
- Fixed synchronous validation failures that prevented the server from compiling. Version arguments containing whitespace or starting with a dash are rejected before dispatch.
- Required a completed MCP handshake before listing or calling tools. Removal checks one installed SDK and installation respects setup defaults before FVM 4.0.1.
- Limited context and project responses to avoid disclosing environment variables, private remotes and dependency URLs. Project pubspec output now contains only the name, version and environment constraints.
- Bounded version detection and process shutdown, closed unused stdin, and improved Windows launcher handling. Error messages no longer append full command arguments or internal stack traces.

## 0.0.1-alpha.1 - 2026-02-13

### Added

- Initial public alpha release of the standalone `fvm_mcp` server.
- MCP tool surface for FVM JSON API, mutating commands, and command proxies.
- FVM version gating for JSON API support and non-interactive mutation support.
- Cross-platform CI checks for formatting, analysis, and tests under `fvm_mcp`.
- Automated GitHub release pipeline for `fvm_mcp` binaries (`fvm-mcp-v*` tags).

### Changed

- Default server-reported version set to `0.0.1-alpha.1`.
- Enabled pub.dev publishing by removing `publish_to: "none"` and adding
  package repository metadata.
- README expanded with source run instructions, binary install flow, and deployment plan.
