# FVM GitHub Workflows

## Hosted runner policy

FVM CLI version tag pushes publish macOS and Windows downloads and update
Homebrew and Chocolatey after the core release succeeds. Manual dispatches
of the release workflow skip those two platform jobs. Standalone macOS,
Windows, Homebrew and ARM64 smoke jobs remain paused.

Regular CLI tests and MCP releases run on Linux. The MCP compatibility
matrix also exercises Windows on MCP and workflow changes or a manual run.
To test the full CLI and MCP packages on macOS and Windows, select **native**
in a manual **Test CLI** run or use
`gh workflow run test.yml --ref <branch> -f native=true`. This also runs the
live release feed and schema checks (`dart test -t network`) on a separate
Linux runner. That job then installs Flutter and runs the SDK tests one file
at a time because they share a Git mirror.

## Draft pull requests

`test.yml`, `test-install.yml`, `test-docs.yml`, and `test-docker.yml` use the
`pull_request` trigger. Each listens for `opened`, `synchronize`, `reopened`,
and `ready_for_review`. Every job in those workflows is skipped while
`github.event.pull_request.draft` is true, including scope selection and
validation. Push, schedule, manual dispatch, and reusable release calls are
unchanged. Marking the pull request ready for review runs CI. A draft run
skips jobs; it does not fail a gate job.

## Flutter release feeds

`data.yaml` refreshes the macOS, Windows, and Linux JSON release feeds hourly
at minute 17, or on manual dispatch. It validates all three responses before
changing files and commits changed feeds together. Semantically unchanged JSON
does not create a commit. The Python fetcher and its offline failure/no-change
tests live under `.github/scripts/`; Deno and the retired Flat action are no
longer required.

## Active Workflows

### `release.yml`
**Trigger**: Git tag push with `v*` pattern + manual dispatch
**Purpose**: Main deployment pipeline triggered by pushing a version tag
**Process**:
1. **Test** - Run all tests and quality checks
2. **Release** - Create GitHub release and deploy core packages:
   - 📦 pub.dev
   - 🐧 GitHub Linux binaries
   - Uses cli_pkg's `pkg-github-release` to create GitHub release from CHANGELOG
3. **Deploy** - Docker requires a verified CLI release tag and a successful core release. Native jobs require a `v*` tag push.
   - 🍎 GitHub macOS binaries + Homebrew
   - 🪟 GitHub Windows binaries + Chocolatey
   - 🐳 Docker Hub

