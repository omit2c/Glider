# Contributing

Code, comments, commit messages and documentation are in English.

- Write a test first where there is behavior to test. Tests use temporary folders and never touch real iCloud or network data.
- Glider uses only frameworks that ship with macOS, and Sparkle for updates of the app. Please open an issue before adding a dependency.
- Commit no team IDs, certificate names, server names or home folder paths. Put your signing settings in `Config/Local.xcconfig`, which Git ignores.

`Engine/Sources/GliderEngine` does the work, `Engine/Sources/GliderState` holds what the app shows, `Engine/Sources/GliderPhotos` reads the Photos library, and `App` contains only views and texts. Every text a user can read belongs in `App`, so it ends up in `App/Localizable.xcstrings`. Building in Xcode adds new texts there.

The app is in English and German. If you add or change a text, translate it in the catalog, too. German says "du" and uses the words Preset, Backup, Ziel and Stand for preset, backup, destination and state. `App/InfoPlist.xcstrings` has the questions macOS asks for permissions, and `App/AppShortcuts.xcstrings` has the phrases for Siri. To see the app in German, start it with `-AppleLanguages "(de)"`. More languages are welcome.

To try the app without touching your presets, start a debug build with another folder for its data:

```sh
GLIDER_FOLDER=/tmp/glider build/Build/Products/Debug/Glider.app/Contents/MacOS/Glider
```

A debug build with another bundle ID (`GLIDER_BUNDLE_ID`) has a data folder of its own, too. That is the better way for photos, because macOS then asks for access for this copy alone. To back up only 40 items of the library, the newest and the oldest ones, run `defaults write <bundle ID> PhotoSample 40` first. Tests use `FakePhotoLibrary` and never the real one.

`glider-dev` contains probes that create, download and delete test files. They only work inside a folder named `Glider Test`.
