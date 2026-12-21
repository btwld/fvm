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

When you run `fvm use`, FVM looks for the nearest `melos.yaml` or existing
`melos` mapping in `pubspec.yaml`, up to and including the Git root. If both
exist in the same directory, FVM uses `melos.yaml`.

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

2. To manually set the SDK path in `melos.yaml`:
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
