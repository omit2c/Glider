# Contributing

Code, comments, commit messages and documentation are in English.

- Write a test first where there is behavior to test. Tests use temporary folders and never touch real iCloud or network data.
- Glider uses only frameworks that ship with macOS. Please open an issue before adding a dependency.
- Commit no team IDs, certificate names, server names or home folder paths. Put your signing settings in `Config/Local.xcconfig`, which Git ignores.

`glider-dev` contains probes that create, download and delete test files. They only work inside a folder named `Glider Test`.
