# 0004 When Glider releases a downloaded file

December 28, 2026. Builds on the measurements in [0001](0001-icloud.md) and [0002](0002-smb.md). The rules below are covered by tests with a fake iCloud in a temporary folder. A first check with real iCloud files on the same day confirmed downloads, backups, releases, all three modes and an edit right before the release. It also led to the section on timing below. Packages are still open.

## Question

In "save space" mode, Glider downloads files that are only in iCloud, backs them up and gives the space back. When is a backup certain enough for that, also on a server that cannot flush, and what happens after a crash?

## Decision

A file is released only if all of this holds, and any doubt keeps the local copy:

1. The preset saves space.
2. The file was offloaded at the first scan of this run.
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

### After a crash

Glider remembers only in memory which files it has downloaded. After a crash they look like files the user keeps on the Mac, so they are never released. The cost is disk space, at most about one download budget. A record on disk could be out of date by the next run, and releasing by mistake is worse than keeping.

The same holds for a stopped run. A run that loses its destination and finds it again keeps its memory and still releases.

### Time limit for a download

macOS does not say how far a download has come. A download may take 180 seconds plus the time its size needs at 500 KB per second. A pause does not count. After 12 failures in a row, or three per download worker if that is more, Glider stops asking iCloud in this run.

## What stays unproven

- Whether the final rename on a server survives a power failure of the server. The contents were flushed while they were staged, and the original is still in iCloud.
- Whether the copy on a server stays right after the check. That is the task of the integrity check.
- Whether 500 KB per second is a good assumption for large or old files and for slow connections.
- Packages. The system log shows that iCloud treats a package as one item: it is uploaded as a whole, and the files in it never count as uploaded. So files of a package are never released today. The scan may also make macOS fetch a whole offloaded package, past the budget and in every mode. The next check measures this.
