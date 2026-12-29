<img src="docs/icon.png" width="128" alt="Glider app icon">

# Glider

Glider is a native macOS backup app for iCloud Drive, other folders and the Photos library. It copies many files at once, skips folders like `node_modules` and keeps every backed-up file readable in Finder.

![A preset in Glider](docs/images/overview.png)

**Glider is not ready for real backups.** The app runs, also on a schedule, but nobody has used it for real data yet. Keep your other backups.

- [User guide](docs/guide.md)
- [Design](docs/superpowers/specs/2026-12-28-glider-design.md)
- [Implementation plan](docs/superpowers/plans/2026-12-28-glider.md)
- [Results of experiments](docs/decisions)
- [Acceptance of the first version](docs/acceptance.md)
- [How to release a version](docs/releasing.md)

## Build

You need macOS 15 or later and Xcode 27.3. Backing up photos needs macOS 27.

```sh
xcodebuild -project Glider.xcodeproj -scheme Glider -derivedDataPath build build
open build/Build/Products/Debug/Glider.app
```

You can also open `Glider.xcodeproj` in Xcode. macOS asks for folder access again after each build unless you sign the app. To do that, put your team and identity in `Config/Local.xcconfig`, see `Config/Base.xcconfig`.

The engine and its tests build without Xcode's app project:

```sh
cd Engine
swift test
```

If `swift test` cannot find the Testing module, point it to Xcode:

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
```

## License

[MIT](LICENSE). Released copies update themselves with [Sparkle](https://sparkle-project.org), which has [its own license](App/Licenses/Sparkle.txt).
