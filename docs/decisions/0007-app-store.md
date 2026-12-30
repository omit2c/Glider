# 0007 A copy for the App Store

December 30, 2026, macOS 27.3, one Mac.

## Decision

Glider has a second target, **Glider App Store**. It is built from the same code, but runs in the App Sandbox, has no Sparkle and has a bundle ID of its own. The copy from GitHub stays as it is.

- `Sandbox.isActive` decides at run time how folders are opened. `APP_STORE` only leaves out what must not be in the app: Sparkle and everything about updates.
- The ID is different, because macOS mixes up two copies with the same one. The two copies share no presets. A backup of one can be connected in the other with **Connect Existing Backup**, which asks before it takes the backup over.

## Measured

With signed test programs in the sandbox, and with the engine itself: two backups to a disk image, which was mounted at another path in between, and a restore to the original place.

| Check | Result |
| --- | --- |
| A folder from a security-scoped bookmark after a relaunch | Can be read and written |
| The same after its volume was mounted at another path | Works, if the bookmark is resolved again |
| Opening the folder around a chosen one | Refused. Looking at its attributes works |
| `fsync_volume_np` | Refused, also for local volumes |
| Files that Glider creates in a chosen folder | Get `com.apple.quarantine`, which Glider cannot remove |
| The same with the entitlement `files.user-selected.executable` | No quarantine |
| The same in the temporary folder of the system | Quarantine, also with the entitlement |
| NetFS without the entitlement `network.client` | Refused |
| NetFS with it | Reaches the network. No real share was tried |
| A folder picker that starts in `Library/Mobile Documents` | Goes to iCloud Drive instead |

## Consequences

- `FolderReference` uses security-scoped bookmarks in the sandbox. Glider keeps a folder open to itself until it quits.
- No volume can be flushed at once. Glider treats local volumes like servers, see [0004](0004-icloud-release.md): it flushes each file, then a marker, and reads a copy back before it releases a download from iCloud.
- Without the entitlement for executable files, macOS would block apps and scripts that come out of a backup.
- A restore builds its files in a hidden folder inside the target, not in the temporary folder of the system. If Glider crashes, this folder stays: `.Glider-….nosync`.
- Every folder has to be chosen in the panel. **iCloud Drive…**, **Desktop…** and **Documents…** only open it at the right place.
- Glider cannot see which apps have a folder in iCloud Drive. The user selects these folders once, and new ones are not added automatically.
- To connect a backup, the user chooses `Glider Backups` or a folder above it. The folder of the backup itself is not enough.

## Open

These need a person, a real server or real iCloud data:

- Whether macOS downloads and releases files in iCloud Drive for a sandboxed app.
- Whether the panel returns the folder of an app when it is selected in iCloud Drive.
- Connecting a share again with the login from the keychain, and whether the sandbox lets Glider read the address of a share.
- Photos, the name of the Wi-Fi network, open at login, Shortcuts and Live Activities.
- How much slower many small files are on a local drive, now that each one is flushed.
