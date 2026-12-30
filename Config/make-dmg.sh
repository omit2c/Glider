#!/bin/sh
# Packs Glider.app into the disk image people download: Config/make-dmg.sh <Glider.app> <Glider-x.y.dmg>
# Finder arranges the window, so it opens for a moment, and macOS may ask whether Finder may be controlled.
set -eu

app=$1 image=$2
here=$(cd "$(dirname "$0")" && pwd)
volume=/Volumes/Glider
[ ! -e "$volume" ] || { echo "Eject $volume first." >&2; exit 1; }
[ ! -e "$image" ] || { echo "$image already exists." >&2; exit 1; }

work=$(mktemp -d)
trap '[ ! -e "$work/mounted" ] || hdiutil detach -quiet -force "$volume" || true; rm -rf "$work"' EXIT

mkdir -p "$work/files/.background"
ditto "$app" "$work/files/Glider.app"
ln -s /Applications "$work/files/Applications"
cp "$here/dmg-background.tiff" "$work/files/.background/background.tiff"
hdiutil create -quiet -srcfolder "$work/files" -volname Glider -fs HFS+ -format UDRW "$work/draft.dmg"
hdiutil attach -quiet -noautoopen "$work/draft.dmg"
touch "$work/mounted"

# The picture is 660 x 400 points. The 28 points on top are the title bar.
osascript <<'SCRIPT'
with timeout of 120 seconds
    tell application "Finder"
        repeat until exists disk "Glider"
            delay 0.5
        end repeat
        tell disk "Glider"
            open
            set current view of container window to icon view
            set toolbar visible of container window to false
            set statusbar visible of container window to false
            set pathbar visible of container window to false
            set bounds of container window to {200, 160, 860, 588}
            set options to icon view options of container window
            set arrangement of options to not arranged
            set icon size of options to 128
            set text size of options to 13
            set background picture of options to file ".background:background.tiff"
            -- Finder moves all icons when it opens the new window again, so they get their places after that.
            close
            open
            delay 1
            set position of item "Glider.app" to {170, 176}
            set position of item "Applications" to {490, 176}
            -- Only people whose Finder shows hidden files see these two. They go below the edge of the window.
            set position of item ".background" to {170, 700}
            try
                set position of item ".fseventsd" to {490, 700}
            end try
            delay 1
            close
            open
            delay 1
            if position of item "Glider.app" is not {170, 176} or position of item "Applications" is not {490, 176} then error "Finder moved the icons."
            close
        end tell
    end tell
end timeout
SCRIPT

sync
[ -s "$volume/.DS_Store" ] || { echo "Finder did not save the window." >&2; exit 1; }
hdiutil detach -quiet "$volume"
rm "$work/mounted"

# Finder also saves whether you show the tab bar, and AppleScript cannot change that. So it is switched off
# in the saved window, while Finder does not see the disk.
mkdir "$work/disk"
hdiutil attach -quiet -nobrowse -mountpoint "$work/disk" "$work/draft.dmg"
python3 - "$work/disk/.DS_Store" <<'PYTHON' || { hdiutil detach -quiet -force "$work/disk"; exit 1; }
import plistlib, re, sys

path = sys.argv[1]
data = open(path, "rb").read()
windows = list(re.finditer(b"bwspblob", data))
assert windows, "The saved window is missing."
for match in windows:
    start = match.end() + 4
    end = start + int.from_bytes(data[match.end():start], "big")
    window = plistlib.loads(data[start:end])
    if not window.get("ShowTabView"):
        continue
    wanted = {**window, "ShowTabView": False}
    # In a binary property list, true is the byte 9 and false the byte 8.
    for i in (i for i in range(start, end) if data[i] == 9):
        changed = data[:i] + b"\x08" + data[i + 1:]
        try:
            if plistlib.loads(changed[start:end]) == wanted:
                data = changed
                break
        except Exception:
            pass
    else:
        sys.exit("The tab bar could not be switched off.")
open(path, "wb").write(data)
PYTHON
hdiutil detach -quiet "$work/disk"
hdiutil convert -quiet "$work/draft.dmg" -format ULMO -o "$image"
codesign --sign "${SIGN_IDENTITY:-Developer ID Application}" --timestamp "$image"
hdiutil verify -quiet "$image"
