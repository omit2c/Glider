# Glider for macOS

Design approved on December 28, 2026. This document describes the first version.

## What Glider is for

Glider backs up files from iCloud Drive and other folders to storage the user chooses. The first setup it has to serve is a Mac with optimized storage and a Synology NAS over SMB. For projects with very many small files, Glider should avoid unnecessary work. A pending iCloud download must not hold up the backup of files that are already available.

At the destination, files stay readable in normal directories, for example in Finder or Synology File Station. Even if the original Mac fails, another Mac running Glider should be able to read the history of a versioned backup from the destination.

Glider is open source under the MIT license. Code, documentation and commit messages are in English. The app is in English and German.

## Agreed so far

- Each preset has its own sources, one destination and a backup strategy. The choices are mirror, incremental and versioned.
- Enabled rules apply automatically. For unknown, conspicuous folders, Glider recommends an exclusion. The user decides.
- Glider can back up several files at once. Each preset defines how it handles files that exist only in iCloud.
- The extended automation covers schedules, events, conditions and connecting SMB shares.
- Restore covers search, individual versions and, for versioned backups, time travel through complete backup states.
- The app runs natively on the Mac. The menu bar is enough for background operation. A standalone backup engine runs in the same process.
- The project is open source under the MIT license, with English as its language.

The Apple photo library, shared albums and continuous backup on every file change are left for later versions. Ordinary image and video files are part of the backup. Glider does not create a bootable system image. It needs no Glider account and no server of its own.

## Architecture options

| Option | Advantage | Cost and limits |
| --- | --- | --- |
| A. Interface and backup tightly coupled | Few components for the first app | Tests and speed measurements depend more heavily on the interface. |
| B. Standalone Swift module inside the app process | Engine can be tested separately, runs from the menu bar | No backups run after quitting. |
| C. Separate background service | Jobs run independently of the interface | Extra process communication, permission handling and error handling |

The choice is **B**. Closing the window leaves jobs and schedules running. On ⌘Q, Glider stops handing out new work, saves its progress and quits. An interrupted run can be resumed. If network access is blocked, a later restart must work even without a clean shutdown. A service would only become necessary if jobs had to continue after ⌘Q.

## Using the app

This is a proposal for the native interface. English is the base language. All interface text goes through a String Catalog, so contributors can add translations. The main window shows the presets in a sidebar. The detail view first answers which destination is active, when the last complete backup succeeded and whether anything is missing. From each preset, the user can reach analysis, exceptions, history and restore.

Example of a running job with made-up values

    iCloud Drive → Synology / Backups
    Last complete backup yesterday at 8:00 PM
    21,480 files backed up · 326 files/s · 38 MB/s
    3 downloads from iCloud · 8 copies · 2 recommendations
    [Pause]  [Stop]  [Details]

The menu bar shows activity or a need for action and offers start, pause, resume, stop and access to the main window. From macOS 27.3, a running job is also a Live Activity. macOS only lets it start while Glider has a visible window, but it stays when the window is closed. If the duration is unclear, Glider names the current bottleneck. A remaining time only appears once there is a reliable estimate. The interface supports keyboard, VoiceOver and the system settings for appearance and motion.

### Presets

A preset stores a name, a stable identifier, one or more sources, a destination directory, strategy, retention, exclusion profiles and custom rules, iCloud mode, concurrency and automation. The user can create, edit, duplicate and remove presets. Removing a preset leaves its backups at the destination.

Sources are the iCloud Drive the user has granted access to or its subfolders, Desktop and Documents, and local, external or mounted network folders. The app shows areas it cannot access. Identical or nested sources must not produce duplicate copies. Each source gets a permanent, unique folder name at the destination. "All of iCloud Drive" also includes the app folders Finder shows there. Technically they sit next to the actual iCloud Drive folder and have to be discovered separately. If Glider cannot read an app folder, it says so before the first run.

