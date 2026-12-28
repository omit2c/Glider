# Glider

Glider is a native macOS backup app for iCloud Drive and other folders. It copies many files at once, skips folders like `node_modules` and keeps every backed-up file readable in Finder.

**Glider is not ready for real backups.** There is no app yet. The project is at the stage of testing how iCloud Drive and SMB shares behave.

- [Design](docs/superpowers/specs/2026-12-28-glider-design.md)
- [Implementation plan](docs/superpowers/plans/2026-12-28-glider.md)
- [Results of experiments](docs/decisions)

## Build

You need macOS 15 or later and Xcode 27.3.

```sh
cd Engine
swift build
swift test
```

If `swift test` cannot find the Testing module, point it to Xcode:

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
```

## License

[MIT](LICENSE)
