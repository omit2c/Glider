import Foundation
import GliderEngine

/// Commands for a backup set that already exists. Exit codes: 0 if all is well, 1 for a failure, 2 if
/// something was left out or found damaged.
enum SetCommands {
    static let names: Set = ["import"]
    static let usage = """
               glider-dev import --preset <file> [--catalogs <folder>] [--take-over] [--replace]
        """

    /// Options in the order in which they were given. Everything else is a plain argument.
    struct Options {
        private(set) var values: [String: [String]] = [:]
        private(set) var plain: [String] = []

        init?(_ arguments: [String], flags: Set<String>, values names: Set<String>) {
            var rest = arguments[...]
            while let argument = rest.popFirst() {
                if flags.contains(argument) {
                    values[argument] = []
                } else if names.contains(argument) {
                    guard let value = rest.popFirst() else { return nil }
                    values[argument, default: []].append(value)
                } else if argument.hasPrefix("--") { return nil } else { plain.append(argument) }
            }
        }

        func has(_ name: String) -> Bool { values[name] != nil }
        subscript(name: String) -> String? { values[name]?.last }

        var presetFile: URL? { self["--preset"].map { URL(filePath: $0) } }
        var catalogs: URL {
            self["--catalogs"].map { URL(filePath: $0, directoryHint: .isDirectory) }
                ?? URL.applicationSupportDirectory.appending(path: "Glider/Catalogs")
        }
    }

    static func run(_ command: String, _ arguments: [String]) async throws -> Int32 {
        switch command {
        case "import": try await importCatalog(arguments)
        default: GliderDev.fail(GliderDev.usage)
        }
    }

    // MARK: Import

    private static func importCatalog(_ arguments: [String]) async throws -> Int32 {
        guard let options = Options(arguments, flags: ["--take-over", "--replace"], values: ["--preset", "--catalogs"]),
              let file = options.presetFile, options.plain.isEmpty else { GliderDev.fail(GliderDev.usage) }
        var preset = try PresetStore.read(file)
        // On a new Mac, the preset names the folder but not the set.
        let isNew = preset.backupSetID == nil
        if isNew {
            let folder = URL(filePath: preset.destination.lastKnownPath, directoryHint: .isDirectory)
            let volume = try preset.destinationVolume ?? VolumeIdentity(of: folder)
            let subfolder = preset.destinationSubfolder ?? preset.suggestedSubfolder
            let address = try DestinationAddress(folder: folder, subfolder: RelativePath(subfolder), volume: volume)
            guard let found = try BackupSetLocation.find(at: address, catalogFolder: options.catalogs) else {
                throw DestinationError.noBackupSet
            }
            preset.backupSetID = found.id
            preset.destinationVolume = volume
            preset.destinationSubfolder = subfolder
        }
        let location = try BackupSetLocation(preset, catalogFolder: options.catalogs)
        let writer = try Writer(macID: RunCommand.macID(in: options.catalogs), macName: Host.current().localizedName ?? "Mac")
        func start(_ seen: WriterRecord?) async throws -> ImportReport {
            try await CatalogImport(location, writer: writer, takingOver: seen, replacingCatalog: options.has("--replace")).run()
        }
        let report: ImportReport
        do { report = try await start(nil) } catch DestinationError.heldByAnotherMac(let held) {
            print("claimed by \(held.writer.macName.isEmpty ? "an unknown Mac" : held.writer.macName) since \(held.since.formatted())")
            guard options.has("--take-over") else {
                print("Make sure that no backup is running there, then use --take-over.")
                return 1
            }
            report = try await start(held)
        }
        if isNew { try PresetStore.write(preset, to: file) }

        for name in report.damagedCopies { print("damaged copy of the catalog: \(name)") }
        if let run = report.newestState { print("newest state: run \(run.id), \(run.startedAt.formatted())") }
        print("sources: \(report.sources.map(\.folderName).joined(separator: ", "))")
        if report.wasOutdated { print("The destination was newer than the catalog. Every file was looked at.") }
        for run in report.unknownRuns { print("cannot be shown: run \(run.id), \(run.startedAt.formatted())") }
        print("found elsewhere: \(report.relocated), recovered from journals: \(report.recovered), lost: \(report.lost.count)")
        for entry in report.lost { print("lost: \(entry.path)") }
        return report.damagedCopies.isEmpty && report.lost.isEmpty ? 0 : 2
    }
}