Glider manages its own subfolder for each preset. It rejects overlaps with sources, other backup directories and data it does not own. Changing the destination either starts a new backup set after a preview or explicitly reconnects a matching existing backup. Old destinations are kept. A change of strategy applies from the next confirmed run. Historical states already promised stay protected. If the new method could not preserve them, a new backup set begins.

### Analysis and rules

Before the first backup, Glider shows a preview. It lists new, changed, unchanged, excluded, online-only and presumably removed entries along with data sizes. Unknown values stay recognizable as unknown. The preview changes neither source nor destination and requests no file contents from iCloud. Merely opening an offloaded file can trigger a download, so Glider turns this behavior off for scan, preview and the "Local files only" mode through the system policy `IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES`. Automation starts only after the setup is confirmed.

Reusable profiles contain rules that can be switched individually, for example for development, Xcode, Python, temporary files and macOS. Examples are `node_modules`, `dist`, `target`, `.build`, `.venv` and `__pycache__`. When a profile is enabled or changed, Glider shows the affected presets and examples. A folder name alone never justifies an exclusion without asking.

Rules apply to selected paths, folder names at any level, extensions and wildcard patterns. Explicit exceptions in the preset take precedence. An excluded tree with an exception is searched only along the necessary paths. Running jobs use a fixed copy of the rules. Changes apply to the next run.

Glider counts files per subtree and determines the total size where available. Suggestions appear from about 10,000 files or 5 GB, and for many small files, great depth and recognizable build directories. Thresholds are adjustable. Users can accept or ignore suggestions. Until a suggestion is accepted, Glider keeps backing up the folder. Regular runs skip excluded trees early. An optional detailed analysis can determine their size from accessible metadata.

## Backup strategies and layout

After the first run, all three strategies transfer only new and changed content. They differ in how they treat earlier versions and deletions.

| Strategy | On change | On confirmed deletion at the source | Restore |
| --- | --- | --- | --- |
| Mirror | Replace the current copy | Move from the current set to `Deleted` | Current files and deleted files still retained |
| Incremental | Replace the current copy | Leave the last copy in the current set and mark it in the catalog | Last saved version per path |
| Versioned | Keep the previous version | Archive the last version | Individual versions and every retained complete state |

Proposed structure for a versioned preset

    Glider Backups/Projects/
        Current/Documents/Project/Quote.pdf
        Versions/2026-12-28_180000-2F83/Documents/Project/Quote.pdf
        Deleted/2026-12-28_190000-91AD/Documents/Project/Notes.txt
        .glider/

The visible folders contain ordinary files. A timestamp plus a run identifier avoids collisions. Glider stores earlier content separately only when needed. The management data under `.glider` includes the backup set identifier, the format, checksums, the exported catalog, the settings of the preset and information for resuming. Anyone who writes directly into the backup folders can damage the history. When Glider detects outside changes, it reports the conflict and does not overwrite the affected file.

### Protection against data loss

A missing source, a read error, a cloud placeholder and a changed exclusion rule are not deletions. Paths removed from the scope stay backed up and are listed separately. Only a complete, trustworthy inventory of the same source allows files to be removed from `Current`. If the identity is unclear, the source has become empty or the scan may be incomplete, no cleanup takes place. Anyone who no longer needs such files, for example a `node_modules` excluded later, removes them with the action "Delete excluded files from destination". Glider first shows paths, count and size and asks for confirmation. Older states then list these paths as removed.

Proposal for the first version. From 1,000 deletions, or from 10 percent of the previous set with at least 20 affected entries per source, Glider waits for confirmation before it replaces or removes files in `Current`. It keeps backing up new files in the meantime. Conspicuous replacements and type changes also count in this check. The preview names the affected paths and the extent. A later run checks the situation again.

