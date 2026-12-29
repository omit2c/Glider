# Releasing Glider

Publishing needs the maintainer's go-ahead. The update itself has been tried on one Mac, see [0006](decisions/0006-updates.md). The archive, the notarization and the upload have not been tried yet.

## Once

- `Config/Local.xcconfig` contains `DEVELOPMENT_TEAM`.
- The private update key is in the login keychain, under the account `io.github.omit2c.Glider`. Keep a copy in a safe place that is not this Mac, for example a password manager. Sparkle's tools are in `build/SourcePackages/artifacts/sparkle/Sparkle/bin` after a build. This writes the key to a file, which you delete afterwards:

  ```sh
  generate_keys --account io.github.omit2c.Glider -x glider-update-key
  ```

  Anyone who has this key and the Developer ID certificate can send updates to every Mac with Glider. If the key is lost, a new one works only as long as the certificate stays the same. Never replace both in one release.
- `notarytool` has a stored login, here called `glider`: `xcrun notarytool store-credentials glider`.

## For each release

1. Raise `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in `Config/Base.xcconfig`. Sparkle compares the second one, so it has to grow every time.
2. Archive with the address of the update list. Without it, this version never finds another update.

   ```sh
   xcodebuild -project Glider.xcodeproj -scheme Glider -derivedDataPath build \
     -archivePath build/Glider.xcarchive CODE_SIGN_IDENTITY="Developer ID Application" \
     GLIDER_FEED_URL=https://github.com/omit2c/Glider/releases/latest/download/appcast.xml archive
   ```

3. Export the archive with the method `developer-id`, in Xcode's Organizer or with `xcodebuild -exportArchive`. This also signs the helpers inside Sparkle.
4. Notarize the app with `notarytool submit --keychain-profile glider --wait` and attach the result with `stapler staple`.
5. Pack it into a folder of its own, together with the release notes under the same name: `ditto -c -k --keepParent Glider.app updates/Glider-0.2.zip` and `updates/Glider-0.2.md`.
6. Write the signed update list:

   ```sh
   generate_appcast --account io.github.omit2c.Glider --embed-release-notes --maximum-deltas 0 \
     --download-url-prefix https://github.com/omit2c/Glider/releases/download/v0.2/ updates
   ```

7. Create the release `v0.2` on GitHub with the zip file, its checksum and `appcast.xml`. Every release needs `appcast.xml`, because Glider reads the one of the latest release. Do not mark it as a pre-release, or Glider will not see it.
8. Update a copy of the previous version before telling anybody.
