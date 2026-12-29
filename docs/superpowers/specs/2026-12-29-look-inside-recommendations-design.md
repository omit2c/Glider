# Look inside a recommended exclusion

Status: approved by Timo on December 29, 2026, and built

## Why

A recommendation such as "GIT, 8,752 files, 782 MB. Has many small files." only offers to ignore the folder or to exclude all of it. Such a folder usually mixes own work with files that can be made or downloaded again. The user should see what the files are and exclude only what is not needed.

## What the user sees

Each recommendation gets a button "Show Details…" before "Ignore" and "Exclude", in the overview and in the exclusions tab. It opens a window like the one for storage:

```text
GIT                                      8,752 files, 782 MB
Mostly .png, .php and .log

Probably Not Needed
  Build output            Debug, 135 folders    1,033 files   76 MB   [Exclude…]
  Code from others        vendor, 11 folders      814 files    5 MB   [Exclude…]
  Logs                    server/logs             567 files   27 MB   [Exclude…]

All Folders
  ▸ Website                                     1,269 files   43 MB
  ▸ Games                                         962 files   37 MB
```

- A group opens to show its folders. Each folder can be shown in Finder and excluded alone.
- The tree has the most files first. If the folder was recommended for its size, the largest comes first. Every folder in it can be excluded.
- "Exclude…" on a group asks where: only inside this folder, or everywhere in this preset. Both are one rule and also apply to folders that appear later. If the group is a single folder, the first choice is only that one. If folders of that name exist here that do not look like the group, the question says how many, because the rule covers them too.
- After an exclusion, the numbers are counted again. The recommendation then shows what is left, or disappears if that is no longer conspicuous.
- Copies that are already in the backup stay. The question says so, and the exclusions tab offers to remove them, as it does today.
- Without any group, the window only shows the tree.

## How groups are recognized

By names and sizes only. Glider opens no file and downloads nothing. The outermost match counts, so no file is in two groups. A group needs at least 50 files or 10 MB.

| Group | Recognized by |
| --- | --- |
| Build output | A folder that the built-in profiles know, except for packages and caches, or `Debug`, `Release`, `x64`, `bin`, `obj` or `out` that contains typical build files such as `.o`, `.obj`, `.pdb`, `.tlog` or `.class` |
| Code from others | `node_modules`, `vendor`, `Pods`, `Carthage` and similar names, `.framework` and `.xcframework`, or a folder in which at least three folders have a license file of their own |
| Finished apps | `.app` and `.xcarchive` |
| Logs | `log` or `logs`, if at least half of the files are `.log` |
| Caches | `Cache`, `Caches`, `.cache` and those of Python |

A trial of these rules on two real folders explained 35 % and 46 % of their files.

## Goals and limits

- Glider never excludes anything by itself. The heading says "probably", and nothing is selected in advance.
- New rules belong to the preset. Profiles are shared by all presets and stay as they are.
- It must not look as if everything in a group were worthless: the app builds in an `Updates` folder may be the only copies of a release.
- Not part of this: finding folders that exist twice, looking into folders that are not recommended, and photo presets, which have no recommendations.

## Approaches

1. **Tree only.** Simple and never wrong, but the user has to find 135 `Debug` folders alone.
2. **Groups with the tree below.** Finds what is spread over many places. Can guess wrong, so it only suggests. **Chosen by Timo.**

For the data, the window reads the folder again with the existing scanner and the current rules. The catalog would be faster, but it knows nothing before the first backup and shows an old state afterwards.

## Decided while writing

- A group rule inside one folder is a pattern such as `Documents/GIT/**/Debug`, which the rules already support. Everywhere in the preset, it is a folder name. For finished apps, it is `**/*.app` or the extension.
- A folder whose own path contains `*` or `?` cannot be a pattern. There, a group can only be excluded everywhere or folder by folder.
- If parts of the folder cannot be read, the window says so and shows the rest.

## Done when

- Tests cover each group, the lookalikes (a `Debug` folder with only source code, a `logs` folder with documents), nested matches, the rules that "Exclude…" makes, and the new numbers afterwards.
- All texts exist in English and German, and the guide explains the window.
- The window was looked at in light and dark, with made-up folders.