Retention is configurable per preset and initially unlimited. For mirrors, the age of deleted files counts. For versioned backups, the period determines which complete points in time are still offered. Glider removes only versions that no protected state needs any more. It always keeps the last complete state. Before retention is shortened for the first time, Glider shows the consequences. A destination running low on space never causes Glider to shorten retention on its own. With incremental backups, files deleted at the source are kept without a time limit until the user explicitly removes them.

## iCloud and local space

| Mode | Behavior |
| --- | --- |
| Save space | Request missing content. After a successful backup, release the local copy under the conditions below. |
| Keep local | Request missing content and leave it on the Mac afterwards. With storage optimization on, macOS may later offload it by itself. |
| Local files only | Request no downloads. List skipped files with reason and path. |

The default is "Save space". Glider records the local state before a download. It requests the release of an individual local copy only if it started the download itself, the finished file is in `Current`, its checksum is in the journal and it has been unchanged and synced since. This happens file by file during the run. That way a first run also fits the budget when its cloud files together are larger than the free space. Files that were already local, whole folders and cases of doubt are left untouched. If the release fails, Glider reports it separately. The backup engine deletes no originals. Files marked "Keep Downloaded" in Finder are protected because Glider only releases files that were offloaded before the run that downloaded them. If a run is stopped, the next one releases its downloads, but only those that nobody has touched since.

An adjustable budget limits the total size of downloads Glider requests at the same time. A reserve of free space is always kept. If a single file does not fit, Glider continues with others and offers a deliberate adjustment. If the size is unknown, Glider acts conservatively. The budget is no guarantee of how much storage macOS actually uses.

