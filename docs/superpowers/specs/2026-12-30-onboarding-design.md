# Onboarding

Status: approved by Timo on December 30, 2026 (steps, audience, always dark), and built

## Why

A new user opens Glider and sees an empty window that says "No Presets". Nothing says what Glider does, and nothing about it is memorable. The onboarding shows what Glider is, sets up what it needs and ends where the first backup begins.

## Who sees it

- It opens by itself, in place of the main window, if Glider has no presets and the onboarding was never finished. Presets that cannot be read count as presets.
- Not if macOS has opened Glider at login or Shortcuts has.
- Finishing, "Set Up Later" and closing the window all count as finished. The main window opens then.
- "Welcome to Glider" in the Help menu shows it again at any time, with the animation.

## The window

1000 × 620 points, fixed size, no title, always dark, with the usual close button. The ground is the night version of the icon's sky: `#050C12` at the edges, up to `#0C202C` behind the center. The accent is the glider's orange `#FF6A3D`, second ink is the pale blue of the copies `#BFE6F0`. System font.

Bottom bar on every page: a round back button (not on the first page), the progress as short dashes with the current one longer and orange, and on the right the button to go on with a ⏎ hint. Return goes on, ⌘[ goes back. Left and right pages: text on the left (about 40 %), content on the right.

The later pages have a still, faint field of the same dots at the lower edge.

No label above a headline, no gradient text, no glow around things for decoration.

## 1. Welcome

An authored moment of about five seconds. Everything in it is drawn on a coarse grid (one cell is 2 points) and reduced with an ordered 8 × 8 Bayer threshold, so shading turns into dots. The picture is a function of time and has no state.

| Seconds | What happens |
| --- | --- |
| 0 – 0.6 | Dark. Dots of deep blue light rise from the lower edge like a horizon. |
| 0.3 – 2.7 | The flock. 108 folders, documents and pictures fly in from all edges on banked curves, in three depths. They tilt and turn as if carried by air. The closest are up to 240 points large and pass quickly, the farthest are small and dim. Most are pale blue, about one in eight is orange. |
| 2.4 – 3.5 | The thermal. All of them bend into three even spiral arms around the place of the icon, get faster and smaller, and leave trails of dots. Light gathers in the center. |
| 3.4 – 4.4 | The landing. A ring of dots runs outward. Glider's icon forms from the same dots in its own colors, then resolves into the real, sharp icon. |
| 4.2 – 5 | Headline, sentence and bottom bar appear. |

After that a few small items keep drifting far behind the icon, dim and slow. This stops while the window is not visible.

A click, Return, Space or Escape during the animation jumps to the end. With Reduce Motion nothing flies: a still field of dots with the icon, which fades in. VoiceOver only hears the text.

- Headline: "Your files, in two places."
- Sentence: "Glider copies your folders, iCloud Drive and photos to a drive or server of yours."
- Button: "Get Started"

## 2. What it does

Headline: "Backups you can open in Finder". Text: "Glider makes normal files and folders, not one big archive. You can read them on any Mac, also without Glider."

On the right five tiles in two columns with different heights, all visible without scrolling. Each tile shows a small working picture of the thing, made of real interface parts, and a short title. It plays once when the page appears, one after the other, and again when the pointer rests on it.

- Normal files: a Finder-like list with files that appear one by one
- Earlier versions: a stack of the same document, from today back to last month
- Files in iCloud: a file with a cloud symbol is downloaded, copied, and its space is given back
- Skips what you can rebuild: `node_modules` and `DerivedData` drop out of a list
- Runs by itself: a drive is connected and the backup starts

## 3. Permissions

Headline: "What Glider may do". Text: "All of this is optional. You can change it later in Settings."

Rows with a symbol, a name, a sentence and the control. They show the real state and refresh when Glider becomes active again, as the settings do.

- Open at login: a switch. "Glider waits in the menu bar. It only backs up while it is open."
- Notifications: "Tells you when a backup fails or needs a decision."
- Photos: only on macOS 27 or later. "Only needed to back up your Photos library."

Below: "macOS asks about folders when you add them."

## 4. The first backup

Headline: "What should Glider back up first?". Text: "You choose the folders and the destination next. Nothing is copied until you have seen a preview."

Three large choices, no button to go on: "Files and Folders", "Photos Library" (macOS 27), "Connect Existing Backup". Each has a dithered picture and one sentence, finishes the onboarding and opens the main window with the matching sheet. "Set Up Later" at the bottom right only finishes.