> Release Grinder tasks now live in `tool/release_tool` and require Dart SDK ≥ 3.8.
> Run release commands from that directory (e.g. `cd tool/release_tool && dart pub get && dart run grinder pkg-github-release`).
> CI pins the release toolchain via `RELEASE_DART_SDK` (currently `3.9.0`).
> The [Homebrew formula](https://github.com/btwld/homebrew-fvm/blob/master/fvm.rb)
> pins its own SDK to compile the CLI from source.

**Usage**:
1. Update `pubspec.yaml` version
2. Update `CHANGELOG.md` with release notes
3. Run `dart run build_runner build` to generate version.dart
4. Commit changes
5. Tag with `v` prefix: `git tag v4.0.0-beta.3`
6. Push tag: `git push origin v4.0.0-beta.3`
7. Verify Linux, macOS and Windows downloads, pub.dev, Docker, Homebrew and Chocolatey.

### `release-fvm-mcp.yml`
**Trigger**: Git tag push with `fvm-mcp-v*` pattern + manual dispatch  
**Purpose**: Build and publish `fvm_mcp` standalone binaries to GitHub Releases
**Process**:
1. **Validate** - Enforce release tag format and version consistency:
   - Tag must match `fvm-mcp-v<semver>`
   - Tag version must match `fvm_mcp/pubspec.yaml`
   - Tag version must match `fvm_mcp/lib/src/server.dart` default server version
2. **Build** - Compile Linux binaries; the other runner entries are paused:
   - 🐧 Linux (`tar.gz`)
   - 🍎 macOS (`tar.gz`)
   - 🪟 Windows (`zip`)
3. **Publish** - Create/update GitHub release and upload:
   - Platform archives
   - `SHA256SUMS` integrity file

**Usage**:
1. Update `fvm_mcp/pubspec.yaml` version
2. Update `fvm_mcp/lib/src/server.dart` `FVM_MCP_VERSION` default
3. Add/update `fvm_mcp/CHANGELOG.md` entry for that exact version
4. Commit changes
5. Tag with MCP prefix: `git tag fvm-mcp-v0.0.1-alpha.1`
6. Push tag: `git push origin fvm-mcp-v0.0.1-alpha.1`
7. `release-fvm-mcp.yml` publishes release assets automatically

### `test.yml`
**Trigger**: Push, non-draft pull request, workflow_call, manual dispatch  
**Purpose**: Run all tests and quality checks  
**Used by**: Other workflows for validation before deployment

The CLI runs the fast suite and a separate Git suite restricted to local
repositories. Linux also verifies generated files after the tests. To repeat
these checks locally, start with the committed lockfile and run

```sh
dart pub get --enforce-lockfile
dart test -x "sdk || network || git || integration || migration"
GIT_ALLOW_PROTOCOL=file dart test -t git -x "sdk || network || integration || migration"
dart test test/ensure_build_test.dart
```

The last command regenerates the mappers and `lib/src/version.dart`.
Review and commit any generated changes alongside their source changes.

### `test-docker.yml`

CLI, dependency and Docker changes trigger a read-only build. The job checks
the complete OCI index, then runs both the Linux AMD64 and ARM64 binaries
offline. The image platforms, executable architectures and CLI versions must agree.

On a CLI release tag, `release.yml` calls the same workflow from the tagged commit.
The publishing job checks the same-run archive checksum and index digest before
login, copies the complete index to the version tag, and verifies its remote digest.
A conflicting existing tag fails the job. A matching digest makes a retry a no-op.
Pull request archives are never published.

### `test-install.yml` 
**Trigger**: Push and non-draft pull request when install scripts change, plus manual dispatch  
**Purpose**: Test FVM installation across different platforms

## Standalone Deploy Workflows

### Platform-Specific Deploy Workflows
- `deploy_docker.yml` - Manual promotion of an approved Docker release to `latest`
- `deploy_homebrew.yml` - Standalone Homebrew updates  
- `deploy_macos.yml` - Standalone macOS deployment
- `deploy_windows.yml` - Standalone Windows deployment

## Recommended Release Process

### 🚀 Standard Release (Recommended)

1. **Prepare Release**
   - Update `pubspec.yaml` with new version number
   - Update `CHANGELOG.md` with release notes (use traditional format with bullet points)
   - Run `dart run build_runner build --delete-conflicting-outputs` to generate `lib/src/version.dart`
   - Commit all changes: `git commit -m "chore: prepare vX.Y.Z release"`

2. **Create and Push Tag**
   - Create tag: `git tag vX.Y.Z` (e.g., `v4.0.0-beta.3`)
   - Push tag: `git push origin vX.Y.Z`

3. **Automatic Deployment**
   - `release.yml` triggers automatically on tag push
   - cli_pkg creates GitHub release from CHANGELOG content
   - Monitor progress in [Actions](https://github.com/btwld/fvm/actions)
   - Confirm that both native jobs have uploaded their archives before announcing the release

### 🧩 FVM MCP Release (Standalone)

1. **Prepare MCP version**
   - Update `fvm_mcp/pubspec.yaml` version (for example `0.0.1-alpha.1`)
   - Update `fvm_mcp/lib/src/server.dart` default `FVM_MCP_VERSION`
   - Add a matching section in `fvm_mcp/CHANGELOG.md`
   - Commit changes

2. **Create and Push MCP Tag**
   - Create tag: `git tag fvm-mcp-vX.Y.Z` or `git tag fvm-mcp-vX.Y.Z-alpha.N`
   - Push tag: `git push origin fvm-mcp-vX.Y.Z`

3. **Automatic MCP Deployment**
   - `release-fvm-mcp.yml` validates version alignment
   - Builds Linux standalone binaries; macOS and Windows are paused
   - Publishes assets and checksums to the tagged GitHub release

### ⚡ Emergency Release (Alternative)

Run `deploy_docker.yml` on the default branch to move `latest`. Supply the
`v`-prefixed tag and the `sha256:` index digest from the successful Docker release
job summary. To roll back, promote a previous verified release the same way.
The job records the old digest before promotion and attempts to restore it
on failure if the new digest is live. If the job is interrupted, verify the
current tag against the recorded digest before retrying.

Retry failed native jobs from the original CLI tag run. The standalone native deployment workflows remain paused.

## Version Management

- **Version Source**: `pubspec.yaml` (manually updated before tagging)
- **Tag Format (FVM CLI)**: Must follow semver with `v` prefix: `v4.0.0-beta.2`
- **Tag Format (FVM MCP)**: Must follow semver with `fvm-mcp-v` prefix: `fvm-mcp-v0.0.1-alpha.1`
- **CHANGELOG**: cli_pkg reads CHANGELOG.md to populate GitHub release notes
- **Generated Files**: `lib/src/version.dart` is generated by build_runner from pubspec.yaml

## Troubleshooting

### Workflow doesn't trigger
- Ensure tag is pushed to remote (not just created locally)
- Check that tag follows the correct pattern for the workflow:
  - `v*` for `release.yml`
  - `fvm-mcp-v*` for `release-fvm-mcp.yml`
- Verify all required secrets are configured

### Binary upload fails
- Check if GitHub release exists with matching tag
- Verify `GITHUB_TOKEN` has release permissions
- Ensure standalone binaries built successfully

### Platform deployment fails
- Check platform-specific tokens (Chocolatey, Homebrew, Docker)
- Verify runner OS matches deployment target
- Review build logs for specific error details



### Integration scope

`Test CLI` keeps root, MCP and release-tool unit tests on every non-draft run.
Draft pull requests skip every job. Only non-draft PRs changing exclusively
`fvm_mcp/`, `tool/release_tool/` and optional root Markdown skip the
SDK-download integration and v3 migration jobs. This
uses the verified PR merge diff rather than a branch-name exception. Any CLI,
dependency, shared fixture, tooling, workflow or unknown path runs both heavy
suites. Main/develop pushes, manual and reusable workflow calls always run
them; missing or uncertain Git history also requests the full suites.
