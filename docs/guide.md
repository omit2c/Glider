# Glider user guide

Glider backs up iCloud Drive, OneDrive, other folders and your Photos library to an external drive or a server, for example a Synology NAS. The copies stay normal files, so you can open them in Finder without Glider.

Glider needs macOS 15 or later. It is in English and German and follows the language of your Mac. To change only Glider, open **Language & Region** in System Settings and add Glider under **Applications**.

**Glider is new. Keep another backup as well.** The [README](../README.md#before-you-rely-on-it) lists what was tested and what the limits are.

To install it, download the disk image (`.dmg`) from the [latest release](https://github.com/omit2c/Glider/releases/latest), open it and drag Glider onto the Applications folder next to it. Then open Glider from your Applications folder. macOS asks once whether you want to open it.

![A preset in Glider](images/overview.png)

## The first backup

Glider opens a welcome window if you have no presets and are new to the app. Choose **Files and Folders** to start a preset, or open **Help → Welcome to Glider** to return to the welcome window later.

1. If you did not choose **Files and Folders** in the welcome window, click **New Preset…**. A preset says what to back up, where to and how. You can have several, each with its own destination.
2. Click **Add Folder**. For all of iCloud Drive, choose **iCloud Drive With App Folders**. macOS then asks whether Glider may read these folders. For OneDrive, choose the entry with the name of your account, for example **OneDrive-Personal**.
3. Choose a **Destination**. Glider creates a folder named `Glider Backups` there. For a server, connect to it in Finder first and choose a folder on it.
4. Pick a strategy, see below, and click **Create**.
5. Click **Back Up…**. Glider first shows a preview. Until it is ready, you can see which folder Glider is looking at and, once a backup exists, how far it is. Nothing is copied or downloaded until you click **Back Up Now**.

You can close the window during a backup. Glider goes on from the menu bar. Quitting with ⌘Q stops the backup, and the next one continues where it stopped.

The overview lists earlier backups under **History**. Click one to see which files were new, changed, deleted or missing.

## Strategies

| | Changed file | Deleted file | You can restore |
| --- | --- | --- | --- |
| **Versioned** | The previous version is kept | Its last version is kept | Any earlier backup, or one version of a file |
| **Mirror** | Replaced | Moves to a separate folder | The current files and the deleted ones |
| **Incremental** | Replaced | Stays in the backup | The last version of each file |

New presets for files are versioned. Nothing old is deleted unless you turn on **Delete old versions** and say how many days to keep them.

## Files in iCloud and OneDrive

macOS removes files from your Mac when space gets tight and keeps them only in iCloud. In OneDrive, files are only online until you open them. Each preset has a setting for them:

- **Save space** downloads these files, backs them up and removes the download again. Files that were on your Mac before stay there. This is the default.
- **Keep downloaded files** leaves the downloads on your Mac.
- **Local files only** downloads nothing. The files that are missing are listed.

At most 10 GB of downloads wait on your Mac at the same time, and downloads always leave 5 GB free. A single file that is larger than the limit is left out and listed. You can change both numbers under **Advanced**.

If many downloads fail in a row, or iCloud says that it is busy, Glider stops downloading for a while and shows **Waiting for iCloud** or **Waiting for OneDrive**. It then tries one file at a time and goes on by itself. If nothing arrives for about 20 minutes, the backup ends and lists what is missing. The next backup tries again.

**OneDrive has to be running during a backup.** If it is closed, Glider opens it in the background, shows **Waiting for OneDrive** and goes on by itself once it is back. After 15 seconds, an alert tells you as well, because you may have to sign in. If OneDrive stays closed for 20 minutes, the backup ends without its files. Downloads that Glider could not remove again are listed in the report. They are backed up all the same, and the next backup tries again.

The Photos library needs a preset of its own, see below.

## Photos

Glider can back up your Photos library, with the originals that are only in iCloud. This needs macOS 27 or later.

1. Click **New Preset…** and choose **Photos** at the top. A preset is either for photos or for files, and that cannot be changed later.
2. Choose a destination and click **Create**. macOS then asks whether Glider may read your photos. Allow access to all of them. There is no permission for reading only, but Glider never changes, adds or deletes anything in Photos.
3. Click **Back Up…** to see the preview. Photos does not say in advance which photos are only in iCloud, so the preview cannot tell either.

A photo is stored as normal files, sorted by year and month unless you choose something else:

```text
Glider Backups/My Photos/Current/
  Photos/2024/2024-07/
    IMG_0010.HEIC              original
    IMG_0010.MOV               movie of a Live Photo
    IMG_0020_edited.HEIC       the edited version, next to its original IMG_0020.HEIC
    IMG_0020.AAE               what was edited, for Photos
    IMG_0010.HEIC.xmp          only if you turn it on, information for other apps
    IMG_0001_K7Q2MX.HEIC       another photo with the same name
  Photos/Hidden/2024/2024-07/  only if you choose it, hidden photos
  Shared Albums/Family/        only if you turn it on
  Albums/Holidays/Sea/         only if you turn it on, copies
  Library/                     lists of all items and albums, and files of unknown types
```

A file keeps its place, even if you correct the date in Photos later. Only [hidden photos](#hidden-photos) can move. `items.json` has the date, place, caption, keywords and favorites as they are now, and `albums.json` says which photos are in which album.

- **Included:** all photos and videos of your own library and of a Shared Library, also hidden ones, unless you [leave them out](#leaving-photos-out).
- **Not included:** shared albums unless you turn them on, photos in a Hidden album that is locked, Recently Deleted, smart albums and the names of people.

### Folders by date

The preset sorts photos **By year**, **By year and month** or **By year, month and day**. The last one makes folders like `Photos/2024/2024-07/2024-07-15`. Hidden photos in a folder of their own are sorted the same way. Folders for albums and shared albums stay as they are.

You can change this at any time, but it only applies to photos that are new in the backup. All others stay in their folders. To have everything in the new folders, start a new backup, for example with a new preset and another destination. It copies all photos again.

### Information for other apps

The files in the backup stay as they came from the camera. If you have added a caption or corrected a date in Photos, another app that shows the backup does not know that. Turn on **Information for other apps** in the preset, and Glider puts a small XMP file next to each photo and video, for example `IMG_0010.HEIC.xmp` next to `IMG_0010.HEIC`.

- **It contains** the date, place, caption, keywords and favorites as they are in Photos now. A favorite gets five stars, because these apps have no hearts. If you change something in Photos, the next backup only writes this small file again.
- **The date** is only included on macOS 27.3 or later and if Photos knows the time zone. Otherwise the app shows the date inside the photo.
- **Immich** finds these files next to the photos of an external library. If a file came later than its photo or has changed, run the job **Sidecar metadata** in the administration of Immich. **digiKam** only reads them if that is turned on in its settings. **Synology Photos** does not read them, and Lightroom expects other names.
- The movie of a Live Photo and the copies in `Albums` have none.
- Glider writes these files together with the photos. If a photo is still missing because iCloud has not delivered it, its XMP file can be there already.

Give the other app read-only access to the backup. If it writes into an XMP file, Glider leaves that file alone from then on and lists it as changed.

Each photo needs a file more, so the first backup with this setting takes longer, especially to a server. If you turn it off later, the next backup removes the XMP files. With the strategy **Incremental** they stay, like everything that is gone.

### Hidden photos

The preset has three choices for photos that are hidden in Photos:

- **With the others** is the default. They are in the same folders as all other photos.
- **In a folder of their own** puts them into `Photos/Hidden`, sorted by date like the others. They are then not in the folders for albums. `items.json` and `albums.json` still list them.
- **Leave out** is the same as the switch under Exclusions.

A separate folder does not protect them. Everyone who can open the backup can open this folder, too. If Synology Photos, Immich or another viewer on your server shows the backup, exclude the folder `Hidden` there.

If you hide a photo later, show it again or change this setting, the next backup moves the copy at the destination. Nothing is downloaded again. With the versioned strategy, earlier states still need the file at its old place. It then also stays in the folder `Deleted` until you delete old versions.

**The Hidden album has to be unlocked.** macOS locks it unless you change that. Glider cannot see the photos in a locked album, cannot unlock it, and is not even told that it is locked. To back up hidden photos, open **Settings > General** in Photos and turn off Touch ID or password for the album. The lock has to stay off for later backups, too. Everyone who uses your Mac account can then open the album.

If you lock the album again, the copies in the backup stay. Glider lists these photos as gone from Photos and says that the album is probably locked. Don't choose **Treat as Deleted…** for them. The same goes for a photo that you hide while the album is locked. Its copy stays where it was, because Glider cannot know that it is hidden.

### Leaving photos out

The **Exclusions** tab of a photo preset leaves out kinds of photos and videos. Everything is off at first.

- **Videos**: all of them, only those with a very high data rate, or the movies of Live Photos, whose photos are still backed up.
- **Photos**: RAW files, screenshots, hidden photos, and burst photos that neither you nor Photos have picked.
- **Size**: every photo or video whose original is larger than your limit.

**Very high data rate** is meant for ProRes. Photos does not tell apps which format a video has, and Glider would have to download it to find out. So it divides the size by the length and leaves out everything from 160 Mbit/s. ProRes 422 HQ, which an iPhone records, has 176 or more in HD and much more in 4K. The smaller kinds of ProRes from other cameras can be below the limit in HD, and other formats of professional cameras can be above it. The preview says how much is left out.

**RAW files** can be left out only next to a JPEG or HEIC of the same photo, or always. If you choose **Leave out all**, a photo that you only have as RAW is not in the backup at all, not even its edited version.

If Glider does not know the size or length, it backs up the file. That goes for shared albums, whose sizes Photos does not tell. An edited video is never left out for its data rate, because only the length after the edit is known.

What is in the backup already stays there. The tab says how much that is, and **Remove From Backup…** deletes it at the destination, after you have seen the list. Glider only offers what was still in your library at the last backup. Copies of photos that are gone from Photos stay, because they may be the only ones.

### Albums

A preset can save your albums in three ways:

- **As a list** is the default. `albums.json` says which photos are in which album.
- **As a list and as folders** also makes a folder for each album, with copies of its photos as they look now. Glider copies them from the backup at the destination, so nothing is downloaded again. They need their space a second time, except on a drive with APFS, where they need almost none.
- **Do not save** leaves albums out.

The folders in `Albums` always look like your albums do now, whatever the strategy is. If you rename an album or take a photo out of it, they follow with the next backup. They are no part of earlier states, **Restore** and **Check** leave them out, and Glider makes missing ones again. Files that you put there yourself stay. Only an identical copy of a photo in its exact place counts as made by Glider.

Glider fills these folders after everything else is backed up. If the destination is too full for them, the backup is still complete, and the overview says how much space is missing. Glider leaves some space free for new photos, and removes these copies if new photos would not fit otherwise.

**Include shared albums** is off at first. Their photos go to `Shared Albums`, each album in a folder of its own that keeps its name even if the album gets another one. Photos does not say how large these photos are, so Glider copies them last and one at a time, and the preview cannot count their size. If you leave a shared album, its copies stay until you treat them as deleted.

### Space on this Mac

Photos keeps what it downloads, and only macOS can remove it again. In our test on an almost full disk, that took up to an hour. Glider downloads the smallest files first and always leaves the space free that you set under **Advanced**, 5 GB by default. If a download would not fit, the backup waits and goes on by itself as soon as there is space. After 90 minutes without any, it ends, and the next one goes on there. The overview says how many photos are in the backup so far.

With **Only what is on this Mac**, Glider downloads nothing and lists what is missing.

### Deleted and edited photos

New photo presets are incremental: deleted photos stay in the backup, and a new edit replaces the edited version before it. Originals never change. The other strategies work as for files, but a photo viewer on your server may also show their folders `Versions` and `Deleted`.

Glider treats a photo as deleted only if Photos says so. If a photo is gone without that, for example because the library was restored from a backup, its copy stays, and the overview lists it. Click **Treat as Deleted…** if you did delete it. If most photos are suddenly gone, Glider asks whether this is still the **Same Library**, and changes nothing until you answer.

### Restoring photos

The **Restore** tab works as for files. If you restore one file, you get all files of that photo. They go into a new folder, because Glider does not write to your library. To bring them back, import them in Photos. Another Mac can restore from a photo backup as well, but not continue it.

## Leaving things out

![Exclusions of a preset](images/exclusions.png)

Folders such as `node_modules` have thousands of small files that a program can create again. Glider recommends to exclude such folders, and you decide.

- **Recommended** lists folders with very many files, more than 5 GB or a typical name. **Exclude** leaves the folder out, **Ignore** keeps backing it up.
- **Show Details…** shows what is in such a folder. At the top are files that are probably not needed: build output, code from others, finished apps, logs and caches. Below are all folders with their number of files. You can exclude a whole group or a single folder. Glider judges by names and sizes only, so look before you exclude: an old app may be your only copy.
- **Profiles** are lists of rules for a purpose, such as Development or Python. All presets share them. You can edit them and add your own in Settings.
- **Rules of This Preset** exclude a folder name, a file extension, a pattern or certain items.
- **Always Back Up** makes an exception from all of these.

Files that are already in the backup stay there when you exclude them. **Remove From Backup…** deletes them at the destination. Glider shows the list first, because this cannot be undone.

## Backing up by itself

The **Automation** tab starts a preset at intervals or at fixed times, after Glider is opened, or when the drive or server is connected. You can add conditions: mains power, certain Wi-Fi networks, or enough space at the destination.

- The first backup of a preset is always yours to start.
- Glider only backs up while it is open. Turn on **Open Glider at login** in Settings. It then waits in the menu bar.
- An idle Mac does not fall asleep during a backup. Under **Keep Mac awake while backing up** in Settings, you can limit this to mains power or turn it off. A MacBook still sleeps when you close its lid.
- Glider makes up for a missed backup once the Mac is awake and Glider is open.
- Glider connects to the server by itself if macOS has saved the login in the keychain.
- If the connection breaks during a backup, Glider waits and goes on when the destination is back.

Allow notifications in Settings, so you hear about a backup that failed or needs a decision.

### Limiting the speed

Under **Speed** in the **Automation** tab, you can limit how much a preset may move per second, always or only at certain times, for example from 8 AM to 6 PM. A change also counts for a backup that is running. The limit applies to backups and checks. It does not apply to restoring, and not to downloads from iCloud, because macOS does those by itself.

### Shortcuts and Siri

The Shortcuts app has the action **Back Up Preset**. You can use it in your own shortcuts and automations, or say "Back up Home to NAS with Glider" to Siri. Glider starts in the background if it is not open.

The action ends as soon as the backup has started. The first backup of a preset and the conditions in the **Automation** tab count here, too. If one of them is in the way, the shortcut says which one.

## When Glider asks you

- **Many files changed or are gone.** If 1,000 items, or at least 20 that make up a tenth of one of your folders, would be replaced or removed, Glider keeps their copies as they are and asks. Click **Review…** to see the list. If you did not expect this, look at your files first.
- **A folder is empty or was replaced.** Its backup stays as it is until you confirm that this is right.
- **Files are missing.** Some files could not be backed up. The list says why. **Accept** tells Glider that a file may be missing.
- **Another Mac is using this backup.** Only one Mac can write to a backup. **Take Over** moves it to this one. Make sure that no backup is running on the other Mac.

The **Activity** section shows every step of the last job. You can save it to a file for a bug report. It contains the names of your files.

## Restoring

![Restoring files](images/restore.png)

1. Open the **Restore** tab.
2. For a versioned preset, choose under **State** which backup you want to see. The search looks through all of them, also for deleted files.
3. Select a file or a folder and click **Restore Selected…**, or click **Restore Everything…**. Below the list you find the earlier versions of a file.
   To look at a file first, press the space bar. The eye button next to a version shows that version. Glider gets a temporary copy for this and removes it when you close it.
4. Choose where to. **Into a new folder** touches nothing on your Mac. **Original Location** first shows what is in the way, and you choose between skipping, keeping both and replacing.

Glider checks every file that it restores.

### On a new Mac

Install Glider, connect the drive or server, and choose **Connect Existing Backup…** from the + menu. Select the folder that contains `Glider Backups`. You can then restore right away. To continue the backup on this Mac, also choose where its folders are now. **Use the Same Folders** does that for all folders that are at the same place as on the other Mac.

Glider also offers the settings of the preset as they were at the last backup: exclusions with the profiles they come from, automation, speed limit, iCloud and how long versions are kept. If a profile has other rules on this Mac, it stays as it is, and the preset gets the rules of the other Mac as its own. Automation starts as soon as you click **Done**. Turn off **Use the settings of this backup** to start with the standard settings.

These settings are in the file `.glider/preset.json` of the backup. It has the names of your folders, exclusions and allowed Wi-Fi networks, but no password, no server and not your user name.

### Without Glider

Open the folder of the preset at the destination:

```text
Glider Backups/Home to NAS/
  Current/    your files as of the last backup, with an incremental preset also deleted ones
  Versions/   earlier versions, one folder per backup
  Deleted/    deleted files, one folder per backup
  .glider/    records for Glider, hidden in Finder
```

You can copy files out of it. Do not change, move or delete anything in it, or Glider may no longer be able to restore earlier states.

## Checking a backup

After each backup, Glider reads a small part of the copies and compares them with what it has recorded. Every copy gets its turn about once a month. A part takes up to about ten minutes and starts no new file after that, so a very large backup on a slow server can take longer than a month. You can turn this off under **Maintenance** in the overview.

If a copy is damaged or missing, the preset says so at the top of its overview, and Glider sends a notification. Your files on this Mac are not affected. **Stop Warning** keeps the list and ends the warning.

The next backup copies such a file again if it still has the contents that were backed up. The new copy takes the place of the damaged one, so earlier states that contain it are whole again, too. Glider leaves a copy alone in these cases:

- It is an earlier version or a deleted file. This Mac does not have those contents any more.
- Its size or date is not what Glider gave it. Someone may have changed it on purpose. Look at it, move it out of the backup if you want to keep it, and the next backup makes a new copy.
- The new copy was damaged as well. Check the drive or server first. **Check Backup** then gives it another try.
- The file is only in iCloud or OneDrive, and the preset does not download anything.

**Check Backup** reads every copy right away. That can take hours over a network. Now and then, also restore a folder and look at the files. That is the best test.

## Space at the destination

**Storage** on the overview shows how full the destination is, and how much of that is this backup. **Show Details…** lists the folders and files that take up the most space, with all their versions. If the destination is not there, you see what Glider measured last.

Right-click a folder or file in that list to exclude it. **Exclude** leaves its copies in the backup. **Exclude and Remove Copies…** then shows everything in the backup that your rules exclude, and removes it once you confirm. That includes what you excluded earlier.

Glider measures the space after every backup. It warns you when little is left, or when the destination would be full within 30 days if your backups keep growing as before. It needs about two weeks of backups to know that. To make room, exclude folders and remove them from the backup, keep earlier versions for a shorter time, or use **Remove Deleted Files…** if your preset has that.

## Statistics

The chart button at the bottom right of the sidebar opens the statistics. They show what the records of your backups tell about your files: how much they have grown, on which days you backed up, at which hours files change, how old they are, what takes up the most space and which files change most often. Move the pointer over a chart to read single values. With several presets, choose one at the top right or look at all of them together. A part only appears once there is enough to show.

- **Files that exist only in the backup** are gone from the folders you back up, and no other file there has the same contents. A file you only renamed or moved does not count.
- **When files change** counts days and not files, so that unpacking one large archive does not outweigh a year of work. For photos, it is the time they were taken.
- **Duplicates** have the same contents as another file in the same backup. Glider only counts them and removes nothing.

Glider reads all of this from its records on this Mac, so the destination may be away.

## What is not kept

The copies are normal files, so Glider does not encrypt them. If others can get at the drive or server, use an encrypted one.

Glider restores contents, names, dates, permissions, links and most other attributes. It does not keep:

- access control lists
- Finder tags and custom icons of folders. Those of files are kept if the destination can store them.

After a backup, the overview lists such losses under **What the copies do not have**.

## Updates

A released copy asks whether it may look for updates once a day. **Update Available** then appears at the bottom of the sidebar. Glider installs nothing without your click and never interrupts a backup for it. A copy that you built yourself does not update itself.

## Removing Glider

Quit Glider and move it to the Trash. Your backups stay. The presets and records on this Mac are in `~/Library/Application Support/Glider`. If you remove them, too, you can still connect the backup again later.
