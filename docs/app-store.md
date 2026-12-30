# The App Store page

The texts for App Store Connect. Lengths are the limits of Apple.

| Field | English | German |
| --- | --- | --- |
| Name (30) | Glider Backup | Glider Backup |
| Subtitle (30) | iCloud Drive, folders, photos | iCloud Drive, Ordner, Fotos |
| Keywords (100) | backup,nas,smb,synology,external drive,versions,restore,sync,mirror,archive,photos library | sicherung,datensicherung,nas,smb,synology,festplatte,versionen,wiederherstellen,spiegeln,archiv |

- **Bundle ID:** `io.github.omit2c.Glider.AppStore`
- **Category:** Utilities
- **Price:** €14.99, with Germany as the base country
- **Privacy policy:** `https://github.com/omit2c/Glider/blob/main/docs/privacy.md`
- **Support:** `https://github.com/omit2c/Glider/issues`
- **App Privacy:** Data Not Collected
- **Screenshots:** 1 to 10, each 2880 × 1800 or 2560 × 1600. Take them with the App Store copy, because its menus are different.

## Description, English

Glider backs up iCloud Drive, other folders and your Photos library to an external drive or a server. Every copy stays a normal file that you can open in Finder, with or without Glider.

• Keep earlier versions, mirror a folder or only add files. You choose for each preset.
• Back up files that are only in iCloud, and get the space back afterwards.
• Skip folders with thousands of files that you do not need, such as node_modules.
• Run on a schedule or when the drive or server is connected. After an interruption, Glider continues where it stopped.
• See a preview before the first backup, and be asked before many files are replaced or removed.
• Restore single files, folders or an earlier state, also on a new Mac.
• Have a part of the copies checked after each backup.

Glider has no account and collects no data. It is open source.

Good to know: Glider backs up folders, not the whole Mac. It works while it is open, also in the menu bar. The copies are not encrypted. Photos need macOS 27.

## Description, German

Glider sichert iCloud Drive, andere Ordner und deine Fotomediathek auf ein externes Laufwerk oder einen Server. Jede Kopie bleibt eine normale Datei, die du im Finder öffnen kannst, mit oder ohne Glider.

• Frühere Versionen behalten, einen Ordner spiegeln oder nur Dateien hinzufügen. Das entscheidest du für jedes Preset.
• Auch Dateien sichern, die nur in iCloud liegen, und danach den Platz zurückbekommen.
• Ordner mit Tausenden Dateien auslassen, die du nicht brauchst, zum Beispiel node_modules.
• Nach Zeitplan sichern oder sobald Laufwerk oder Server verbunden sind. Nach einer Unterbrechung macht Glider dort weiter, wo es aufgehört hat.
• Vor dem ersten Backup eine Vorschau sehen und gefragt werden, bevor viele Dateien ersetzt oder entfernt werden.
• Einzelne Dateien, Ordner oder einen früheren Stand wiederherstellen, auch auf einem neuen Mac.
• Nach jedem Backup einen Teil der Kopien prüfen lassen.

Glider braucht kein Konto und sammelt keine Daten. Der Quellcode ist offen.

Gut zu wissen: Glider sichert Ordner, nicht den ganzen Mac. Es arbeitet, solange es geöffnet ist, auch in der Menüleiste. Die Kopien sind nicht verschlüsselt. Fotos brauchen macOS 27.

## Notes for the review

Glider needs no account and no server. To try it: create a preset with **New Preset…**, add a folder, choose another folder as the destination, click **Create** and then **Back Up…**.

Glider uses `com.apple.security.files.user-selected.executable` because a backup contains whatever is in the folders of the user, including apps and scripts. Without it, macOS marks all restored files as downloads and blocks these. Glider never runs them.

It asks for the location only if the user limits a preset to certain Wi-Fi networks, because macOS gives the name of the network only with this permission. The location itself is not used.
