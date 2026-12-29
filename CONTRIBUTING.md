# Contributing

Code, comments, commit messages and documentation are in English.

- Write a test first where there is behavior to test. Tests use temporary folders and never touch real iCloud or network data.
- Glider uses only frameworks that ship with macOS, and Sparkle for updates of the app. Please open an issue before adding a dependency.
- Commit no team IDs, certificate names, server names or home folder paths. Put your signing settings in `Config/Local.xcconfig`, which Git ignores.

`Engine/Sources/GliderEngine` does the work, `Engine/Sources/GliderState` holds what the app shows, and `App` contains only views and texts. Every text a user can read belongs in `App`, so it ends up in `App/Localizable.xcstrings`. Building in Xcode adds new texts there.

To try the app without touching your presets, start a debug build with another folder for its data:

```sh
GLIDER_FOLDER=/tmp/glider build/Build/Products/Debug/Glider.app/Contents/MacOS/Glider
```

`glider-dev` contains probes that create, download and delete test files. They only work inside a folder named `Glider Test`.
