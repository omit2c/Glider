# Glider Photos Probe

A small test app that finds out what Glider can expect from the Photos library: how fast it can be read, which originals are only in iCloud, and whether downloads stay on the Mac. It changes nothing in the library. Nothing runs until you click a button.

The window and `~/Library/Logs/GliderPhotosProbe.log` show the same lines: counts, sizes, times and error codes, but no names, dates, places or identifiers. To find its downloads again, the app keeps their identifiers in `~/Library/Application Support/Glider Photos Probe`.

Build it like the [Access Probe](../AccessProbe/README.md), then run `open "build/Glider Photos Probe.app"`.

| Button | What it does |
| --- | --- |
| Count Library | Counts photos, videos, resources, albums and names that occur twice, and measures the time. |
| Test Downloads | Looks which of 600 random originals of your own library are on this Mac, then downloads up to 40 photos and one video. Stops at 500 MB, or if less than 5 GB are free. The contents are not saved by the probe, but Photos may keep them. |
| Look Again | Checks whether those downloads are still on the Mac, reads them again, and shows what has changed in the library since. |
