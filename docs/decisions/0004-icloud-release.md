# 0004 When Glider releases a downloaded file

December 28, 2026. Builds on the measurements in [0001](0001-icloud.md) and [0002](0002-smb.md). The rules below are covered by tests with a fake iCloud in a temporary folder. A first check with real iCloud files on the same day confirmed downloads, backups, releases, all three modes and an edit right before the release. It also led to the sections on timing and packages below. That evening, the check passed for packages, too.

## Question

In "save space" mode, Glider downloads files that are only in iCloud, backs them up and gives the space back. When is a backup certain enough for that, also on a server that cannot flush, and what happens after a crash?

## Decision

A file is released only if all of this holds, and any doubt keeps the local copy:

1. The preset saves space.
2. The file was offloaded at the first scan of this run. Or an earlier run has downloaded it, and nobody has touched it since, see below.
3. Glider requested the download, and nobody else had before.
4. The copy is in `Current`, the journal step is done and the catalog has recorded it.
5. The destination confirms the copy, see below.
6. The source is unchanged. If only its inode or status change time differs, contents and attributes are compared.
7. iCloud reports the file as uploaded and without a conflict.

macOS has the last word. It refuses to release changes that are not in iCloud yet.

A file that stays is listed in the report with the reason. It is backed up, so it does not count as an omission.

### Confirming the copy

| Destination | Rule |
| --- | --- |
| Volume that can flush | The batch was flushed before the catalog recorded it. Size and time of the copy must match. |
| Network share | Glider reads the published copy back without the local cache and compares the checksum. |
| Neither | Nothing is released. |

Reading back doubles the traffic for downloaded files, but not for others.

### Not right after the download

macOS is not done with a file the moment its contents are here. In the check, seven files were released between 0.46 and 3.6 seconds after they had arrived. The two released within 0.7 seconds were fetched again two seconds later, by the same request. The five released after 0.9 seconds or more stayed released.

So Glider releases a file only 3 seconds after its arrival, and only once macOS no longer reports it as downloading. No contents were at risk, but the space was not given back.

### Packages

A file package such as `.rtfd` or `.band` is a folder that Finder shows as one file. iCloud treats it as one item too. Measured with a real package on December 28, 2026:

- Only the folder ever counts as uploaded, the files in it never do. macOS refuses to release a single file in it and accepts the folder.
- An offloaded package is an empty shell. Its folder can be looked at without a download and keeps its time. Any look inside fetches all of it.
- After a download, the files are new ones to the file system, and their times are cut to whole seconds.

So Glider does not enter an offloaded package during the scan. What happens depends on the time and permissions of its folder:

| Package | "Save space" and "keep local" | "Local files only" |
| --- | --- | --- |
| Same as in the catalog | Left alone, nothing is downloaded | The same |
| New or changed | Downloaded, backed up and published as a whole | Reported as only in iCloud |

The release also covers the whole package. Every file in it needs a confirmed copy, including files that this run did not have to copy, and nothing in it may have changed since.

Nobody knows the size of a package that is new. It gets half of the space that is left in the budget until it has arrived, and ten times the time limit of a small file. If it turns out larger than the budget, it is backed up anyway, because it is here by then.

Because the times are cut, the first download of a package that was backed up before makes its files look changed. That costs one extra version of each file.

### After a stop

*Changed on December 29, 2026. Before, the downloads of a stopped run stayed on the Mac for good, which could be hundreds of files.*

At the end of a run, Glider writes down which files it has downloaded and not released. The record lies next to the local catalog and never goes to the destination. The next run releases these files under the same conditions as its own downloads.

A record can be out of date, and releasing by mistake is worse than keeping. So it holds size, modification time, status change time, inode and permissions of each file, and for a package of everything in it. The next run ignores every file that differs in any of them. Such a file counts as one the user keeps on this Mac:

- A file that was offloaded and downloaded again has a new status change time, see [0001](0001-icloud.md).
- An edit, a tag or any other new attribute changes that time, too.
- A file that was only read looks the same as before. Glider releases it, and macOS fetches it again when it is needed.

The next run also tries again if iCloud was not ready or the copy could not be confirmed. It does not try again if macOS refused the release. In another mode than "save space", Glider forgets the record.

A download that was still on its way when the run ended is not in the record, so the file stays.

### After a crash

A crash leaves no record of its own. The files that this run has downloaded look like files the user keeps on the Mac, so they are never released. The cost is disk space, at most about one download budget.

A run that loses its destination and finds it again keeps its memory and still releases.

### Time limit for a download

macOS does not say how far a download has come. A download may take 180 seconds plus the time its size needs at 500 KB per second. A pause does not count.

### When iCloud does not deliver

*Changed on December 31, 2026. Before, Glider stopped asking iCloud in this run after 12 failures in a row. Backups of very large libraries ended long before they were done.*

After 12 failures in a row, or three per download worker if that is more, no download begins for 30 seconds. The next pauses take 60, 180 and three times 300 seconds. One download at a time then finds out whether iCloud is back. After 12 arrivals, all workers go on, and the pauses start over. If nothing has arrived after the last pause, about 20 minutes altogether, Glider stops asking in this run. As long as something arrives after each pause, it goes on.

- If iCloud says that it is busy, the pause begins at once. It takes as long as iCloud wants if that is longer, but at most 30 minutes. Glider recognizes this by the codes 6, 7 and 23 of CloudKit and by its waiting time, also behind another error.
- Files that failed before a pause get a second chance at the end of the run. Packages do not.
- Files that failed in the last backup as well say little about iCloud, so they never cause a pause. Otherwise a few broken files would hold up every backup for 20 minutes.
- While other files are still being copied, the backup shows that. It says "Waiting for iCloud" only if nothing else is left to do.

## What stays unproven

- Whether macOS changes the status change time of a downloaded file by itself. If it does, the file stays, and only the space is not given back.
- Whether "Keep Downloaded" in Finder always changes that time. A user could mark a file between a stop and the next run.

- Whether the final rename on a server survives a power failure of the server. The contents were flushed while they were staged, and the original is still in iCloud.
- Whether the copy on a server stays right after the check. That is the task of the integrity check.
- How macOS reports that iCloud limits the requests. Apple documents this for CloudKit only, not for iCloud Drive or Photos. The tests play such an iCloud.
- Whether 500 KB per second is a good assumption for large or old files and for slow connections.
- Whether every change to a package moves the time of its folder. If another device changes a file deep inside an offloaded package and the folder keeps its time, Glider notices only once the package is on this Mac again. The same applies to a change made on this Mac if macOS offloads the package before the next backup.
