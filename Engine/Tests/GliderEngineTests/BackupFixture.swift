import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import GliderEngine

/// A preset with its source, destination and catalog in a temporary folder, for tests that need several
/// runs. Everything is checked against the files themselves.
final class BackupFixture: Sendable {
    let root: URL
    private let preset: Mutex<Preset>
    let cloud: FakeCloud
    let source: URL
    var catalogs: URL { root.appending(path: "catalogs") }
    var presetFile: URL { root.appending(path: "preset.json") }

    /// `folder` is where the source lies in the temporary folder.
    init(_ strategy: Strategy, destination: URL? = nil, folder: String = "source") throws {
        setenv("GLIDER_NO_FLUSH", "1", 1)
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: "backup-\(UUID().uuidString)")
        cloud = FakeCloud(storage: root.appending(path: "cloud"))
        source = root.appending(path: folder)
        let target = destination ?? root.appending(path: "destination")
        for folder in [source, target, root.appending(path: "catalogs")] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try Data("mac".utf8).write(to: root.appending(path: "catalogs/mac-id"))
        preset = Mutex(Preset(
            name: "Test", sources: [.init(folderName: "S", folder: FolderReference(bookmark: Data(), lastKnownPath: source.path))],
            destination: FolderReference(bookmark: Data(), lastKnownPath: target.path), strategy: strategy))
    }
    deinit { try? FileManager.default.removeItem(at: root) }

    var saved: Preset {
        get { preset.withLock { $0 } }
        set { preset.withLock { $0 = newValue } }
    }
    var set: URL { URL(filePath: saved.destination.lastKnownPath).appending(path: "Glider Backups/Test") }

    // MARK: Source

    func write(_ text: String, to name: String, modified: Date? = nil) throws {
        let url = source.appending(path: name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        if let modified { try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path) }
    }

    /// Also for a new letter case, which needs a step in between.
    func rename(_ name: String, to new: String) throws {
        try FileManager.default.moveItem(at: source.appending(path: name), to: source.appending(path: "in between"))
        try FileManager.default.moveItem(at: source.appending(path: "in between"), to: source.appending(path: new))
    }

    func remove(_ name: String) throws { try FileManager.default.removeItem(at: source.appending(path: name)) }

    // MARK: Runs

    static let apps = CloudAppWatch.Limits(
        check: .milliseconds(5), settling: .milliseconds(10), openings: [.zero, .milliseconds(50)], waiting: .milliseconds(300))

    func coordinator(
        approval: Approval? = nil, acceptingUnclear: Bool = false, batchSize: Int = 256, checksCompleted: Bool? = nil,
        stallLimit: Duration = RunCoordinator.stallLimit, reconnects: [Duration] = [],
        pauses: [Duration] = [], downloadTime: Duration = .seconds(180), settling: Duration = .zero, stopLimit: Duration = .seconds(20),
        apps: CloudAppWatch.Limits = BackupFixture.apps, throttle: Throttle? = nil,
        connect: @escaping @Sendable (Preset) async -> FolderReference? = { _ in nil }, save: (@Sendable (Preset) throws -> Void)? = nil,
        hook: @escaping @Sendable (RunPoint) throws -> Void = { _ in }
    ) -> RunCoordinator {
        var patience = RunCoordinator.Patience(retries: Array(repeating: .milliseconds(10), count: 3), reconnects: reconnects)
        patience.downloads = downloadTime
        patience.releases = .milliseconds(100)
        patience.settling = settling
        patience.stopping = stopLimit
        patience.iCloud = pauses
        patience.apps = apps
        return RunCoordinator(
            preset: saved, profiles: [], catalogFolder: catalogs, writer: Writer(macID: "mac", macName: "Mac"),
            approvals: approval.map { [path("S"): $0] } ?? [:], acceptingUnclear: acceptingUnclear,
            patience: patience, batchSize: batchSize, checksCompleted: checksCompleted, stallLimit: stallLimit, cloud: cloud, throttle: throttle, connect: connect,
            save: save ?? { [self] in saved = $0 }, hook: hook)
    }

    var photoFile: URL { root.appending(path: "photos.json") }

    /// For a preset with photos. An approval is for all of its sources.
    func photoCoordinator(
        _ library: any PhotoLibrary, _ approval: Approval? = nil, reconnects: [Duration] = [], pauses: [Duration] = [],
        space: Duration = .milliseconds(50), hook: @escaping @Sendable (RunPoint) throws -> Void = { _ in }
    ) -> RunCoordinator {
        var patience = RunCoordinator.Patience(retries: Array(repeating: .milliseconds(10), count: 3), reconnects: reconnects)
        patience.photos = .seconds(20)
        patience.iCloud = pauses
        (patience.spaceChecks, patience.space) = (.milliseconds(5), space)
        return RunCoordinator(
            preset: saved, profiles: [], catalogFolder: catalogs, writer: writer,
            approvals: approval.map { approval in Dictionary(uniqueKeysWithValues: PhotoArea.allCases.map { ($0.name, approval) }) } ?? [:],
            patience: patience, batchSize: 4, cloud: cloud, photos: library,
            save: { [self] in saved = $0 }, hook: hook)
    }

    func run(
        approval: Approval? = nil, acceptingUnclear: Bool = false, checksCompleted: Bool? = nil,
        stallLimit: Duration = RunCoordinator.stallLimit, hook: @escaping @Sendable (RunPoint) throws -> Void = { _ in }
    ) async -> RunReport {
        await coordinator(
            approval: approval, acceptingUnclear: acceptingUnclear, checksCompleted: checksCompleted, stallLimit: stallLimit, hook: hook
        ).run()
    }

    /// Runs the command line tool in small batches and lets it kill itself when it gets to a point for the
    /// given time, such as `published:2`.
    func runUntilKilled(at point: String, _ command: String = "run", _ options: String...) async throws {
        try PresetStore.write(saved, to: presetFile)
        let process = Process(), output = Pipe()
        let products = Bundle(for: BackupFixture.self).bundleURL.deletingLastPathComponent()
        process.executableURL = products.appending(path: "glider-dev")
        process.arguments = [command, "--preset", presetFile.path, "--catalogs", catalogs.path] + options
        process.environment = [
            "GLIDER_STOP": point, "GLIDER_BATCH": "4", "GLIDER_NO_FLUSH": "1", "HOME": root.path,
            "GLIDER_FAKE_CLOUD": root.appending(path: "cloud").path, "GLIDER_FAKE_PHOTOS": photoFile.path,
        ]
        process.standardOutput = output
        process.standardError = output
        let text = Task.detached { String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self) }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            process.terminationHandler = { _ in continuation.resume() }
            do { try process.run() } catch { continuation.resume(throwing: error) }
        }
        let isKilled = process.terminationReason == .uncaughtSignal && process.terminationStatus == SIGKILL
        let last = await text.value.suffix(1_000)
        try #require(isKilled, "\(point) was never reached: \(last)")
        saved = try PresetStore.read(presetFile)
    }

    // MARK: Without the catalog

    let writer = Writer(macID: "mac", macName: "Mac")
    func location() throws -> BackupSetLocation { try BackupSetLocation(saved, catalogFolder: catalogs) }

    func loseCatalog() throws {
        for name in try FileManager.default.contentsOfDirectory(atPath: catalogs.path) where name != "mac-id" {
            // SQLite may remove its own -wal and -shm files in the meantime.
            do { try FileManager.default.removeItem(at: catalogs.appending(path: name)) } catch CocoaError.fileNoSuchFile {}
        }
    }

    @discardableResult
    func importCatalog(replacing: Bool = false) async throws -> ImportReport {
        try await CatalogImport(location(), writer: writer, replacingCatalog: replacing).run()
    }

    // MARK: Cleanup

    /// Makes every run so far look older.
    func age(byDays days: Int) throws {
        let id = try #require(saved.backupSetID).uuidString
        let database = try SQLiteConnection(at: catalogs.appending(path: "\(id).sqlite"))
        let time = Int64(days) * 86_400_000
        try database.run("UPDATE run SET started_at = started_at - ?, finished_at = finished_at - ?", [time, time])
    }

    func cleanup(hook: @escaping @Sendable (RunPoint) throws -> Void = { _ in }) throws -> CleanupService {
        try CleanupService(location(), writer: writer, hook: hook)
    }

    /// Does what the user would do: look at the plan and confirm it.
    @discardableResult
    func cleanUp(_ action: CleanupAction, hook: @escaping @Sendable (RunPoint) throws -> Void = { _ in }) async throws -> CleanupReport {
        let service = try cleanup(hook: hook)
        return try await service.run(service.plan(action))
    }

    /// No offered state and no search result may lead to a file that is not there.
    func requireNothingOfferedIsGone(_ comment: Comment? = nil) async throws {
        let catalog = try catalog(), found = try contents(of: set)
        let runs = try await Dictionary(uniqueKeysWithValues: catalog.runsByFolder().values.map { ($0.id, $0) })
        for entry in try await catalog.copies() { #expect(found[place(of: entry, in: runs)!] != nil, comment) }
        for run in try await catalog.offeredRuns() where run.strategy == .versioned {
            #expect(try await !state(of: run.id).values.contains("lost"), comment)
        }
    }

    var exports: URL { self.set.appending(path: ".glider/catalog") }
    func exportNames() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: exports.path).sorted() }

    // MARK: Checks

    func catalog() throws -> Catalog {
        try Catalog(at: catalogs.appending(path: "\(#require(saved.backupSetID).uuidString).sqlite"))
    }

    /// Contents of files and targets of links below a folder. Folders have an empty value.
    func contents(of folder: URL) throws -> [String: String] {
        var found: [String: String] = [:]
        for name in try FileManager.default.subpathsOfDirectory(atPath: folder.path) {
            let path = folder.appending(path: name).path
            var info = stat()
            lstat(path, &info)
            found[name] = switch info.st_mode & S_IFMT {
            case S_IFDIR: "folder"
            case S_IFLNK: try "link to " + FileManager.default.destinationOfSymbolicLink(atPath: path)
            default: try "file " + String(decoding: Data(contentsOf: URL(filePath: path)), as: UTF8.self)
            }
        }
        return found
    }

    func current() throws -> [String: String] { try contents(of: set.appending(path: "Current/S")) }

    /// The files in `Versions` or `Deleted`, without the name of the run.
    func archived(_ area: String) throws -> [String: String] {
        let found = try contents(of: set.appending(path: area)).filter { $0.value != "folder" }
        return Dictionary(uniqueKeysWithValues: found.map { ($0.key.split(separator: "/").dropFirst(2).joined(separator: "/"), $0.value) })
    }

    private func place(of entry: Catalog.Entry, in runs: [Catalog.Run.ID: Catalog.Run]) -> String? {
        switch entry.location {
        case .current: "Current/S/\(entry.path)"
        case .versions(let run): "Versions/\(runs[run]!.folderName)/S/\(entry.path)"
        case .deleted(let run): "Deleted/\(runs[run]!.folderName)/S/\(entry.path)"
        case .removed: nil
        }
    }

    /// What a finished run contained, read from wherever the catalog says it is now.
    func state(of run: Catalog.Run.ID) async throws -> [String: String] {
        let catalog = try catalog()
        let runs = try await Dictionary(uniqueKeysWithValues: catalog.runsByFolder().values.map { ($0.id, $0) })
        let found = try contents(of: set)
        var state: [String: String] = [:]
        for entry in try await catalog.state(of: run, source: catalog.sources()[0].id) {
            state["\(entry.path)"] = entry.version.kind == .folder ? "folder" : place(of: entry, in: runs).flatMap { found[$0] } ?? "lost"
        }
        return state
    }

    /// The catalog names every file at the destination with its exact contents, and there are no others.
    /// Nothing is left of the run itself.
    func requireConsistency(_ comment: Comment? = nil) async throws {
        let catalog = try catalog(), source = try await catalog.sources()[0].id
        let runs = try await Dictionary(uniqueKeysWithValues: catalog.runsByFolder().values.map { ($0.id, $0) })
        var expected: Set<String> = []
        var paths: Set<RelativePath> = []
        for entry in try await catalog.openEntries(of: source) + catalog.retainedEntries(of: source) { paths.insert(entry.path) }
        let found = try contents(of: set)
        for (name, value) in found where value != "folder" && (name.hasPrefix("Versions/") || name.hasPrefix("Deleted/")) {
            paths.insert(path(name.split(separator: "/").dropFirst(3).joined(separator: "/")))
        }
        for path in paths {
            for entry in try await catalog.history(of: path, source: source) where entry.version.kind != .folder {
                guard let place = place(of: entry, in: runs) else { continue }
                expected.insert(place)
                let value = try #require(found[place], comment)
                if entry.version.kind == .file {
                    #expect(Array(SHA256.hash(data: Data(value.dropFirst(5).utf8))) == entry.version.sha256, comment)
                }
            }
        }
        let files = found.filter { $0.value != "folder" && !$0.key.hasPrefix(".glider/") }
        #expect(Set(files.keys) == expected, comment)
        #expect(try FileManager.default.contentsOfDirectory(atPath: set.appending(path: ".glider/staging").path).isEmpty, comment)
        #expect(try FileManager.default.contentsOfDirectory(atPath: set.appending(path: ".glider/journal").path).isEmpty, comment)
        #expect(!FileManager.default.fileExists(atPath: set.appending(path: ".glider/writer.json").path), comment)
    }
}

func path(_ text: String) -> RelativePath { try! RelativePath(text) }
