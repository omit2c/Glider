# Acceptance of the first version

December 28, 2026. This follows the list "How we check the first version" in the [design](superpowers/specs/2026-12-28-glider-design.md), point by point.

## Result

**Not accepted yet.** Everything that one Mac can check without its user has passed. One bug turned up on the way and is fixed. Two things are open:

- A restore over SMB on a second Mac, or in a second user account.
- Schedules, sleep and login on a real Mac.

On December 29 the maintainer accepted the measured speed, see below. They also confirmed that iCloud space is freed after a backup was stopped and continued, and that Glider works in real use next to another backup app.

## How it was checked

`Engine/Acceptance/acceptance.py` runs whole backups with the release build of `glider-dev` and compares contents, dates, permissions, flags, attributes and link targets with its own code. It never relies on what Glider says about its own copies.

| Part | What it does | Local folder | NAS over SMB |
| --- | --- | --- | --- |
| `days` | Three days with changes, deletions and re-creation, for each strategy. Then import and restore with a new Mac ID, and a damaged and a missing copy | Passed | Passed for each strategy |
| `kill` | `kill -9` nine times during a run, for each strategy: when the Mac claims the backup, when a random file is replaced, and at any time | Passed | Passed for each strategy, with five to eight kills |
| `protect` | Many deletions, an empty and a missing source, another volume at the same path | Passed for each strategy | Passed, versioned |
| `full` | Another program fills the volume during a run | Passed, on a disk image | Not run, it would fill the NAS |
| `large` | 100,000 small files and three of 300 MB | Passed | Not run, about 3 hours |

The first three `kill` checks on the NAS hit a time limit after seven and eight kills. Their backups were then finished and checked separately, and a second set with five kills ran to the end.

The NAS and the connection are the ones from [0002](decisions/0002-smb.md), a Synology over Wi-Fi and a VPN tunnel. All test folders were new and were removed afterwards.

## Point by point

### Large sets and speed

| 80,003 files after exclusions, 100,003 in all, local SSD | Seconds |
| --- | --- |
| Preview | 0.6 |
| First run | 14.2 |
| Second run, copies nothing | 1.2 |
| Integrity check | 2.1 |
| Restore | 11.2 |

These are single samples from a Mac that was busy with other checks. They show that the size is no problem, and say nothing about a NAS.

[0005](decisions/0005-speed.md) has the measurements for the NAS, with scan, transfer and verification apart, serial and parallel, with and without exclusions, first and second run. The target was three times the serial speed. Parallel copying is 3.3 times as fast as strictly one request after another, but only 2.5 times as fast as Glider with one worker. That run already copies one file while it moves another. The limit is the number of requests the NAS answers at once. 100,000 small files were not copied to the NAS. From 1,500 files we expect about 3 hours.

### Cloud files

The check with real iCloud files passed on December 28 with 30 checks. It covers the three modes, packages, and local copies that must stay. See [0004](decisions/0004-icloud-release.md).

Delays and missing space cannot be caused on purpose in the real iCloud. Tests with a fake iCloud cover them: `aStalledDownloadDoesNotDelayLocalFiles`, `aDownloadThatNeverArrivesIsAnOmission`, `theReserveOfFreeSpaceIsKept`, `aFileLargerThanTheBudgetIsSetAside`, and the rest of `CloudDownloadTests` and `CloudReleaseTests`.

### Preview and exclusions

- The preview named the same numbers as the run on each of the three days, for each strategy.
- One file changed its contents but kept its size and time. The preview listed it as "to compare", and the run copied it.
- A folder beneath the excluded `node_modules` was backed up as an exception, and nothing else in there was.
- That new recommendations do not change the job is covered by `suggestionsGoOnceTheyAreDecided`.

### Interruptions and damage

- After every kill, each path held the whole old or the whole new file. In a versioned backup, a path could also be empty for a moment, with the old file in `Versions`.
- The next run finished the backup and left nothing in the staging area. The versioned state from before the kills came back completely.
- When the destination filled up during a run, the run failed, every copy was whole, and the earlier state could be restored.
- Lost connections were only simulated, in `ConnectionLossTests`. The checks never ejected the real share, because its user needs it.
- A volume with another identity at the same path was refused. An empty source, a missing source and 30 of 40 deletions deleted nothing. The deletions went ahead after a confirmation.
- `anIncompleteScanDeletesNothing` covers the incomplete scan.

### Strategies and restore

- The copies matched the originals after each day, for each strategy. Mirror moved deleted files to `Deleted`, incremental kept them.
- With only the destination left, a new catalog and a new Mac ID, the import found the backup. All three states of the versioned backup came back with dates, creation dates, flags, permissions and attributes. For the other strategies the newest state did.
- The integrity check found one changed bit in a 5 MB copy that had kept its size and time, and a missing copy. It named nothing else.
- `CleanupTests` covers retention, above all `onlyWhatNoOfferedStateNeedsIsDeleted` and `aCrashNeverLeavesAnOfferForAFileThatIsGone`.

This was the same Mac with a new identity. It proves that nothing but the destination is needed. It does not prove access rights, another macOS version or another user account.

### Automation

`AutomationTests` and `AutopilotTests` cover schedules, missed runs, allowed networks, power and a server that comes back, with a clock and a system of their own. The real ones are open: an ejected NAS, sleep, opening at login, closing the window and quitting with ⌘Q.

## The bug

Glider names the writing Mac in `.glider/writer.json`. SMB shares cannot rename exclusively, so it has to create this file first and fill it a moment later. One kill hit that moment. The file stayed empty, and every later run ended with "held by another Mac" until someone would have taken the backup over by hand. A connection that drops at that moment would have done the same. No copy was affected.

Now a Mac first creates an empty file with its ID in the name. If it later finds an empty record and only its own older file, it knows that the record is its own. With the file of any other Mac there, it still asks. `aMacRecognizesTheRecordItCouldNotFinish` covers this, and the kill check aims at this moment.

## Run it again

```sh
cd Engine
swift build -c release --product glider-dev
Acceptance/acceptance.py days --strategy versioned --destination <an existing folder>
```

The script needs Python 3.11 and the Xcode command line tools.