The implementation uses the functions Apple documents for [requesting iCloud files](https://developer.apple.com/documentation/foundation/filemanager/startdownloadingubiquitousitem%28at%3A%29) and [releasing local copies](https://developer.apple.com/documentation/foundation/filemanager/evictubiquitousitem%28at%3A%29), as far as they work for the chosen folder. Status, access rights, pinned local availability and behavior under parallel changes must be checked with real test files. If a reliable signal is missing, the local copy is kept.

## Process, speed and interruptions

1. Glider checks the identity and reachability of sources and destination, permissions, space and open operations. A missing network path must never come into being as a local substitute folder.
2. The scan compares paths, file type, size, modification time and available stable identifiers with the local index. For doubtful matches, Glider checks the content or backs up again. An explicit content check also covers changes with unchanged metadata.
3. Bounded queues separate scan, iCloud downloads and copying. In a normal run, available files can be prepared early. As soon as the scan is complete, Glider checks the entire change set against the protection rules. The scan reads only metadata and waits for no download. After that, each finished file moves to `Current` individually, even if the run takes days. Automatic mode adjusts concurrency based on throughput, wait times and errors. Manual upper limits apply separately to downloads and copies. Large files are processed in chunks.
4. Glider first writes new content to a temporary area at the destination and computes SHA-256 along the way. It checks whether the source stayed unchanged in the meantime. Faulty or unstable files are retried a limited number of times with growing intervals. An error that cannot be resolved stays in the report with path and cause. After writing, Glider compares the size at the destination. In a normal run it does not read the file back over the network, because that would roughly double the traffic. The separate integrity check does that job.
5. For versioned presets, Glider moves the previous version to `Versions` before the new one takes its place. With the other strategies, the old file stays until the new one is completely written and replaces it. A durable journal at the destination describes every step begun and the associated file versions. After an interruption, the engine must be able to clearly complete or undo every open file step. Unclear states block further changes.
6. At the end of the run, Glider publishes the catalog state with a unique completion mark and cleans up temporary files. During the run, `Current` contains a mixture of old and new state. Time travel only offers completed runs.

A run can be complete, completed with omissions, failed, paused or canceled. Deliberately excluded files are not part of the expected set. An unchanged file that is already backed up counts as covered, even if it now exists only in iCloud.

A single unreadable file must not stop the history permanently. If the scan is complete and only the content of individual files is missing, Glider completes the run with omissions. The state appears in time travel with a warning and the list of affected paths. If there is an older version of such a file, the state shows it with its date. Confirmed deletions are processed. Automatic cleanup of old states pauses until a complete run succeeds again. The user can permanently accept individual paths as known omissions. They then no longer prevent a complete state and stay visible in the report.

If the scan itself is incomplete, there are no deletions, no cleanup and no new state. Earlier states of versioned presets can be reconstructed in every case. Mirror and incremental backups keep only the last version of each file and promise no earlier states. Glider distinguishes the last attempt from the last complete backup.

Pause, network loss and restart preserve progress at file level. Before resuming, Glider checks source, destination and files already transferred again. An incomplete individual file may start over. "Stop" ends the job in a controlled way. The next run can reuse verified results.

## Catalog and restore

The engine keeps the active SQLite catalog locally. Because of [SQLite's notes on network file systems](https://sqlite.org/useovernet.html), it opens no live database on the SMB share. At the destination it publishes consistent, versioned catalog exports with checksums. When switching, it keeps the generation valid so far until the new one is verified.

A state describes the included relative paths, empty folders, file types, metadata and references to specific content versions. A version has a stable identifier. The catalog tracks where each version is stored, even when it moves from `Current` to `Versions` or `Deleted`. When importing on a new Mac, open journal operations must be evaluated first. The settings of the preset lie next to the catalog, without its destination, without folder bookmarks and with paths relative to the home folder. The new Mac offers them, and the user decides. Without a valid catalog, normal files stay readable. Glider marks points in time it cannot reconstruct instead of guessing a history.

Time travel shows the recorded state of every completed versioned run within retention. It does not promise an atomic snapshot of a source that changes during the scan. Acceptance example with three runs

| Run | Change | Result when restoring this run |
| --- | --- | --- |
| Monday | A and B backed up | A in version 1 and B |
| Tuesday | A changed, C added | A in version 2, B and C |
| Wednesday | B deleted | A in version 2 and C |

The history lists the backups. Each one shows what it added, changed and found deleted, and which files it is missing.

The storage overview adds up the sizes in the catalog by folder and by file, with all versions. Glider measures the volume after each backup and keeps one value a day for 60 days, only on this Mac. It warns below 5 % or 50 GB of free space, whichever is less, or if the trend of at least 14 days fills the volume within 30 days. The largest single change does not count as a trend.

Search covers names and paths including deleted entries. The user selects a file, a folder or a complete state. Glider suggests a new destination folder. When restoring to the original location, it shows conflicts and offers skip, keep both or explicitly confirmed replacement. It removes no additional files. A single file or version can be looked at without restoring it. Glider reads it into a temporary read-only file, compares it with the catalog and shows it with Quick Look. Before replacing, it checks the restored content against the catalog. A separate integrity check rereads the backed-up files on request and reports missing or damaged versions. In addition, each backup rereads the part that is due, so that every copy is read about once a month. What is damaged stays known until the version is intact again or removed. The next backup copies a current file again if its copy is damaged or missing and the source still has the recorded checksum. It stays the same version. A copy whose size or time someone has changed is left alone, and a repair that fails once is not repeated until the user starts a check.

## Automation and SMB

Triggers are manual start, a shortcut or Siri, interval, time of day with weekdays, login, connection of a specific drive and a specific network destination becoming reachable again. Conditions are mains power, allowed Wi-Fi networks and sufficient free space. macOS requires location access for the Wi-Fi name. Glider only asks for it when someone turns this condition on. A wired connection satisfies the Wi-Fi condition by default and can be switched off per preset. Unknown permissions or an unknown Wi-Fi network do not satisfy a condition that is set. Manual starts can ignore a skippable condition once after a notice. Destination identity and space requirements stay binding.

Optionally, the main app starts at login through [ServiceManagement](https://developer.apple.com/documentation/servicemanagement/smappservice). Glider can catch up on missed schedules once at launch or wake and prevent automatic idle sleep during a run. It does not wake a Mac that is switched off. Repeated triggers are combined. As a first default, one preset runs at a time with many files in parallel. A preset can have a speed limit, for the whole day or a part of it. It covers everything a backup or a check moves to or from the destination, but not downloads from iCloud and not a restore. Waiting, unreachable destinations do not block other presets.

When needed, Glider connects the configured SMB share using macOS facilities. Credentials stay in the keychain. Neither logs nor presets nor catalog exports contain passwords. If the login is missing, the app asks the user for help. On network loss it waits, checks again at growing intervals and only continues after verifying server, share and backup identifier. Only one Mac may write to a backup set. An open or foreign write operation must be resolved before a takeover.

## Technical proposals and limits

- SwiftUI and, where needed, AppKit, native system components and, from macOS 26, the system's own look with Liquid Glass. The proposed minimum version is macOS 15. The first version runs locally as a Mac app with no additional server services. It runs without the App Sandbox. The maintainer's builds are signed with a Developer ID certificate so that access rights already granted survive new builds. Contributors can build with their own signing identity. No team ID or certificate is hard-coded in the project. Notarized downloads outside the App Store stay possible. The App Store would require the sandbox and change folder access and the SMB connection.
- A separate Swift module contains backup, catalog, comparisons and restore. Swift Concurrency and actors coordinate the work. Blocking file and network access runs off the UI thread. CryptoKit computes checksums.
- The user grants access through the macOS folder picker. Glider stores durable access references and specifically requests expired rights again. The first technical check clarifies in particular the actual access to iCloud Drive, SMB and Wi-Fi names without the App Sandbox and whether Full Disk Access is needed.
- Glider preserves file contents, names, directory structure, empty folders and modification times. It carries over further macOS metadata where the destination supports it and names restrictions. If content-relevant data is lost, it must not report complete success. Glider stores and versions file packages per contained file so that a small change does not copy the whole package. If a package changes during the backup, Glider repeats it as a whole. Restore treats it as a unit. Symbolic links are treated as links and never followed during traversal. For incompatible names, letter case, Unicode collisions or unsupported links, Glider reports the conflict. It overwrites nothing silently.
- During restore, backup paths are treated as untrusted. Absolute paths, directory escapes and redirections through existing links must not write outside the chosen destination. Access control for the directly readable files lies with the respective storage system.

## How we check the first version

- A test set with at least 100,000 small files, deep directories and a few large files shows the costs of scan, transfer and verification separately. Serial and parallel operation are compared, each with and without exclusions, on the first run and on the unchanged second run. The second run transfers no unchanged payload data. Target: the parallel first run with small files is at least three times as fast as the serial one on the same NAS. If Glider misses that, we look for the bottleneck before expanding the interface further.
- An artificially delayed cloud file does not block local copies. Real iCloud test files prove the three modes, the protection of existing local copies and the behavior when space runs out.
- Preview and actual run match for unchanged inputs. Exceptions also work beneath excluded folders. New recommendations do not change the job.
- Simulated connection drops, the process ending during a replacement and a full destination damage no confirmed state of a versioned preset. With the other strategies, every path afterwards holds either the old or the new complete file. A wrong volume, an incomplete scan and mass deletions trigger the intended blocks.
- All three strategies are checked with changes, deletions and re-creation at the same path. After loss of the local catalog, the three example states can be restored from the destination on another Mac. A damaged file is detected by the check. Retention removes no version that is still needed.
- Schedules, missed runs, Wi-Fi changes, login, closing the window and ⌘Q are checked separately. SMB and iCloud acceptance uses isolated test folders. Speed claims for the Synology require a real measurement run there.

The exact module split, the database schema, the form of the catalog exports, the concurrency limits and the tuning of the native interface are left to the implementation. Before use with real backups, resuming after interruption, release of local iCloud copies and restore over SMB in particular must be proven.
