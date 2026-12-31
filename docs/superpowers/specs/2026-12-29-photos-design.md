# Backing up the Photos library

Approved on December 29, 2026. It extends the [design of Glider](2026-12-28-glider-design.md), whose rules stay valid unless this document says otherwise.

## What it is for

A library in iCloud Photos has only one real copy, the one at Apple. Most originals are not even on the Mac if it optimizes its storage. Glider should put a second copy on storage the user owns, as ordinary files that open without Glider.

The backup has three jobs, in this order:

1. A complete, safe copy of the originals and their edits.
2. Photos that can be browsed on the NAS.
3. Enough information to rebuild photos, Live Photos, edits and albums in the Photos app one day.

## Goals

- Every photo and video of the user's own library, with originals, edited versions, Live Photo movies, RAW files and everything else Photos hands out for an item.
- No original is downloaded or copied twice because Photos touched an item, a date was corrected or an album changed. Albums as folders are copies by nature.
- The free space of the Mac never falls below the reserve because of Glider.
- A photo is never taken for deleted unless Photos says so.
- Every item that is missing in the backup is counted and can be looked up, with its reason.

## Not in this version

- Importing back into Photos. The files and lists for it are written from the first backup on.
- Photos and folders in one preset.
- macOS 15 and 26. Photo presets need macOS 27, because only there Photos announces sizes. Without them, Glider could neither keep the reserve nor show how much is left. Everything else in Glider still runs on macOS 15.
- Connecting to a photo backup from a second Mac to continue it. Restoring from it to a folder works.
- Libraries other than the System Photo Library.
- Names of people, smart albums and Recently Deleted, because Apple gives apps no access to them.

It would be a failure if Glider filled up the Mac, removed good copies because a library looked empty, or reported a backup as complete that is not.

## Decided by the user

| Question | Decision |
| --- | --- |
| Versions of an edited photo | Original and edited |
| Albums | A setting per preset: as a list, as folders with copies, or not at all. The list is the default |
| Shared albums | Off, can be turned on per preset. They get a folder of their own |
| When the Mac is full | The backup waits until Photos gives space back, and goes on by itself |
| Viewer on the NAS | Synology Photos. How it shows the files does not decide anything here, saving them does |

## What we know

Measured with the [Photos Probe](../../../Experiments/PhotosProbe/README.md) on one Mac with macOS 27.3 and a library of several thousand items, optimized storage on:

- Going through all items with all their files takes about 3 ms per item, so every backup can look at everything.
- Without network access, a request for an original that is only in iCloud is refused within 0.02 s with error 3164. That is the only official way to tell.
- All downloads had exactly the size that macOS 27 announces. Older versions of macOS announce none.
- 41 downloads were all still on the Mac right afterwards. Apple offers no call to release them. Its engineers say that macOS makes room when it needs it. An hour later, none of them was left.
- Downloads made Photos report about two thirds of these items as changed.
- 1 to 6 MB/s, the best with 4 downloads at once. A small sample.
- Items of shared albums have no size. They answer without network access, but take about 5 s, so Photos probably fetches them anyway.
- About a third of the items share their name with another one of the same month. That includes shared albums.
- Files of types that Apple does not document do occur, for example next to edits.

From Apple's documentation: access is all or nothing (there is no read-only permission), items in a locked Hidden album are not returned, a Shared Library cannot be told apart from the own one, and changes can be asked for since a token that expires at some point.

## Approaches

| Approach | For | Against |
| --- | --- | --- |
| **A. Photos as a second kind of source** in the engine | One run, report, catalog, pause, retry, check and restore for everything. Can be tested with a simulated library | The scan and the reading of files have to be separated from the file system first |
| B. Export into a folder, then back that up | Little work in the engine | Needs the space of the whole library on the Mac. If the export is trimmed, the next backup sees deletions |
| C. A separate path for photos | Leaves the file backup alone | Doubles retries, progress, protection and repair, and the two drift apart |

**Proposal: A.** B does not fit on a Mac with little space, which is the case this is for. C costs more and is harder to trust.

Copying the library package itself is no option here. With optimized storage, the originals are missing in it.

## Using it

A new preset offers **Files and Folders** or **Photos**. The kind cannot be changed later. A photo preset shows neither folders nor exclusion rules (since 0.5, it can leave out kinds of photos and videos, see `PhotoExclusions`), but:

- What to back up: albums (list, folders, none), shared albums (off).
- The strategy. **Incremental** is chosen at first, unlike for files: deleted photos stay where they are, and there are no `Versions` and `Deleted` folders, which Synology Photos would show like all others. To keep it that way, the names of deleted photos stay taken, so nothing ever has to make room for a new one. With another strategy, the editor says so.
- iCloud: **Download and back up** (default) or **Only what is on this Mac**. "Save space" and "Keep local" make no difference here, because Glider cannot release what Photos has downloaded. The reserve of free space is the same setting as for files.

Glider asks for access to Photos when the user creates the preset, never during a backup. Without full access it explains what to do in System Settings.

