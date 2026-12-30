# 0003 Folder access without the sandbox

The copy for the App Store runs in the sandbox, see [0007](0007-app-store.md).

December 28, 2026, macOS 27.3, one Mac.

## Question

Which permissions does macOS ask for when Glider runs signed, with the hardened runtime and without the App Sandbox? Is Full Disk Access needed? The test app is in `Experiments/AccessProbe`.

## Measured

| Check | Result |
| --- | --- |
| iCloud Drive root, opened directly | Works after one prompt |
| iCloud app folders under `Library/Mobile Documents` | Top level readable |
| Desktop, Documents | Works after one prompt each |
| Downloads with the prompt denied | `EPERM`, as expected |
| The same folder chosen in the folder picker afterwards | Works, although the prompt had been denied |
| Wi-Fi name without location permission | No name |
| Wi-Fi name with location permission | Name returned |
| iCloud Drive after a rebuild with the same certificate | Works, no new prompt |
| Saved bookmark after a rebuild and relaunch | Resolves, not stale, folder readable |
| Folder on a network share | Readable |
| Mounting an SMB share with NetFS, login from the keychain, no login window allowed | Works, took about 1 second |
| Same share mounted a second time through another address | Gets a mount point of its own with a number added, here `home-1` |
| Full Disk Access | Was not granted during any of these checks |

## App folders

All 196 iCloud containers report a display name, so the name does not tell visible folders from hidden ones. The hidden flag (`UF_HIDDEN`) on the container does look usable: it is missing on iCloud Drive itself and on 9 app folders, and set on almost all others. Finder shows the same number, 9 app folders. The exception is iCloud's trash folder, which has no flag but a name that starts with a dot.

127 of the 196 containers have an offloaded `Documents` folder (`SF_DATALESS`). Folders can therefore be offloaded in practice, not only files.

## Consequences for Glider

- Full Disk Access is not needed for iCloud Drive, Desktop and Documents.
- The folder picker is the main way to grant access. It also helps after a prompt has been denied.
- Ordinary bookmarks are enough. Security-scoped bookmarks are not needed.
- Glider can connect a share by itself without showing a window. It must take the mount point from the answer of NetFS and never build it from the share name, because the name may be in use already.
- Glider treats an app folder as visible if its container has no hidden flag and its name does not start with a dot.
- The scan must handle offloaded folders. If a listing cannot be fetched, the inventory is incomplete.

## Open

- Whether a hidden container loses the flag once files are added. Until this is known, Glider checks the flag again before every run.
- What NetFS returns when the login is missing or wrong. `ShareError` treats `EAUTH`, `EACCES`, `ECANCELED`, -128 and the login errors from `NetFS.h` as a missing login. Until this is measured, another number would show up as an unreachable server
