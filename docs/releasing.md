# Releasing Glider

Publishing needs the maintainer's go-ahead. The update itself, the archive and the export have been tried on one Mac, see [0006](decisions/0006-updates.md). The notarization has not been tried yet, and 0.1 goes without it.

## Once

- `xcodebuild` belongs to Xcode 27.3. If `xcode-select -p` shows the command line tools, run `export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer` with the path of your Xcode first.
- `Config/Local.xcconfig` contains `DEVELOPMENT_TEAM`, or you add `DEVELOPMENT_TEAM=<your team ID>` to the archive command. A build for yourself works without it, an archive does not.
- The private update key is in the login keychain, under the account `io.github.omit2c.Glider`. Keep a copy in a safe place that is not this Mac, for example a password manager. Sparkle's tools are in `build/SourcePackages/artifacts/sparkle/Sparkle/bin` after a build. This writes the key to a file, which you delete afterwards:

  ```sh
  generate_keys --account io.github.omit2c.Glider -x glider-update-key
  ```

  Anyone who has this key and the Developer ID certificate can send updates to every Mac with Glider. If the key is lost, a new one works only as long as the certificate stays the same. Never replace both in one release.
- For the notarization, `notarytool` has a stored login, here called `glider`: `xcrun notarytool store-credentials glider`. This needs an active membership in the Apple Developer Program with all agreements accepted. Otherwise Apple answers with error 403.

## For each release

1. Raise `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in `Config/Base.xcconfig`. Sparkle compares the second one, so it has to grow every time. Add the version to `CHANGELOG.md` and write its notes in `docs/releases`.
2. Archive with the address of the update list. Without it, this version never finds another update. The build has a folder of its own, so the app in `build/Build` stays as it is.

   ```sh
   xcodebuild -project Glider.xcodeproj -scheme Glider -derivedDataPath build/Publish \
     -archivePath build/Glider.xcarchive CODE_SIGN_IDENTITY="Developer ID Application" \
     GLIDER_FEED_URL=https://github.com/omit2c/Glider/releases/latest/download/appcast.xml archive
   ```

3. Export the archive. This also signs the helpers inside Sparkle. The second command must print nothing, and the third one the address from step 2.

   ```sh
   xcodebuild -exportArchive -archivePath build/Glider.xcarchive -exportPath build/release \
     -exportOptionsPlist Config/ExportOptions.plist
   codesign --verify --deep --strict build/release/Glider.app
   /usr/libexec/PlistBuddy -c "Print :SUFeedURL" build/release/Glider.app/Contents/Info.plist
   ```

4. Notarize the app with `notarytool submit --keychain-profile glider --wait` and attach the result with `stapler staple`. Without this step, the app still works, but macOS blocks its first start. The README, the guide and the release notes then have to say how to allow it.
5. Pack it into a folder of its own, together with the release notes under the same name: `ditto -c -k --keepParent Glider.app updates/Glider-0.2.zip` and `updates/Glider-0.2.md`.
6. Write the signed update list:

   ```sh
   generate_appcast --account io.github.omit2c.Glider --embed-release-notes --maximum-deltas 0 \
     --download-url-prefix https://github.com/omit2c/Glider/releases/download/v0.2/ updates
   ```

7. Create the release `v0.2` on GitHub with the zip file, its checksum from `shasum -a 256` and `appcast.xml`. Every release needs `appcast.xml`, because Glider reads the one of the latest release. Do not mark it as a pre-release, or Glider will not see it.
8. Update a copy of the previous version before telling anybody.
