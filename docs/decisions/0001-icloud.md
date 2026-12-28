# 0001 iCloud Drive: downloading, releasing and reading offloaded files

Measured on December 28, 2026 on one Mac with macOS 27.3, using the signed app in `Experiments/AccessProbe` without the sandbox. The probe created 24 files with 29 MB in its own folder in iCloud Drive and removed it at the end.

## Answer

Both conditions of the checkpoint are met. Files in iCloud Drive can be downloaded and released outside Glider's own container. Reading an offloaded file can be prevented from triggering a download.

## Measured

### Reading offloaded files

With `IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES` off for the process:

| Call | Result |
| --- | --- |
| `open`, listing and reading extended attributes | Work, the file stays offloaded |
| `read`, `pread`, `mmap`, `copyfile` | Fail with `EDEADLK`, the file stays offloaded |
| `read` on a thread with the setting on | Downloads the file |

Five seconds after the last call, the file was still offloaded.

### Listing folders

Listing folders and `lstat` worked with the setting off and on, and no file was downloaded. Releasing a whole folder offloaded the files in it, but not the folder itself. A folder whose listing is offloaded was therefore not tested.

### Metadata

| Value | After release | After downloading again |
| --- | --- | --- |
| Size, mode, inode | Same | Same |
| Modification time | Same | Shifted by +80 ns and -57 ns in the two files checked |
| Birth time | Same | Shifted in the same range |
| Status change time | New | New |
| Allocated blocks | 0 | As before |

### Downloading

`startDownloadingUbiquitousItem` works with the process setting off. The `SF_DATALESS` flag and the download status changed in the same sample for 16 KB, 1 MB and 20 MB, and the SHA-256 checksum was right at that moment. The request itself is not reflected in `downloadRequested`.

Four files of 512 KB took 1.7 seconds one after another and 0.6 to 0.9 seconds at once. The files had been uploaded moments before, so these times say little about older files.

### Releasing

| Case | Result |
| --- | --- |
| Uploaded file | Released within 0.3 to 0.6 seconds |
| File with a change that is not uploaded yet, although `isUploaded` was still true | Refused by macOS, `NSCocoaErrorDomain` 512 with underlying `NSFileProviderErrorDomain` -2008 |
| Same file about 4 seconds later | Accepted, and the changed content came back on download |

## Consequences for Glider

- Source modification times count as equal if they differ by less than one microsecond. Otherwise every released file would be backed up again on the next run.
- `SF_DATALESS` from `lstat` is the signal for a finished download. It is cheap and needs no Foundation call.
- `isUploaded` can lag behind, so it is only a hint. The refusal by macOS is the real protection for changes that are not in iCloud yet. A refused release is not an error of the backup. The file stays local.
- New files can stay in the state "not uploaded" for well over half a minute.
- Reading fails with `EDEADLK` if a file was offloaded between scan and copy. That means "download needed", not "unreadable".

## Decided without a measurement

**"Keep Downloaded".** The probe ended this step after a few seconds, because it mistook an unrelated status change for the tester's action. We do not repeat it. Glider releases only files that were offloaded before the run, and a file marked "Keep Downloaded" is normally not offloaded. `CloudState` therefore needs no such field.

## Still open

- Folders whose own listing is offloaded. 127 of 196 containers on this Mac have one, see [0003](0003-access.md).
- Older files that are not in any nearby cache, files of several GB, and a slow or missing connection.
- Files in the containers of other apps, shared folders and file packages.
