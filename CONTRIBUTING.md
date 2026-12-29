# Contributing

Problems, ideas, translations and code are welcome. For a problem or an idea, [open an issue](https://github.com/omit2c/Glider/issues/new/choose). Please report security problems [privately](SECURITY.md).

Before you start on a larger change, open an issue and ask. Glider handles other people's backups, so a change to copying, deleting or restoring needs a good reason and tests. The [design](docs/superpowers/specs/2026-12-28-glider-design.md) says how Glider is meant to work, and [docs/decisions](docs/decisions) has the measurements behind it.

## A pull request

1. Build the app and run the tests as described in the [README](README.md#build). You need no paid developer account.
2. Keep it to one topic, and say what changes for the user.
3. GitHub builds the app and runs the tests as well. That can take a while, because it does not always have a Mac free.

Your contribution is under the [MIT license](LICENSE) like the rest. Please follow the [code of conduct](CODE_OF_CONDUCT.md).

## Rules

Code, comments, commit messages and documentation are in English.

- Write a test first where there is behavior to test. Tests use temporary folders and never touch real iCloud or network data.
- Glider uses only frameworks that ship with macOS, and Sparkle for updates of the app. Please open an issue before adding a dependency.
- Commit no team IDs, certificate names, server names or home folder paths. Put your signing settings in `Config/Local.xcconfig`, which Git ignores.

## Where things are

`Engine/Sources/GliderEngine` does the work, `Engine/Sources/GliderState` holds what the app shows, `Engine/Sources/GliderPhotos` reads the Photos library, and `App` contains only views and texts. Every text a user can read belongs in `App`, so it ends up in `App/Localizable.xcstrings`. Building in Xcode adds new texts there.

The app is in English and German. If you add or change a text, translate it in the catalog, too. German says "du" and uses the words Preset, Backup, Ziel and Stand for preset, backup, destination and state. `App/InfoPlist.xcstrings` has the questions macOS asks for permissions, and `App/AppShortcuts.xcstrings` has the phrases for Siri. To see the app in German, start it with `-AppleLanguages "(de)"`. More languages are welcome.

## Trying it out

To try the app without touching your presets, start a debug build with another folder for its data:

```sh
GLIDER_FOLDER=/tmp/glider build/Build/Products/Debug/Glider.app/Contents/MacOS/Glider
```

A debug build with another bundle ID (`GLIDER_BUNDLE_ID`) has a data folder of its own, too. That is the better way for photos, because macOS then asks for access for this copy alone. To back up only 40 items of the library, the newest and the oldest ones, run `defaults write <bundle ID> PhotoSample 40` first. Tests use `FakePhotoLibrary` and never the real one.

`glider-dev` contains probes that create, download and delete test files. They only work inside a folder named `Glider Test`.
