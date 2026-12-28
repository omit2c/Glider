# Glider Access Probe

A small test app that shows which permissions macOS asks for when Glider reads iCloud Drive, other folders and network shares. It is signed, uses the hardened runtime and runs without the App Sandbox. Nothing runs until you click a button.

## Build

You need Xcode 27.3 and a code signing identity. List yours with `security find-identity -v -p codesigning`.

```sh
export DEVELOPER_DIR=/path/to/Xcode.app/Contents/Developer   # only if xcode-select points elsewhere
SIGN_IDENTITY=<hash or name> BUILD_NUMBER=1 ./build.sh
```

`BUILD_NUMBER` defaults to 1. To see whether permissions survive a rebuild, build again with the same identity and a different number, then repeat the checks.

## Run

```sh
open "build/Glider Access Probe.app"
```

Start it with `open` or from Finder. If you run the binary inside the bundle from a terminal, macOS attributes the permissions to the terminal app instead.

The window and `~/Library/Logs/GliderAccessProbe.log` show the same lines. Each check logs its start and duration. A long duration usually means that a permission prompt was open.

## Checks

| Button | What it does |
| --- | --- |
| iCloud Drive | Counts the entries in the iCloud Drive root. |
| iCloud app folders | Runs `ICloudProbe.listAppFolders` on `~/Library/Mobile Documents`. |
| iCloud probe | Creates the folder `Glider Test` in iCloud Drive if it is missing, then runs `ICloudProbe` in it. |
| iCloud backup check | Uses the same folder and runs `ICloudCheck`: whole backup runs with files that are downloaded, backed up to a temporary folder and released again. Takes a few minutes. The last line says `RESULT PASS` or `RESULT FAIL`. |
| Desktop, Documents, Downloads | Counts the top-level entries of that folder. |
| Network folder | Counts the entries of the folder you typed in and logs the volume type. |
| Mount SMB | Mounts the `smb://` URL with the login saved in the keychain and no login window. An already mounted share reports `EEXIST` (errno 17). The app never unmounts anything. The log shows `<share>` instead of the URL, but it does show the mount point, which contains the share name. |
| Pick folder | Counts the entries of a folder you choose and saves a plain bookmark for it. |
| Open saved bookmark | Resolves that bookmark and counts the entries again. Quit and reopen the app first. It does not mount missing volumes. |
| Wi-Fi name | Asks for the Wi-Fi name before and after requesting location access. The log only says whether a name was returned. |
| Full Disk Access | Opens `/Library/Preferences/com.apple.TimeMachine.plist` and closes it without reading it. macOS refuses this without Full Disk Access. It is an indicator, not an official query, and the attempt may add the app to the Full Disk Access list in System Settings, switched off. |

The two checks with test files are the only ones that write outside the app's own log and settings.

The access checks log counts and error codes, never file names. What `ICloudProbe` logs is up to that module. Read the log before you share it.

`ICloudProbe` has its own time limits, 30 seconds for listing the app folders. If a permission prompt stays open longer, the check reports a timeout. Answer the prompt and click the button again.

A folder picker result only means something for a folder whose direct check was denied before.

The app has one entitlement, for location. Apps with the hardened runtime declare it to ask for location access, which macOS requires for the Wi-Fi name.

## Remove

Quit the app, then:

```sh
rm -rf build .build
rm -f ~/Library/Logs/GliderAccessProbe.log
defaults delete org.example.glider-access-probe
```

`defaults` reports an error if the app never saved any settings. You can switch off the app's permissions in System Settings under Privacy & Security. If you ran the iCloud probe, delete `Glider Test` in iCloud Drive yourself. A share mounted by the app stays mounted until you eject it.
