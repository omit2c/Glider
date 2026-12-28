#!/bin/bash
# Builds and signs "Glider Access Probe.app" into build/. See README.md.
set -euo pipefail

if [[ -z "${SIGN_IDENTITY:-}" ]]; then
    echo "error: SIGN_IDENTITY is not set." >&2
    echo "List your identities with: security find-identity -v -p codesigning" >&2
    echo "Then run: SIGN_IDENTITY=<hash or name> ./build.sh" >&2
    exit 1
fi

build_number="${BUILD_NUMBER:-1}"
if [[ ! "$build_number" =~ ^[0-9]+$ ]]; then
    echo "error: BUILD_NUMBER must be a whole number." >&2
    exit 1
fi

cd "$(dirname "$0")"
app="build/Glider Access Probe.app"

xcrun swift build -c release --product AccessProbe
binary_folder="$(xcrun swift build -c release --show-bin-path)"

rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp "$binary_folder/AccessProbe" "$app/Contents/MacOS/AccessProbe"
cp Info.plist "$app/Contents/Info.plist"
plutil -replace CFBundleVersion -string "$build_number" "$app/Contents/Info.plist"

codesign --force --options runtime --timestamp=none \
    --entitlements AccessProbe.entitlements --sign "$SIGN_IDENTITY" "$app"
codesign --verify --strict "$app"
echo "Built $app (build $build_number)"
