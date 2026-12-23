# fvm

[![Test CLI](https://img.shields.io/github/actions/workflow/status/btwld/fvm/test.yml?branch=main&label=Test%20CLI&style=for-the-badge&logo=GitHub)](https://github.com/btwld/fvm/actions/workflows/test.yml)
![GitHub stars](https://img.shields.io/github/stars/btwld/fvm?style=for-the-badge&logo=GitHub&logoColor=black&labelColor=white&color=dddddd)
[![Pub Version](https://img.shields.io/pub/v/fvm?label=version&style=for-the-badge&logo=dart&logoColor=3DB0F3&labelColor=white&color=3DB0F3)](https://pub.dev/packages/fvm/changelog)
[![Pub Likes](https://img.shields.io/pub/likes/fvm?style=for-the-badge&logo=dart&logoColor=3DB0F3&label=Pub%20Likes&labelColor=white&color=3DB0F3)](https://pub.dev/packages/fvm/score)
[![Pub Points](https://img.shields.io/pub/points/fvm?style=for-the-badge&logo=dart&logoColor=3DB0F3&label=Points&labelColor=white&color=3DB0F3)](https://pub.dev/packages/fvm/score)
[![All Contributors](https://img.shields.io/github/contributors/btwld/fvm?style=for-the-badge&color=018D5B&labelColor=004F32)](https://github.com/btwld/fvm/graphs/contributors)
[![MIT License](https://img.shields.io/github/license/btwld/fvm?style=for-the-badge&color=FF2E00&labelColor=CB2500)](https://github.com/btwld/fvm/blob/main/LICENSE)
[![Codecov](https://img.shields.io/codecov/c/github/btwld/fvm?style=for-the-badge&color=FFD43A&labelColor=F3BE00)](https://app.codecov.io/gh/btwld/fvm)
[![Awesome Flutter](https://img.shields.io/badge/awesome-flutter-8A00CB?style=for-the-badge&color=8A00CB&labelColor=630092)](https://github.com/Solido/awesome-flutter)

FVM manages Flutter SDK versions per project. Switch between Flutter versions instantly without reinstalling, making it easy to test new releases and maintain consistent builds across your team.

## Why FVM?

- Need for simultaneous use of multiple Flutter SDKs.
- SDK testing requires constant [channel](https://github.com/flutter/flutter/wiki/Flutter-build-release-channels) switching.
- Channel switches are slow and need repeated reinstalls.
- Difficulty managing the latest successful SDK version used in an app.
- Flutter's major updates demand total app migration.
- Inconsistencies occur in development environments within teams.

For more information, read the [Getting Started guide](https://fvm.app/documentation/getting-started).

## Release Process (For Maintainers)

Pushing a CLI version tag starts the [release workflow](.github/workflows/release.yml).

### Creating a New Release

1. Update `pubspec.yaml` and the first heading in `CHANGELOG.md` to the same
   version. Run `dart run build_runner build --delete-conflicting-outputs`
   to regenerate `lib/src/version.dart`. Merge the reviewed changes and verify CI.
2. Tag the tested commit with the version prefixed by `v` and push that tag.
   For example, pushing `v4.3.3` starts the workflow for version `4.3.3`.
   The release tool creates the GitHub release from the changelog.
3. Monitor [Actions](https://github.com/btwld/fvm/actions/workflows/release.yml).
   Check the Linux, macOS and Windows archives, pub.dev, Homebrew, Chocolatey
   and Docker before announcing the release.

> **Dart SDK requirements:** Day-to-day development now targets the
> repository SDK constraint (`>=3.6.0 <4.0.0`). Release automation lives under
> `tool/release_tool/` and requires Dart SDK `>=3.8.0`. CI pins this higher tool
> chain via the `RELEASE_DART_SDK` environment variable (currently `3.9.0`).
> The Homebrew formula selects its own Dart SDK for source builds.
> If you run release tasks locally, switch to a Dart SDK `3.8.0` or newer
> before executing commands from `tool/release_tool/`.

### Emergency Releases

Use the same tag process for hotfixes. For a failed native deployment, retry
the failed job from the original tag run. Manual dispatch of the release
workflow skips macOS and Windows, including Homebrew and Chocolatey.

See [Workflow Documentation](.github/workflows/README.md) for detailed information.

## Contributors

<a href="https://github.com/btwld/fvm/graphs/contributors">
  <img src="https://contrib.rocks/image?repo=btwld/fvm" />
</a>

---

Checkout Flutter Sidekick. [Read more about it here.](https://github.com/leoafarias/sidekick)

## Troubleshooting

Please view our [FAQ](https://fvm.app/documentation/getting-started/faq).

## License

This project is licensed under the MIT License; see [LICENSE](LICENSE) file for details.
