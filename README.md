<picture>
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/banner.png">
  <img src="docs/images/banner.gif" alt="Files, folders and pictures made of dots fly into a spiral, and the Glider app icon forms out of it">
</picture>

# Glider

Glider is a native macOS backup app for iCloud Drive, OneDrive, other folders and the Photos library. It copies many files at once, skips folders like `node_modules` and keeps every backed-up file readable in Finder.

![A preset in Glider](docs/images/overview.png)

## What it does

- Keeps earlier versions, mirrors a folder or only adds files. You choose for each preset.
- Backs up files that are only in iCloud or OneDrive, and gives the space back afterwards.
- Runs on a schedule or when the drive or server is connected, and continues after an interruption.
- Restores single files, folders or everything, also on a new Mac.
- Reads a small part of the copies again after each backup and tells you if one is damaged.
- Is in English and German.

The [user guide](docs/guide.md) explains all of it.

## Install

You need macOS 15 or later. Glider was only used on a Mac with Apple silicon and macOS 27.3 so far. The download also contains a version for Intel Macs, which nobody has tried yet.

1. Download the disk image, `Glider-0.4.dmg`, from the [latest release](https://github.com/omit2c/Glider/releases/latest) and open it.
2. Drag Glider onto the Applications folder next to it. Then open Glider from your Applications folder and confirm that you want to open it.
3. Follow [The first backup](docs/guide.md#the-first-backup).

Glider is signed with a Developer ID and notarized, which means that Apple has checked it for malware. Versions before 0.4 were not. The checksum is on the release page, and `shasum -a 256 Glider-0.4.dmg` shows the one of your download.

Glider asks before it looks for updates, and installs none without your click.

If Glider says that it cannot be updated from where it is, macOS is running a hidden, read-only copy of it. Quit Glider, drag it from the Applications folder to the desktop in Finder, and drag it back.

## Before you rely on it

**Glider is new. Keep another backup, and restore a few files now and then to see that it works.**

What was tested, and how, is in the [acceptance report](docs/acceptance.md). Two points in it are still open. A restore was only checked on the same Mac with a new identity, not on a second Mac or in another user account. And how automatic backups behave when the Mac sleeps, when the server goes away and after login is only covered by tests with a simulated system.

Photo backups came with 0.2. They were tried with one library and up to 500 photos and videos at a time, not with a whole library. A library of 100,000 items and an iCloud that limits the downloads were only simulated. Videos in shared albums and more than one shared album were not tried with a real library.

OneDrive is new in 0.5. One work or school account was tried so far: 2,271 files were backed up and their space was freed again. The largest files were not reached yet, and going on after OneDrive was closed was only simulated. See the [measurements](docs/decisions/0008-onedrive.md).

Known limits:

- Glider only backs up while it is open. It can open at login and wait in the menu bar.
- The copies are normal files and not encrypted. If others can get at the drive or server, use an encrypted one.
- Only one Mac can write to a backup.
- It backs up folders, not the whole Mac, and makes no bootable copy.
- Photo backups need macOS 27. Glider restores photos to a folder and does not import them into Photos.
- Access control lists, and the tags and custom icons of folders, are not kept.
- Many small files are slow over a network. In our [measurements](docs/decisions/0005-speed.md), a NAS took about 9 of them per second. 100,000 would take about 3 hours. Excluding folders like `node_modules` helps most.
- Servers were only tested over SMB, with one Synology NAS.

## Privacy

Glider has no account, no analytics and no server of its own. Your files only go to the destination you choose.

- **Updates.** If you allow it, Glider asks GitHub once a day whether there is a new version. GitHub then sees your IP address and the version of Glider. Glider sends nothing else about your Mac.
- **Location.** macOS counts the name of a Wi-Fi network as a location. Glider only asks for it if you limit a preset to certain networks, and only uses it to compare the name.
- **The backup itself.** Next to your files, Glider stores the names of all files, your folders, exclusions and allowed Wi-Fi networks, and the name of your Mac. It stores no password.
- **Reports.** The activity log stays on your Mac. It contains file names, so look through it before you attach it to an issue.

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
SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=3 swift test
```

Without the limit, all tests start at once. They then need more threads than macOS gives to one process, and fail.

If `swift test` cannot find the Testing module, point it to Xcode:

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
```

## More

- [Changelog](CHANGELOG.md)
- [Contributing](CONTRIBUTING.md) and [reporting a security problem](SECURITY.md)
- [Design](docs/superpowers/specs/2026-12-28-glider-design.md) and [implementation plan](docs/superpowers/plans/2026-12-28-glider.md)
- [Results of experiments](docs/decisions)
- [Privacy](docs/privacy.md)
- [How to release a version](docs/releasing.md)

## License

[MIT](LICENSE). Released copies update themselves with [Sparkle](https://sparkle-project.org), which has [its own license](App/Licenses/Sparkle.txt).
