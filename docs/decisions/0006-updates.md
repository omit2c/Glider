# 0006 Updates with Sparkle

December 29, 2026, macOS 27.3, one Mac.

## Decision

Released copies of Glider update themselves with [Sparkle](https://sparkle-project.org) 2.11. It is the only external package. Only the app uses it, `GliderEngine` and `GliderState` still build without any.

- Glider asks before it checks automatically. It then checks once a day and sends no profile of the Mac.
- An update that the daily check finds opens no window. It appears as a button at the bottom of the sidebar and in the menu bar menu. After "Remind Me Later" the button stays, after "Skip This Version" it goes.
- Nothing is downloaded or installed without a click. `SUAllowsAutomaticUpdates` is off, because a backup app should not change behind its user's back.
- An update never interrupts a backup, a restore, a check or a cleanup. Glider restarts once nothing runs and nothing is queued.
- A copy built from source has no feed address (`GLIDER_FEED_URL` is empty) and does not look for updates. Otherwise it would replace itself with a release.
- Every update carries two signatures: Developer ID, and an EdDSA key that belongs to Glider alone. The app contains only the public half.

## Checked

A test copy with its own name, data and key updated itself from 0.1 to 0.2, from a server on the same Mac.

| Case | Result |
| --- | --- |
| The check in the background finds the update | The button appears, no window opens |
| "Remind Me Later", then opened again | The button is still there |
| "Skip This Version" | The button goes |
| Installed while nothing runs | Restarts as 0.2 |
| Installed while a backup is paused | Glider stays open and says that it waits. After the backup has finished as complete, it restarts as 0.2 |

## Found on the way

- If the app postpones the restart, Sparkle leaves its window open with a button that no longer does anything. Glider hides that window and shows the waiting itself.
- With the hardened runtime but without a certificate, macOS does not load `Sparkle.framework`, and a release build crashes at launch. Builds without a certificate therefore go without the hardened runtime.

## Not checked

- An update of a notarized copy, downloaded from GitHub. That needs a first release.
- A Glider in a folder that the user may not write to. Sparkle then asks for an administrator.
