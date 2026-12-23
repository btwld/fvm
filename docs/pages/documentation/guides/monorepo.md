---
id: monorepo
title: Monorepo support
---

# Monorepo support

FVM ensures all projects in a monorepo use the same Flutter SDK version, preventing compatibility issues and simplifying development. Here's how to set up FVM in common monorepo configurations:

## Melos: Monorepo with a Shared `pubspec.yaml`

A shared `pubspec.yaml` at the monorepo's root is beneficial for projects with common dependencies, ensuring they all adhere to a unified Flutter SDK version.

Melos requires a `pubspec.yaml` at the root of the monorepo. Running `fvm use` at the root of the monorepo will generate a `.fvmrc` file at the root, allowing all packages to use the same Flutter SDK version.

### Automatic Melos Configuration

When you run `fvm use` in a Dart workspace member, FVM looks for the owning
workspace root. Melos 7 and 8 read `melos.sdkPath` from the root `pubspec.yaml`.
Melos 6 uses `sdkPath` in `melos.yaml`. FVM checks local dependency and lockfile
information without installing Melos. It stops at independent workspaces and
Git boundaries. To update an ancestor with a `workspace` list, FVM checks
`resolution: workspace` and the matching entry at each level. It recognizes
literal paths and whole-segment wildcards such as `apps/*`. For more complex
patterns, run `fvm use` at the workspace root.

If a local `pubspec_overrides.yaml` sets or clears `workspace` or `resolution`
at any level, FVM warns and skips the edit. FVM also skips the edit when
conflicting files leave the Melos version unclear or the selected SDK link
is unavailable.

Changing the workspace SDK affects all members. For example, pinning an SDK
inside `apps/client` can set the root path to `apps/client/.fvm/flutter_sdk`.
Prefer pinning at the root when all members share one SDK. Melos gives
`--sdk-path` priority over `MELOS_SDK_PATH`, then uses the configured path.

FVM asks before adding `sdkPath` or changing an existing FVM path. The path is
relative to the file that contains the Melos configuration. Declining the
prompt or skipping input leaves the file unchanged. FVM preserves custom SDK
paths and leaves workspace members and SDK constraints alone.

For a root project with Melos in `pubspec.yaml`, the setting appears under `melos`.

```yaml
melos:
  sdkPath: .fvm/flutter_sdk
```

### Manual Configuration

If you prefer to manage the configuration manually or want to disable automatic updates:

1. To disable Melos updates for a project:
   ```json
   // .fvmrc
   {
     "flutter": "3.19.0",
     "updateMelosSettings": false
   }
   ```

2. For Melos 6, set the SDK path in `melos.yaml` manually.
   ```yaml
   name: my_workspace
   packages:
     - packages/**
   sdkPath: .fvm/flutter_sdk  # Points to FVM-managed Flutter SDK
   ```

For detailed configuration instructions, refer to the [sdkPath](https://melos.invertase.dev/~melos-latest/configuration/overview#sdkpath) in Melos documentation.

## Project with Subfolders

This setup involves repositories segmented into subfolders, with each housing a distinct Flutter project, and lacking a unified monorepo management tool.

Run `fvm use` at the root folder of the Flutter projects to generate a `.fvmrc` file. Now, each project can use the same Flutter SDK version.
