import Foundation
import GliderEngine

/// Commands for a backup set that already exists. Exit codes: 0 if all is well, 1 for a failure, 2 if
/// something was left out or found damaged.
enum SetCommands {
    static let names: Set = ["import", "restore", "states", "search", "versions", "cleanup", "verify"]
    static let usage = """
               glider-dev import --preset <file> [--catalogs <folder>] [--take-over] [--replace]
               glider-dev restore --preset <file> [--catalogs <folder>] (--run <number> [--path <source/path>] | --version <number>)
                     (--to <new folder> | --original) [--conflicts skip|keep-both|replace] [--dry-run]
               glider-dev states --preset <file> [--catalogs <folder>]
               glider-dev search --preset <file> [--catalogs <folder>] <text>
               glider-dev versions --preset <file> [--catalogs <folder>] <source/path>
               glider-dev cleanup --preset <file> [--catalogs <folder>] [--days <number> | --excluded | --deleted] [--confirm]
               glider-dev verify --preset <file> [--catalogs <folder>]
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
        case "restore": try await restore(arguments)
        case "states", "search", "versions": try await look(command, arguments)
        case "cleanup": try await cleanUp(arguments)
        case "verify": try await verify(arguments)
        default: GliderDev.fail(GliderDev.usage)
        }
    }

    /// Splits `Source/folder/file` into the source and the rest.
    private static func item(_ text: String, in catalog: Catalog) async throws -> (source: Catalog.Source, path: RelativePath) {
        let full = try RelativePath(text)
        guard let source = try await catalog.sources().first(where: { $0.folderName.utf8.elementsEqual(full.components[0]) }),
              full.components.count > 1 else { GliderDev.fail("Start the path with one of the sources, for example Documents/file.") }
        return (source, try RelativePath(validating: Array(full.bytes.dropFirst(full.components[0].count + 1))))
    }

    private static func text(_ bytes: Int64) -> String { bytes.formatted(.byteCount(style: .file)) }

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

    // MARK: History

    private static func look(_ command: String, _ arguments: [String]) async throws -> Int32 {
        guard let options = Options(arguments, flags: [], values: ["--preset", "--catalogs"]), let file = options.presetFile,
              options.plain.count == (command == "states" ? 0 : 1) else { GliderDev.fail(GliderDev.usage) }
        let catalog = try BackupSetLocation(PresetStore.read(file), catalogFolder: options.catalogs).openCatalog()
        switch command {
        case "states":
            for run in try await catalog.offeredRuns() { print("\(run.id): \(run.startedAt.formatted()), \(run.status.rawValue)") }
        case "search":
            let sources = try await Dictionary(uniqueKeysWithValues: catalog.sources().map { ($0.id, $0.folderName) })
            for entry in try await catalog.search(options.plain[0]) {
                print("\(sources[entry.sourceID]!)/\(entry.path): version \(entry.id)\(entry.endRun == nil ? "" : ", deleted")")
            }
        default:
            let (source, path) = try await item(options.plain[0], in: catalog)
            for version in try await catalog.versions(of: path, source: source.id) {
                let end = version.endedAt.map { " until \($0.formatted())" } ?? ""
                print("version \(version.id): \(text(version.entry.version.size)), backed up \(version.backedUpAt.formatted())\(end)")
            }
        }
        return 0
    }

    // MARK: Cleanup

    /// Without `--confirm`, only shows what would happen.
    private static func cleanUp(_ arguments: [String]) async throws -> Int32 {
        guard let options = Options(
            arguments, flags: ["--excluded", "--deleted", "--confirm"], values: ["--preset", "--catalogs", "--days"]),
              let file = options.presetFile, options.plain.isEmpty,
              ["--excluded", "--deleted", "--days"].count(where: options.has) <= 1
        else { GliderDev.fail(GliderDev.usage) }
        let preset = try PresetStore.read(file)
        let action: CleanupAction
        if options.has("--excluded") { action = .excludedFiles(preset.matcher(profiles: RuleProfile.builtIn)) }
        else if options.has("--deleted") { action = .deletedFiles }
        else if let text = options["--days"] {
            guard let days = Int(text), days > 0 else { GliderDev.fail(GliderDev.usage) }
            action = .retention(Retention(days: days))
        } else { action = .retention(preset.retention) }

        let location = try BackupSetLocation(preset, catalogFolder: options.catalogs)
        let writer = try Writer(macID: RunCommand.macID(in: options.catalogs), macName: Host.current().localizedName ?? "Mac")
        let sources = try await Dictionary(uniqueKeysWithValues: location.openCatalog().sources().map { ($0.id, $0.folderName) })
        let service = CleanupService(location, writer: writer, hook: RunCommand.stop)
        let plan = try await service.plan(action)
        switch plan.pause {
        case .nothingComplete: print("paused: there is no complete state yet")
        case .lastRun(let run): print("paused: run \(run.id) was not complete (\(run.status.rawValue))")
        case nil: break
        }
        for run in plan.droppedRuns { print("no longer offered: run \(run.id), \(run.startedAt.formatted())") }
        for entry in plan.versions {
            print("to delete: \(sources[entry.sourceID]!)/\(entry.path) (version \(entry.id), \(text(entry.version.size)))")
        }
        print("to delete: \(plan.total.files) files, \(plan.total.folders) folders, \(text(plan.total.bytes))")
        if plan.leftOver > 0 { print("left over from an earlier cleanup: \(plan.leftOver)") }
        guard options.has("--confirm") else { return 0 }

        let report = await service.run(plan)
        for entry in report.leftAlone { print("changed by someone, left alone: \(sources[entry.sourceID]!)/\(entry.path)") }
        print("deleted: \(report.removed.files) files, \(text(report.removed.bytes)); left for the next cleanup: \(report.leftOver)")
        if let failure = report.failure { print("reason: \(failure)") }
        return report.failure != nil ? 1 : report.leftAlone.isEmpty ? 0 : 2
    }

    // MARK: Integrity check

    private static func verify(_ arguments: [String]) async throws -> Int32 {
        guard let options = Options(arguments, flags: [], values: ["--preset", "--catalogs"]), let file = options.presetFile,
              options.plain.isEmpty else { GliderDev.fail(GliderDev.usage) }
        let check = try IntegrityCheck(BackupSetLocation(PresetStore.read(file), catalogFolder: options.catalogs))
        let run = Task { await check.run() }
        // Control-C stops the check and shows what it has found so far.
        signal(SIGINT, SIG_IGN)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT)
        interrupt.setEventHandler { run.cancel() }
        interrupt.resume()
        for await progress in check.progress {
            print("\(progress.filesDone) of \(progress.filesTotal ?? 0) files, \(text(progress.bytesDone)), \(text(Int64(progress.bytesPerSecond)))/s")
            fflush(stdout)
        }
        let report = await run.value
        for problem in report.problems { print("\(problem.reason): \(problem.path) (version \(problem.version.id))") }
        for problem in report.uncertain { print("uncertain, \(problem.reason): \(problem.path) (version \(problem.version.id))") }
        print("intact: \(report.intact.files) files, \(text(report.intact.bytes))")
        if report.wasCanceled {
            print("stopped before the end")
            return 3
        }
        if let failure = report.failure { print("reason: \(failure)") }
        return report.failure != nil ? 1 : report.problems.isEmpty && report.uncertain.isEmpty ? 0 : 2
    }

    // MARK: Restore

    private static func restore(_ arguments: [String]) async throws -> Int32 {
        guard let options = Options(
            arguments, flags: ["--original", "--dry-run"],
            values: ["--preset", "--catalogs", "--run", "--path", "--version", "--to", "--conflicts"]),
              let file = options.presetFile, options.plain.isEmpty, options.has("--to") != options.has("--original")
        else { GliderDev.fail(GliderDev.usage) }
        let preset = try PresetStore.read(file)
        let location = try BackupSetLocation(preset, catalogFolder: options.catalogs)
        let catalog = try location.openCatalog()

        let selection: RestoreSelection
        if let version = options["--version"].flatMap(Int64.init) { selection = .version(version) } else {
            guard let run = options["--run"].flatMap(Int64.init) else { GliderDev.fail(GliderDev.usage) }
            if let text = options["--path"] {
                let (source, path) = try await item(text, in: catalog)
                selection = .item(path, source: source.id, run: run)
            } else { selection = .state(run) }
        }
        let target: RestoreTarget = options["--to"].map { .folder(URL(filePath: $0, directoryHint: .isDirectory)) } ?? .original(of: preset)
        let choices: [String: ConflictChoice] = ["skip": .skip, "keep-both": .keepBoth, "replace": .replace]
        guard let choice = choices[options["--conflicts"] ?? "skip"] else { GliderDev.fail(GliderDev.usage) }

        let service = RestoreService(location)
        let plan = try await service.plan(selection, to: target)
        print("to restore: \(plan.total.files) files, \(plan.total.folders) folders, \(text(plan.total.bytes))")
        if plan.isCatalogOutdated { print("Another Mac has continued this backup set. Import its catalog to see everything.") }
        for conflict in plan.conflicts {
            print("exists already: \(conflict.url.path)\(conflict.looksIdentical ? ", looks the same" : "")\(conflict.canBeReplaced ? "" : ", cannot be replaced")")
        }
        for old in plan.substitutes { print("older version: \(old.version.path) from \(old.date.formatted()) (\(old.omission.reason))") }
        for omission in plan.omitted { print("was not backed up: \(omission.path) (\(omission.reason))") }
        for entry in plan.gone { print("not kept any more: \(entry.path)") }
        if options.has("--dry-run") { return 0 }

        let report = await service.restore(plan, choices: RestoreChoices(others: choice))
        for url in report.skipped { print("skipped: \(url.path)") }
        for item in report.renamed { print("restored as: \(item.url.path)") }
        for url in report.keptPackages { print("the earlier package had other files and is now: \(url.path)") }
        for path in report.attributeLosses { print("extended attributes are incomplete: \(path)") }
        for problem in report.problems { print("not restored: \(problem.path) (\(problem.reason))") }
        print("restored: \(report.restored.files) files, \(report.restored.folders) folders, \(text(report.restored.bytes)); identical: \(report.identical)")
        if let failure = report.failure { print("reason: \(failure)") }
        return report.failure != nil ? 1 : report.problems.isEmpty ? 0 : 2
    }
}
