# 0005 How fast Glider copies to a NAS

December 28, 2026. Measured with `glider-dev bench` (task 5.2), after [0002](0002-smb.md) had measured single file operations.

## Question

How fast is a whole backup run to the NAS, how much do parallel copying and exclusions save, and is the checkpoint of milestone 5 met? It asks for a parallel first run that is at least three times as fast as a serial one.

## Answer

**About 9 small files per second in parallel.** 100,000 small files would take about 3 hours, extrapolated from 1,500. With an exclusion for `node_modules`, which covers 60 percent of them, it would be 74 minutes.

**The checkpoint depends on what counts as serial.**

| Compared with | Files per second | Parallel is faster by |
| --- | --- | --- |
| The bench with 1 worker, which copies one file while it moves another | 3.7 | 2.5 times |
| Strictly one request after another, one sample of 120 files | 2.8 | 3.3 times |

A second run without changes copies nothing. It takes about 6 seconds for 1,500 files.

Exclusions save the most time, because an excluded file needs no request at all.

## What limits the speed

Every small file needs about 8 requests to the server: create, write, set times, flush, check and move. Four variants were tried and removed again: one mover for each target folder, new staging folders for each batch, one worker for each folder, and 16 workers. All of them reached 9 to 11.5 files per second, which is within the noise of about 15 percent. With 8 threads, a single move took 355 ms instead of 85 ms with one. The requests queue up between the Mac and the NAS, so more of them at once do not help.

The NAS was reached over Wi-Fi through a VPN tunnel. A cable without the tunnel may be faster. That is not measured.

## Setup

- The same NAS and connection as in 0002, with a release build. Part of the time, another test used iCloud on the same connection.
- Small files have 4 to 32 KB of random data, 25 in a folder, up to 12 levels deep. Large files have 100 MB.
- The runs with 1 worker copied 300 small files, the parallel ones 1,500. The whole set of 100,000 files in 4,480 folders was only scanned.
- Every number is the median of up to 3 rounds, with the lowest and highest in parentheses.
- The parallel runs started with 8 threads that copy and 8 that move. Glider adjusted the number.
- Transfer includes creating folders, the journal and moving. Verification reads every copy back and compares its checksum. The Mac may have had some of the contents in memory.

## Measured

| Setting | Exclusions | Run | Files copied | Folders | Scan, s | Transfer, s | Files/s | MB/s | Before and after, s | Verification, s | Workers |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Small files, 1 worker | off | first | 300 | 15 | 0.01 (0.01 to 0.01) | 81.0 (78.6 to 87.9) | 3.71 (3.41 to 3.82) | 0.07 (0.07 to 0.07) | 7.47 (6.46 to 7.52) | 32.5 (30.9 to 38.5) | 1 |
| Small files, 1 worker | off | second, unchanged | 0 | 0 | 0.03 (0.01 to 0.04) | 1.17 (1.03 to 1.18) | - | - | 4.45 (4.09 to 4.80) | - | - |
| Small files, parallel | off | first | 1500 | 69 | 0.04 (0.04 to 0.05) | 165.0 (164.3 to 175.0) | 9.09 (8.57 to 9.13) | 0.17 (0.16 to 0.17) | 8.80 (7.63 to 8.98) | 25.0 (24.2 to 26.7) | 6 to 10 |
| Small files, parallel | off | second, unchanged | 0 | 0 | 0.03 (0.02 to 0.04) | 1.16 (0.90 to 1.81) | - | - | 4.28 (4.17 to 5.80) | - | - |
| Small files, 1 worker | on | first | 150 | 8 | 0.01 (0.01 to 0.04) | 42.0 (41.8 to 43.3) | 3.57 (3.46 to 3.58) | 0.07 (0.07 to 0.07) | 6.77 (6.50 to 7.70) | 14.0 (13.7 to 16.3) | 1 |
| Small files, 1 worker | on | second, unchanged | 0 | 0 | 0.02 (0.01 to 0.02) | 1.11 (0.96 to 1.25) | - | - | 4.42 (3.79 to 4.64) | - | - |
| Small files, parallel | on | first | 600 | 30 | 0.03 (0.02 to 0.04) | 67.0 (62.5 to 67.6) | 8.95 (8.88 to 9.59) | 0.16 (0.16 to 0.18) | 9.65 (7.80 to 10.4) | 9.56 (9.51 to 10.3) | 8 to 10 |
| Small files, parallel | on | second, unchanged | 0 | 0 | 0.02 (0.01 to 0.04) | 1.03 (0.99 to 1.18) | - | - | 4.36 (4.09 to 4.77) | - | - |
| Large files, 1 at once | off | first | 2 | 0 | 0.03 (0.01 to 0.04) | 13.6 (12.8 to 14.9) | 0.15 (0.13 to 0.16) | 14.7 (13.5 to 15.6) | 6.32 (5.83 to 8.29) | 11.8 (10.6 to 12.2) | 1 |
| Large files, 1 at once | off | second, unchanged | 0 | 0 | 0.02 (0.02 to 0.04) | 1.31 (1.22 to 1.32) | - | - | 4.13 (3.87 to 5.74) | - | - |
| Large files, 2 at once | off | first | 2 | 0 | 0.02 (0.01 to 0.03) | 11.7 (10.9 to 17.4) | 0.17 (0.11 to 0.18) | 17.1 (11.5 to 18.3) | 7.30 (6.40 to 7.91) | 9.82 (8.56 to 9.92) | 2 |
| Large files, 2 at once | off | second, unchanged | 0 | 0 | 0.01 (0.01 to 0.03) | 1.08 (0.97 to 1.13) | - | - | 4.36 (3.96 to 4.98) | - | - |

7662 copies were read back, 0 of them were wrong. The second runs copied 0 files.

## Measured: scan of the whole set

| Exclusions | Files found | Scan and comparison with an empty catalog, s |
| --- | --- | --- |
| off | 100000 | 1.57 (1.15 to 1.64) |
| on | 40000 | 0.24 (0.20 to 0.38) |

## Extrapolated, not measured

The transfer time of the sample, multiplied by how many times as many files and folders the whole set has. It assumes that the speed stays the same for hours and that the automatic mode finds nothing better.

| Setting | Exclusions | Files copied in the sample | Files in the whole set | Transfer of the whole set |
| --- | --- | --- | --- | --- |
| Small files, 1 worker | off | 300 | 100000 | 7 h 28 min (7 h 14 min to 8 h 6 min) |
| Small files, parallel | off | 1500 | 100000 | 3 h 3 min (3 h 2 min to 3 h 14 min) |
| Small files, 1 worker | on | 150 | 40000 | 3 h 6 min (3 h 5 min to 3 h 11 min) |
| Small files, parallel | on | 600 | 40000 | 74 min (69 min to 75 min) |
