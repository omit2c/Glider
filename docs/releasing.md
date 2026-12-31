# Releasing Glider

Publishing needs the maintainer's go-ahead. 0.1 to 0.3 were released without the notarization. The update was only tried between test copies on one Mac, see [0006](decisions/0006-updates.md).

## Once

- `xcodebuild` belongs to Xcode 27.3. If `xcode-select -p` shows the command line tools, run `export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer` with the path of your Xcode first, for example `/Applications/Xcode-27.3.0.app`.
- `Config/Local.xcconfig` contains `DEVELOPMENT_TEAM`, or you add `DEVELOPMENT_TEAM=<your team ID>` to the archive command. A build for yourself works without it, an archive does not.
- The private update key is in the login keychain, under the account `io.github.omit2c.Glider`. Keep a copy in a safe place that is not this Mac, for example a password manager. Sparkle's tools are in `build/SourcePackages/artifacts/sparkle/Sparkle/bin` after a build. This writes the key to a file, which you delete afterwards:

  ```sh
  generate_keys --account io.github.omit2c.Glider -x glider-update-key
  ```

  Anyone who has this key and the Developer ID certificate can send updates to every Mac with Glider. If the key is lost, a new one works only as long as the certificate stays the same. Never replace both in one release.
- The Developer ID certificate in the keychain is still valid. `security find-certificate -c "Developer ID Application" -p | openssl x509 -noout -enddate` shows until when. A new one needs an active membership in the Apple Developer Program.
- For the notarization, `notarytool` has a stored login, here called `glider`: `xcrun notarytool store-credentials glider`. This needs an active membership in the Apple Developer Program with all agreements accepted. Otherwise Apple answers with error 403.

## For each release

1. Raise `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in `Config/Base.xcconfig`. Sparkle compares the second one, so it has to grow every time. Add the version to `CHANGELOG.md` and write its notes in `docs/releases`. Push `main` and leave it alone until the release is out, so that the app, CI and the tag have the same commit.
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

4. Notarize the app and attach the result, so that it also opens without a network. `notarytool` takes a zip file, and the result goes to the app itself:

   ```sh
   ditto -c -k --keepParent build/release/Glider.app build/release/notarize.zip
   xcrun notarytool submit build/release/notarize.zip --keychain-profile glider --wait
   xcrun stapler staple build/release/Glider.app
   ```
5. Pack the app twice. The disk image is for people, the zip file for Glider's own updates.

   `Config/make-dmg.sh build/release/Glider.app build/release/Glider-0.4.dmg` makes and signs the disk image. Finder arranges its window, so the window opens for a moment. Open the image once and look at it. CI packs an image too, but without a certificate. It only shows that the script works and is not for a release. Then send the finished image to `notarytool` as well and staple it, before you make its checksum.

   The zip file goes into a folder of its own, for example `build/release/updates`, together with the release notes under the same name: `ditto -c -k --keepParent Glider.app updates/Glider-0.4.zip` and `updates/Glider-0.4.md`. Keep the disk image out of this folder, or `generate_appcast` finds the version twice.
6. Write the signed update list:

   ```sh
   generate_appcast --account io.github.omit2c.Glider --embed-release-notes --maximum-deltas 0 \
     --download-url-prefix https://github.com/omit2c/Glider/releases/download/v0.4/ updates
   ```

7. Create the release `v0.4` on GitHub as a draft, which only the maintainer sees. It gets the disk image, its checksum from `shasum -a 256`, the zip file and `appcast.xml`. Every release needs `appcast.xml`, because Glider reads the one of the latest release.

   ```sh
   gh release create v0.4 --draft --target <commit> --title "Glider 0.4" --notes-file docs/releases/0.4.md \
     Glider-0.4.dmg Glider-0.4.dmg.sha256 "updates/Glider-0.4.zip#Glider-0.4.zip (only for updates inside Glider)" \
     updates/appcast.xml
   ```

8. Publish it once CI has passed for this commit: `gh release edit v0.4 --draft=false --latest`. GitHub does not always have a Mac free and gives up after 15 minutes. `gh run rerun` tries again. Do not mark the release as a pre-release, or Glider will not see it.
9. Download the disk image and the zip file from GitHub and check the app in each with `codesign --verify --deep --strict` and `spctl -a -t exec -vv`. `spctl` has to answer "Notarized Developer ID". Open the address from step 2 and see that it shows the new version.
10. Update a copy of the previous version before telling anybody.

## A beta

A beta is a pre-release on GitHub. Glider only looks at the latest full release, so nobody is offered a beta as an update, and one beta does not find the next. The full version reaches the people with a beta, because the beta has the same address for updates.

It is made like a release, with these differences:

- `MARKETING_VERSION` in `Config/Base.xcconfig` stays, for example `0.5`. The archive command gets `MARKETING_VERSION=0.5-beta.1 GLIDER_ICON=AppIconBeta`, so the About page shows the version, and the app has the blueprint icon.
- `CURRENT_PROJECT_VERSION` has to grow after each beta, also for the full version. Otherwise Sparkle does not offer it.
- [Packdrop](https://github.com/omit2c/Packdrop) makes and signs the disk image, with "BETA" in the picture and the version in the title. Its command line tool has to be built once from its repository:

  ```sh
  packdrop build Config/Glider-beta.packdrop --app <path>/Glider.app --output "<folder>/{name}-{version}.dmg" \
    --identity "Developer ID Application"
  ```

  If there are two such certificates, give the SHA-1 from `security find-identity -v -p codesigning` instead.
- There is no zip file and no `appcast.xml`.
- The release gets `--prerelease`, and is published without `--latest`: `gh release create v0.5-beta.1 --draft --prerelease …`, then `gh release edit v0.5-beta.1 --draft=false`.

## App Store

The scheme **Glider App Store** makes the copy for the App Store, see [0007](decisions/0007-app-store.md). The texts of its page are in [app-store.md](app-store.md).

Once, on the website of App Store Connect: accept the agreement for paid apps, enter bank account and tax forms, answer whether you are a trader in the EU, and create the app with the bundle ID from `Config/AppStore.xcconfig`. In Xcode, sign in under **Settings → Apple Accounts**.

For each version:

1. Every upload needs a higher `CURRENT_PROJECT_VERSION`, also after a rejection.
2. Archive and export. `-allowProvisioningUpdates` lets Xcode create the certificates, the bundle IDs and the profiles in your account.

   ```sh
   xcodebuild -project Glider.xcodeproj -scheme "Glider App Store" -derivedDataPath build/Store \
     -archivePath build/GliderAppStore.xcarchive -allowProvisioningUpdates archive
   xcodebuild -exportArchive -archivePath build/GliderAppStore.xcarchive -exportPath build/store \
     -exportOptionsPlist Config/AppStoreExportOptions.plist -allowProvisioningUpdates
   ```

3. Upload `build/store/Glider.pkg` with Transporter, or open the archive in the Organizer of Xcode and click **Distribute App**.
4. Try the build from TestFlight. It is signed and sandboxed like the one in the App Store.
5. Choose the build in App Store Connect and submit it for review.

## Afterwards

Building and checking can register the copies in `build/release`, `build/Publish` and the archive with macOS. They have the bundle ID of the real app, and once they are deleted, macOS may no longer show its Live Activity. Remove each of them with `lsregister -u <path of the app>` before you delete it. The tool is in `/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support`.
