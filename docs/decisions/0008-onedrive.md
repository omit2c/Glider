# 0008 OneDrive as a source

December 31, 2026. Measured with one work or school account, OneDrive 26.213.1101 and macOS 27.3, in a folder made for this with files of up to 5 MB. The rules below are covered by tests with a fake OneDrive in a temporary folder.

On the same day, Glider backed up a real folder with 2,369 files (30.6 GB), of which 2,324 were only online. It saved 2,271 files (6.6 GB) in 28 minutes and released every download. OneDrive was closed in between, and the backup was stopped by hand because it did not go on afterwards. That led to the section on the app below.

## Question

Glider was built for iCloud Drive. Does it also work for files that are only in OneDrive, and may it give their space back afterwards?

## What was measured

OneDrive uses the File Provider of macOS, as iCloud Drive does. Its folders lie in `~/Library/CloudStorage`, one for each account.

| | Result |
| --- | --- |
| Recognizing files that are only online | `SF_DATALESS`, as in iCloud. Reading one without permission to download fails with `EDEADLK`. |
| Download with `startDownloadingUbiquitousItem` | Works. 0.2 to 1.5 seconds, and the contents are the same. |
| Release with `evictUbiquitousItem` | Works 5, 30 and 100 seconds after the download, also for new files. |
| Release while macOS still reports the download | Accepted, but the file is back within 10 seconds. |
| Times after a download | The modification time moves by up to 75 ns and the creation date by up to 107 ns. Glider ignores less than 1,000 ns. Inode, size and permissions stay. |
| Packages | One item, as in iCloud. They go and come back as a whole, and only the folder has a state. |
| `ubiquitousItemIsUploaded` | **Not reliable.** It says yes right after a change that is not uploaded yet. |
| Release of such a change | Refused with `NSFileProviderErrorDomain -2008` until it is uploaded. Nothing was lost. |
| Release while OneDrive is closed or has just started | Refused with the same code, see below. |

For a few minutes, macOS refused every release, also of files that were uploaded. OneDrive had quit by itself at about that time: its process was started again within a minute of the refusals, and all later releases of uploaded files worked.

Files that Glider had asked for while OneDrive was closed did not arrive after it was opened again. A large file has more than 10 minutes to arrive, so the backup seemed to hang.

## Decision

**All three modes work for OneDrive.** The conditions for a release in [0004](0004-icloud-release.md) stay as they are. They do not rely on the upload state alone, because macOS has the last word, and the original is compared right before.

**The service of a file is told by its path.** Everything in `~/Library/CloudStorage/OneDrive…` is in OneDrive, everything outside of `CloudStorage` in iCloud. Texts, progress and reports name it. Files of other services there get the name of their folder, but nothing about them was measured.

**A refused release is tried again.** For iCloud, a refusal is final. For OneDrive, it may only mean that its app is closed:

1. After about 20 seconds with four attempts while OneDrive is running, the file waits for the end of the run.
2. Then the first of these files gets four more attempts. If macOS still refuses it, the others get one each. So a closed OneDrive does not hold up the end of a run with thousands of files.
3. What is left stays on the Mac. The report says why and that OneDrive may not be running. The next run tries again, if nobody has touched the file since.

Packages skip the second step.

**Glider looks after the app.** As long as a run needs files from OneDrive, it looks every 2 seconds whether the app is running:

- If it is closed, nobody asks for files or releases any. The time does not count for files that are on their way. Files that are on this Mac are still copied.
- Glider opens the app in the background at once, after 1 minute and after 5 minutes.
- Once the app has been running for 5 seconds, Glider asks again for everything that had not arrived. Failures from before do not count.
- After 20 minutes, or if the app quits five times without delivering anything, the run goes on without OneDrive. The report says that it was not running, and the next run tries again.

The preset shows what it waits for and has a button to open the app. If the app is still closed after 15 seconds, Glider also shows an alert.

A run without files from OneDrive never opens it. Neither does one with **Local files only**. Glider cannot see whether OneDrive is signed in, paused or done with its sync.

As a second safeguard for all services, Glider looks every 30 seconds whether macOS is still busy with a download, and asks again if not.

**Files that cannot be released do not fill up the Mac.** Downloads always leave the reserve of free space, 5 GB unless the preset says otherwise. What does not fit is listed, and a later run goes on there.

**Each service has its own pauses.** If OneDrive delivers nothing, files in iCloud are still backed up in the same run.

**Add Folder has one entry for each account.** Listing the names does not make macOS ask for access. That happens once an account is added. In the App Store version, the entry opens the folder with all accounts, because the sandbox cannot list it.

## What stays unproven

- What macOS answers while OneDrive is signed out or paused.
- Whether OneDrive always delivers once it was asked again. Only the tests with the fake one show that so far.
- "Always Keep on This Device". The File Provider lets a service forbid releases, and Glider accepts a refusal. It was not tried.
- Files of several hundred MB, and a OneDrive that limits the requests.
- Personal accounts, several accounts in one preset, and shared libraries.
- Folders that were never opened on this Mac.
- The App Store version with a real OneDrive.
