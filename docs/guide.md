# Glider user guide

Glider backs up iCloud Drive and other folders to an external drive or a server, for example a Synology NAS. The copies stay normal files, so you can open them in Finder without Glider.

Glider needs macOS 15 or later. It is in English and German and follows the language of your Mac. To change only Glider, open **Language & Region** in System Settings and add Glider under **Applications**.

**This is the first release. Keep another backup as well.** The [README](../README.md#before-you-rely-on-it) lists what was tested and what the limits are.

To install it, download the zip file from the [latest release](https://github.com/omit2c/Glider/releases/latest), open it and move Glider to your Applications folder. macOS blocks the first start, because this release is not notarized by Apple. [Install](../README.md#install) in the README shows how to allow it.

![A preset in Glider](images/overview.png)

## The first backup

1. Click **New Preset…**. A preset says what to back up, where to and how. You can have several, each with its own destination.
2. Click **Add Folder**. For all of iCloud Drive, choose **iCloud Drive With App Folders**. macOS then asks whether Glider may read these folders.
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

New presets are versioned. Nothing old is deleted unless you turn on **Delete old versions** and say how many days to keep them.

## Files in iCloud

macOS removes files from your Mac when space gets tight and keeps them only in iCloud. Each preset has a setting for them:

- **Save space** downloads these files, backs them up and removes the download again. Files that were on your Mac before stay there. This is the default.
- **Keep downloaded files** leaves the downloads on your Mac.
- **Local files only** downloads nothing. The files that are missing are listed.

At most 10 GB of downloads wait on your Mac at the same time, and downloads always leave 5 GB free. A single file that is larger than the limit is left out and listed. You can change both numbers under **Advanced**.

Photos that are only in iCloud Photos are not part of a backup. Glider does not support the Photos library.

## Leaving things out

![Exclusions of a preset](images/exclusions.png)

Folders such as `node_modules` have thousands of small files that a program can create again. Glider recommends to exclude such folders, and you decide.

- **Recommended** lists folders with very many files, more than 5 GB or a typical name. **Exclude** leaves the folder out, **Ignore** keeps backing it up.
- **Profiles** are lists of rules for a purpose, such as Development or Python. All presets share them. You can edit them and add your own in Settings.
- **Rules of This Preset** exclude a folder name, a file extension, a pattern or certain items.
- **Always Back Up** makes an exception from all of these.

Files that are already in the backup stay there when you exclude them. **Remove From Backup…** deletes them at the destination. Glider shows the list first, because this cannot be undone.

## Backing up by itself

The **Automation** tab starts a preset at intervals or at fixed times, after Glider is opened, or when the drive or server is connected. You can add conditions: mains power, certain Wi-Fi networks, or enough space at the destination.

- The first backup of a preset is always yours to start.
- Glider only backs up while it is open. Turn on **Open Glider at login** in Settings. It then waits in the menu bar.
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
- The file is only in iCloud, and the preset does not download anything.

**Check Backup** reads every copy right away. That can take hours over a network. Now and then, also restore a folder and look at the files. That is the best test.

## Space at the destination

**Storage** on the overview shows how full the destination is, and how much of that is this backup. **Show Details…** lists the folders and files that take up the most space, with all their versions. If the destination is not there, you see what Glider measured last.

Right-click a folder or file in that list to exclude it. **Exclude** leaves its copies in the backup. **Exclude and Remove Copies…** then shows everything in the backup that your rules exclude, and removes it once you confirm. That includes what you excluded earlier.

Glider measures the space after every backup. It warns you when little is left, or when the destination would be full within 30 days if your backups keep growing as before. It needs about two weeks of backups to know that. To make room, exclude folders and remove them from the backup, keep earlier versions for a shorter time, or use **Remove Deleted Files…** if your preset has that.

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