The preview shows how many items and bytes are new, and what happens if a large library does not fit. It does not show how many have to come from iCloud. Photos only tells by handing out the contents, and for an original that is on the Mac, that took 5 seconds in the probe. During the backup, the first pass finds out: what is refused is downloaded afterwards. The overview shows "3,120 of 8,700 photos backed up" until everything is there once.

The editor says how to unlock the Hidden album for backups, and that a Shared Library is included. After a backup without any hidden photo, the overview says so once. If hidden photos were there before and all of them are gone, it says that the album is probably locked.

## Layout

```
Glider Backups/Photos/
  Current/
    Photos/
      2024/2024-07/
        IMG_0010.HEIC              Live Photo, still
        IMG_0010.MOV               Live Photo, movie
        IMG_0020.HEIC              original
        IMG_0020_edited.HEIC       current look
        IMG_0020.AAE               edit steps
        DSC_0030.NEF, DSC_0030.JPG RAW with JPEG
        IMG_0001.HEIC
        IMG_0001_K7Q2MX.HEIC       another photo with the same name
      Without Date/
      Hidden/2024/2024-07/         hidden photos, only if chosen
    Shared Albums/<album>/         only if turned on
    Albums/<folder>/<album>/       only if chosen, copies
    Library/                       lists of items and albums
  .glider/
```

- Since 0.5, the preset can also sort by year alone, or by year, month and day (`2024/2024-07/2024-07-15`). A change only counts for photos without a path, so both can be in one backup.
- Year, month and day come from the date Photos shows at the first backup, in the time zone of the photo if known, otherwise in that of the Mac.
- **A path is chosen once and stays.** Correcting a date or renaming does not move a file. The lists in `Library` hold the current date.
- **Hidden photos are the only exception**, since 0.5 and only if the preset asks for it. The catalog still has the usual path, and `Hidden/` comes in front of it as long as the photo is hidden. So nothing has to be remembered about a move, and a crash leaves nothing to sort out. Files below `Library/Other` do the same.
- Such a move is one step in the journal. Mirror and incremental rename the copy. Versioned needs the old one for earlier states, so it goes to `Deleted` and the new one is copied from the backup. A copy that is damaged or was changed is made again from Photos. Moves do not count toward the limits for many changes, because nothing is lost.
- All files of an item share one stem. If any of their names is taken, all of them get the same short suffix from the identifier of the item. Upper and lower case and Unicode forms count as equal.
- The bytes are those Photos hands out. Glider never writes into a photo.
- Files of unknown types are saved, too, below `Library/Other` so that no viewer trips over them.
- `Library/items.json` has, for every item: identifier on this Mac and in iCloud, original name, dates, time zone, place, favorite, hidden, caption, keywords, and its files with type and checksum. `Library/albums.json` has the albums with their folders, order and items.

**A limit of Synology Photos:** it shows the date inside the file. If a date was corrected in Photos, the viewer goes on showing the old one, because the original stays as it is. It does not read XMP files either. Original and edited version probably appear as two photos.

### XMP files

Since 0.5, a preset can add an XMP file to each photo and video, for apps that do not know `items.json`. It is off at first, because it doubles the number of files.

- The name is that of the file with `.xmp` behind it. Immich, digiKam and darktable look for that, and a RAW file and its JPEG do not share one. Originals and edited versions have one, the movie of a Live Photo and files for editing have none.
- Fields: `exif:DateTimeOriginal`, `photoshop:DateCreated`, `exif:GPSLatitude`, `exif:GPSLongitude`, `dc:description`, `tiff:ImageDescription`, `dc:subject`, `digiKam:TagsList`, and `xmp:Rating` with 5 for a favorite.
- Without a time zone there is no date. Glider would have to guess, and the file would hide the right time inside the photo.
- The same details always make the same file. Whether it has to be written again is decided by its checksum.
- They have their place in the registry like every other file of a photo. So they move with hidden photos, leave with deleted ones, and a restore offers them.
- They do not count toward the limits for many changes, neither as a change nor in what was there before. Glider can make them again at any time, and a new time zone or a new field can change all of them at once.
- An item counts as backed up without its XMP files.

### Albums as folders

These folders are made from the backup, not from Photos, and can be made again at any time. They are no part of the history.

- They always look like the albums do now, whatever the strategy is. A photo that leaves an album leaves the folder, and a renamed album gets a renamed folder. The photo below `Photos` is not touched.
- They contain the current look of each photo, and the movie of a Live Photo. Originals of edited photos and edit steps are only below `Photos`.
- Glider copies them from the files at the destination, so nothing is downloaded again.
- They do not count toward the limits for many changes. Glider only removes files there that it made itself. The catalog has a list of them.
- They are made after the backup has finished. A stop, a crash or a full destination in between leaves the backup complete, and the next one goes on there.
- A new name for an album moves its files. On an APFS drive, copies share their contents with the photo and need almost no space.
- An edited photo appears under its plain name, because the original is not there. If two photos in an album have the same name, the one with the later path gets a suffix.
- They leave a part of the destination free, 5 percent and at most 10 GB. If new photos do not fit, Glider removes the album copies first.
- If the preset stops making folders, Glider removes the ones it made.

### Shared albums

