# Changelog

## 0.5

Not released yet. After the update, 0.4 can no longer open your presets.

- Exclusions for photos: videos, videos with a very high data rate such as ProRes, movies of Live Photos, RAW files, screenshots, hidden photos, burst photos that are not selected, and everything above a certain size
- Folders for photos by year, by year and month, or by year, month and day
- XMP files next to the photos, if you turn them on: Immich, digiKam and darktable then show the date, place, caption, keywords and favorites from Photos
- Hidden photos can have a folder of their own in the backup, `Photos/Hidden`, or be left out. Copies move there without another download
- Glider says when the Hidden album is probably locked, and how to unlock it for backups
- OneDrive as a source: each account is in the **Add Folder** menu. Files that are only online are downloaded, backed up and, if you like, removed from the Mac again
- If OneDrive is closed during a backup, Glider opens it, tells you what it waits for and goes on by itself
- If iCloud or OneDrive stops delivering or is busy, the backup pauses and goes on by itself, instead of giving up on all remaining downloads
- The first backup of a large photo library starts copying sooner
- A setting for whether Glider keeps the Mac awake during a backup: always, only with mains power, or not at all

## 0.4

December 30, 2026.

- Glider is notarized by Apple, so macOS opens it without a detour through System Settings
- The folder of an app in iCloud Drive gets the name of the app when you choose it yourself

## 0.3

December 30, 2026.

- A welcome window introduces Glider, lets you review optional permissions and takes you to your first backup
- Glider comes as a disk image. You open it and drag Glider onto the Applications folder
- The app icon on the About page moves under the pointer
- Glider tells you when macOS runs a read-only copy of it, which cannot be updated, and what to do about it

## 0.2

December 29, 2026. After the update, 0.1 can no longer open your presets and backups.

- Backup of the Photos library on macOS 27: originals and edited versions as normal files, sorted by year and month, also those that are only in iCloud
- Albums as a list or as folders with copies, and shared albums if you turn them on
- Statistics about your files and backups: how they grow, when they change, how old they are and which ones exist only in the backup
- A look into a recommended exclusion: what its many files are, and a way to exclude only build output, code from others, finished apps, logs or caches

## 0.1

December 29, 2026. The first release.

- Presets with their own folders, destination and strategy: versioned, mirror or incremental
- iCloud Drive with the folders of apps. Files that are only in iCloud are downloaded, backed up and removed from the Mac again
- Preview before the first backup, and a question before many files are replaced or removed
- Recommended exclusions, shared profiles, own rules and exceptions
- Schedules, conditions, a speed limit, and an action for Shortcuts and Siri
- Restore of files, folders and earlier states, with Quick Look
- Connecting an existing backup on a new Mac, with the settings of its preset
- A check of a part of the copies after each backup. Damaged copies are made again where possible
- Space at the destination, with the largest folders and files
- Live Activities on macOS 27.3
- English and German
- Updates that ask first and never interrupt a backup