They are a source of their own at the destination, below `Shared Albums`. The folder of an album keeps its first name. Two albums with the same name get different folders.

- They do not count when Glider decides whether this is still the same library, because they can disappear all at once. Their photos are then listed as not confirmed. That also goes for a single photo there: leaving an album is no deletion, so only the user can confirm one.
- If a preset leaves them out again, their copies stay as they are.

## Detecting changes

An item is known by its identifier, not by its path.

| In Photos | In the backup |
| --- | --- |
| New item | All its files |
| Edited, or the edit was changed or reverted | Edited version and edit steps are replaced or treated as deleted. The original is not touched |
| Date, place, album, favorite, caption | Only the lists |
| "Changed" without any of these, for example by a download | Nothing |
| Missing, and Photos confirms the deletion | Deleted, handled by the strategy |
| Missing without confirmation | The copy stays, listed as not confirmed |

- Edits are recognized by the date of the edit.
- Photos confirms deletions through its list of changes since the last backup. If that list has expired or belongs to another library, nothing counts as deleted.
- Items that are missing without confirmation are only listed. They do not make a backup incomplete and do not hold up retention. The list offers **Treat as Deleted**.
- An item with a new identifier on this Mac, for example after the library was repaired, is found again by its iCloud identifier and keeps its paths. Asking for these identifiers takes long. So Glider does that during the copies, 100 at a time, and saves each part. The end of a backup waits up to 2 minutes for the rest, and the next backup goes on there. An item whose identifier is not known yet cannot be found again. If 500 items in a row have none, the library is most likely not in iCloud, and Glider stops asking in this run.
- If most of the known items are missing even so, Glider takes it for another library. Unlike for files, it then copies nothing new either, or a whole second library would end up in the same backup. It asks: **Same Library**, which goes on and copies what is new, or a new preset for the other one.
- The limits for many changes are the same as for files. The files of one item are published together as far as possible, and an item counts as backed up only when all its files are.

## Downloads and space

1. First everything that is on the Mac.
2. Then the downloads, from small to large, up to 4 at once.
3. Before each download, Glider checks that the reserve stays free, counting the temporary copy and the one Photos keeps.
4. If it would not, the backup waits until Photos has given space back, and then goes on by itself. Until then, other backups may run, also to the same destination.
5. If nothing has fitted for 90 minutes, what has arrived is backed up, and the backup ends with "Not enough space on this Mac. 5,580 photos are left." The next one goes on there.

In the catalog this is a backup with omissions like any other, with one reason for all photos that are left. So time travel, confirmed deletions and retention need no new rules. Only the app shows it differently: as progress of a first backup and not as thousands of problems. Automatic backups keep their schedule, and Glider reports it once, not every day.

Items of shared albums have no announced size. They come last and one at a time, and only while 1 GB more than the reserve is free.

A download without any progress for 5 minutes is cancelled and tried again later. After several failures in a row, or if iCloud is busy, the backup pauses the downloads and tries again, as it does for files. See [0004](../../decisions/0004-icloud-release.md).

Photos that failed to download come last in the next backup. Otherwise a few of them could keep all others waiting for good.

**Whether Photos gives space back:** it does. 14 minutes after the probe's downloads, all 41 files were still on the Mac, and after 61 minutes none was. The disk was almost full at that time. Whether it takes as long, or happens at all, with a lot of free space is not known. Without waiting, one backup could use only what is free above the reserve, and a large library would need many of them. That is why a backup waits, which the user decided on December 29, 2026 after this measurement.

Known limits:

- Temporary copies of files below 64 MB that are on the Mac already do not count. Together, they can use up about 1 GB of the reserve for a moment.
- With **Only what is on this Mac**, edits whose new version is only in iCloud count as changes until they are here. After very many of them, a backup asks for confirmation again and again. For the same reason, it does not check in advance whether the destination has enough space.
- If the destination is on the disk of the Mac itself, the copies there only count once they are written.
- Photos may fetch items of shared albums even with **Only what is on this Mac**.
- After Photos has repaired its library, items of shared albums can get new identifiers. If they have none in iCloud, they are copied once more, into another folder.
- Glider does not check the copies in `Albums`, only the photos they come from.
- Apps cannot find out where the library is. If it is on another drive, Glider does not know how full that one is.

## Restore

Search, history, Quick Look and restoring to a folder work as for files. Selecting one file offers all files of the item. Glider never writes into the library, and "original location" is not offered.

## Left to the builder

The interfaces between scan, reading and Photos, how an identifier is stored in the catalog, how temporary files are handled, the exact format of the lists, and what the many small views look like.

## Steps

Each one leaves Glider working, and file backups never change.

0. **Probe**, done except for the later look at the downloads, which has to be known before step 3.
1. **Separate the source** from the file system, without any change in behavior. All existing tests pass.
2. **Photos in the engine**, with a simulated library: names, changes, deletions, interruptions, a library that is empty, half there or another one.
3. **Downloads and space**, with the simulated library.
4. **The real library and the app**: access, preset, preview, overview, texts in both languages, guide. Then a small first backup that the user watches.
5. **Albums as folders and shared albums.**

Later: import into Photos, a second Mac, photos and files in one preset.
