import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import GliderEngine

@Suite(.timeLimit(.minutes(2))) struct RunCoordinatorTests {
    // MARK: Helpers

    /// Source, destination and catalogs in a new temporary folder that goes away with the test.
    private final class Workspace: Sendable {
        let root: URL
        var source: URL { root.appending(path: "source") }
        var destination: URL { root.appending(path: "destination") }
        var catalogs: URL { root.appending(path: "catalogs") }

        init() throws {
            setenv("GLIDER_NO_FLUSH", "1", 1)
            root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: "run-\(UUID().uuidString)")
            for folder in [source, destination] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
        }
        deinit {
            // Some tests take permissions away.
            for case let url as URL in FileManager.default.enumerator(at: source, includingPropertiesForKeys: nil) ?? .init() {
                if url.hasDirectoryPath { chmod(url.path, 0o755) }
            }
            try? FileManager.default.removeItem(at: root)
        }

        func write(_ text: String, to name: String, modified: Date? = nil) throws {
            let url = source.appending(path: name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
            if let modified { try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path) }
        }
    }

    /// The preset as it was last saved, like the file of a real one.
    private final class SavedPreset: Sendable {
        private let preset: Mutex<Preset>
        init(_ preset: Preset) { self.preset = Mutex(preset) }
        var value: Preset {
            get { preset.withLock { $0 } }
            set { preset.withLock { $0 = newValue } }
        }
    }

    private let place: Workspace
    private let saved: SavedPreset

    init() throws {
        place = try Workspace()
        saved = SavedPreset(Preset(
            name: "Test",
            sources: [.init(folderName: "S", folder: FolderReference(bookmark: Data(), lastKnownPath: place.source.path))],
            destination: FolderReference(bookmark: Data(), lastKnownPath: place.destination.path), strategy: .versioned))
    }

    private func coordinator(
        retries: Int = 2, hook: @escaping @Sendable (RunPoint) throws -> Void = { _ in }
    ) -> RunCoordinator {
        RunCoordinator(
            preset: saved.value, profiles: [], catalogFolder: place.catalogs, writer: Writer(macID: "mac", macName: "Mac"),
            patience: .init(retries: Array(repeating: .milliseconds(10), count: retries), reconnects: []), batchSize: 256,
            save: { [saved] in saved.value = $0 }, hook: hook)
    }

    private func run(retries: Int = 2, hook: @escaping @Sendable (RunPoint) throws -> Void = { _ in }) async -> RunReport {
        await coordinator(retries: retries, hook: hook).run()
    }

    private func set(at base: URL? = nil) -> URL { (base ?? place.destination).appending(path: "Glider Backups/Test") }

    private func read(_ name: String, at base: URL? = nil) -> String? {
        (try? Data(contentsOf: set(at: base).appending(path: "Current/S/\(name)"))).map { String(decoding: $0, as: UTF8.self) }
    }

    /// Path, kind, size and time of everything below a folder, byte for byte.
    private func snapshot(_ folder: URL) throws -> [RelativePath: [Int64]] {
        var found: [RelativePath: [Int64]] = [:]
        func visit(_ path: String, _ relative: RelativePath?) throws {
            guard let listing = opendir(path) else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            defer { closedir(listing) }
            while let entry = readdir(listing) {
                let name = withUnsafeBytes(of: entry.pointee.d_name) { Array($0.prefix(Int(entry.pointee.d_namlen))) }
                if name == Array(".".utf8) || name == Array("..".utf8) { continue }
                let item = try relative.map { try $0.appending(name) } ?? RelativePath(validating: name)
                let full = path + "/" + String(decoding: name, as: UTF8.self)
                var info = stat()
                lstat(full, &info)
                let facts = FileFacts(info, kind: .file)
                found[item] = [Int64(info.st_mode & S_IFMT), info.st_mode & S_IFMT == S_IFDIR ? 0 : facts.size, facts.modifiedNanoseconds]
                if info.st_mode & S_IFMT == S_IFDIR { try visit(full, item) }
            }
        }
        try visit(folder.path, nil)
        return found
    }

    private func currentFiles(at base: URL? = nil) throws -> Set<RelativePath> {
        Set(try snapshot(set(at: base).appending(path: "Current/S")).keys)
    }

    private func catalog() throws -> Catalog {
        try Catalog(at: place.catalogs.appending(path: "\(#require(saved.value.backupSetID).uuidString).sqlite"))
    }

    private func entries() async throws -> [Catalog.Entry] {
        let catalog = try catalog()
        return try await catalog.openEntries(of: catalog.sources()[0].id)
    }

    /// Every file the catalog names is there with exactly the recorded contents, and nothing else is.
    private func requireConsistency(at base: URL? = nil) async throws {
        let entries = try await entries()
        #expect(try Set(entries.map(\.path)) == currentFiles(at: base))
        for entry in entries where entry.version.kind == .file {
            let data = try Data(contentsOf: set(at: base).appending(path: "Current/S/\(entry.path)"))
            #expect(Array(SHA256.hash(data: data)) == entry.version.sha256, "\(entry.path)")
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: set(at: base).appending(path: ".glider/staging").path).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: set(at: base).appending(path: ".glider/writer.json").path))
    }

    private func reasons(_ report: RunReport) -> [String: RunReport.Reason] {
        Dictionary(uniqueKeysWithValues: report.omissions.map { ($0.item.fullPath.description, $0.reason) })
    }

    private func path(_ text: String) -> RelativePath { try! RelativePath(text) }

    // MARK: First and second run

    @Test func firstRunCopiesEverythingAndTheSecondNothing() async throws {
        let names = ["top.txt", "a/b/c/deep.txt", "cafe\u{301}.txt", " spaces and\nnewline ", "-dash", "emoji 🗂.txt", "a/.hidden"]
        for name in names { try place.write("contents of \(name)", to: name) }
        try place.write("", to: "zero")
        try FileManager.default.createDirectory(at: place.source.appending(path: "empty/inside"), withIntermediateDirectories: true)
        symlink("top.txt", place.source.appending(path: "link").path)
        symlink("/nowhere/at all", place.source.appending(path: "a/broken").path)

        let first = await run()
        #expect(first.status == .complete)
        #expect(first.failure == nil)
        #expect(first.omissions.isEmpty)
        #expect(first.copied == first.planned.new)
        #expect(first.copied.files == names.count + 3)
        for name in names { #expect(read(name) == "contents of \(name)") }
        #expect(read("zero") == "")
        let link = set().appending(path: "Current/S/a/broken").path
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link) == "/nowhere/at all")
        #expect(try currentFiles() == Set(snapshot(place.source).keys))
        try await requireConsistency()
        #expect(saved.value.destinationSubfolder == "Glider Backups/Test")
        #expect(try saved.value.destinationVolume == VolumeIdentity(of: place.destination))

        let before = try snapshot(set().appending(path: "Current"))
        let second = await run()
        #expect(second.status == .complete)
        #expect(second.copied == ChangePlan.Total())
        #expect(second.catalogUpdates == 0)
        #expect(second.planned.unchanged == first.copied)
        #expect(try snapshot(set().appending(path: "Current")) == before)
        #expect(try await catalog().finishedRuns().map(\.id) == [second.run, first.run])
    }

    @Test func anEmptySourceGivesACompleteRun() async throws {
        let report = await run()
        #expect(report.status == .complete)
        #expect(report.copied.count == 0)
    }

    @Test func newItemsAreAddedToAnExistingBackup() async throws {
        try place.write("1", to: "a/one")
        _ = await run()
        try place.write("2", to: "a/two")
        try place.write("3", to: "b/three")
        let report = await run()
        #expect(report.status == .complete)
        #expect(report.copied == ChangePlan.Total(files: 2, folders: 1, bytes: 2))
        // The time of the folder changed. That is a new entry, but nothing to do at the destination.
        #expect(report.catalogUpdates == 1)
        try await requireConsistency()
        #expect(await run().catalogUpdates == 0)
    }

    @Test func largeFilesUseTheirOwnWorkers() async throws {
        let size = CopyPhase.largeFileSize + 1
        let file = open(place.source.appending(path: "large").path, O_CREAT | O_WRONLY, 0o644)
        ftruncate(file, size)
        close(file)
        try place.write("small", to: "small")
        let threads = Mutex<Set<String>>([])
        let report = await run { point in
            if case .reading = point { _ = threads.withLock { $0.insert(Thread.current.name ?? "") } }
        }
        #expect(report.status == .complete)
        #expect(report.copied.bytes == size + 5)
        #expect(threads.withLock { $0 } == ["Glider copy", "Glider copy large"])
    }

    @Test func eightSmallFilesAreCopiedAtOnceEachInItsOwnFolder() async throws {
        for index in 0..<8 { try place.write("\(index)", to: "file \(index)") }
        let arrived = Mutex<Set<RelativePath>>([]), folders = Mutex<Set<String>>([])
        let staging = set().appending(path: ".glider/staging")
        let report = await run { point in
            guard case .reading(let path) = point else { return }
            _ = arrived.withLock { $0.insert(path) }
            for _ in 0..<2_000 where arrived.withLock({ $0.count }) < 8 { usleep(5_000) }
            let found = FileManager.default.enumerator(atPath: staging.path)?.compactMap { $0 as? String } ?? []
            folders.withLock { $0.formUnion(found.map { $0.split(separator: "/") }.filter { $0.count == 3 }.map { String($0[1]) }) }
        }
        #expect(report.status == .complete)
        #expect(folders.withLock { $0 } == Set((1...8).map { "small-\($0)" }))
        try await requireConsistency()
    }

    @Test func aBookmarkFindsAMovedSource() async throws {
        try place.write("1", to: "one")
        saved.value.sources[0].folder?.bookmark = try place.source.bookmarkData()
        #expect(await run().copied.files == 1)
        let moved = place.root.appending(path: "moved")
        try FileManager.default.moveItem(at: place.source, to: moved)
        let report = await run()
        #expect(report.status == .complete)
        #expect(report.planned.unchanged.files == 1)
        #expect(report.copied.count == 0)
        try FileManager.default.moveItem(at: moved, to: place.source)
    }

    // MARK: Progress

    @Test func progressEndsWithTheTotalsAndNeverWaitsForItsReader() async throws {
        for index in 0..<50 { try place.write(String(repeating: "x", count: 1000), to: "file \(index)") }
        try place.write("no", to: "unreadable")
        chmod(place.source.appending(path: "unreadable").path, 0)
        let coordinator = coordinator()
        let report = await coordinator.run()
        #expect(report.status == .omissions)
        var values: [RunProgress] = []
        for await value in coordinator.progress { values.append(value) }
        let last = try #require(values.last)
        #expect(values.count == 1)
        #expect(last.phase == .finishing)
        #expect(last.itemsFound == 52)
        #expect(last.filesDone == 51 && last.filesTotal == 51)
        #expect(last.bytesDone == 50_002 && last.bytesTotal == 50_002)
        #expect(last.errors == 1)
        #expect(report.times[.scanning]! > .zero && report.times[.copying]! > .zero)
        #expect(report.times[.recovering] == nil)
    }

    @Test func foldersCountBeforeFiles() async throws {
        for index in 0..<20 { try place.write("x", to: "folder \(index)/inside/file") }
        func finish() async throws -> (last: RunProgress, phases: [RunProgress.Phase]) {
            let coordinator = coordinator()
            #expect(await coordinator.run().status == .complete)
            let phases = coordinator.takeActivity().compactMap { if case .phase(let phase) = $0.step { phase } else { nil } }
            return try (#require(await coordinator.progress.first { _ in true }), phases)
        }
        let first = try await finish()
        #expect(first.last.foldersDone == 40 && first.last.foldersTotal == 40 && first.last.filesDone == 20)
        #expect(first.phases == [.preparing, .scanning, .creatingFolders, .copying, .finishing])
        // Without new folders, there is nothing to show.
        try place.write("y", to: "folder 0/new")
        #expect(try await finish().phases == [.preparing, .scanning, .copying, .finishing])
    }

    // MARK: Changes while copying

    /// Runs a closure only the first time it is called.
    private final class Once: Sendable {
        private let isUsed = Atomic(false)
        func callAsFunction(_ body: () throws -> Void) rethrows {
            if !isUsed.exchange(true, ordering: .relaxed) { try body() }
        }
    }

    @Test func aFileThatChangesOnceIsCopiedAgain() async throws {
        try place.write("before", to: "busy")
        try place.write("calm", to: "calm")
        let once = Once(), busy = path("S/busy")
        let report = await run { [place] point in
            if point == .reading(busy) { try once { try place.write("after it changed", to: "busy") } }
        }
        #expect(report.status == .complete)
        #expect(read("busy") == "after it changed")
        #expect(report.copied == ChangePlan.Total(files: 2, folders: 0, bytes: 20))
        try await requireConsistency()
    }

    @Test func aFileThatKeepsChangingIsOmitted() async throws {
        try place.write("x", to: "busy")
        try place.write("calm", to: "calm")
        let busy = path("S/busy"), attempts = Atomic(0)
        let report = await run(retries: 2) { [place] point in
            guard point == .reading(busy) else { return }
            let count = attempts.add(1, ordering: .relaxed).newValue
            try place.write(String(repeating: "x", count: count + 1), to: "busy")
        }
        #expect(report.status == .omissions)
        #expect(reasons(report) == ["S/busy": .changedWhileCopying])
        #expect((3...6).contains(attempts.load(ordering: .relaxed)))
        #expect(read("busy") == nil)
        #expect(read("calm") == "calm")
        #expect(try await catalog().omissions(in: #require(report.run)).map(\.reason) == ["changedWhileCopying"])
        try await requireConsistency()
        #expect(await run().status == .complete)
    }

    @Test func aPackageThatChangesOnceIsCopiedAsAWhole() async throws {
        for name in ["a", "b", "sub/c"] { try place.write("old", to: "docs/Note.rtfd/\(name)") }
        let once = Once()
        let report = await run { [place] point in
            guard case .reading = point else { return }
            try once {
                for name in ["a", "b", "sub/c", "sub/new"] { try place.write("newer", to: "docs/Note.rtfd/\(name)") }
            }
        }
        #expect(report.status == .complete)
        for name in ["a", "b", "sub/c", "sub/new"] { #expect(read("docs/Note.rtfd/\(name)") == "newer") }
        try await requireConsistency()
        let second = await run()
        #expect(second.status == .complete)
        #expect(second.copied.count == 0)
    }

    /// The first file has long been copied when it changes, so only the second look notices.
    @Test func aPackageThatKeepsChangingIsOmittedAsAWhole() async throws {
        for index in 0..<20 { try place.write("\(index)", to: "Note.rtfd/\(index)") }
        try place.write("calm", to: "calm")
        let count = Atomic(0)
        let report = await run(retries: 1) { [place] point in
            guard case .reading(let path) = point, path != (try RelativePath("S/calm")) else { return }
            let next = count.add(1, ordering: .relaxed).newValue
            try place.write(String(repeating: "x", count: next), to: "Note.rtfd/0")
        }
        #expect(report.status == .omissions)
        #expect(reasons(report) == ["S/Note.rtfd": .changedWhileCopying])
        #expect(try currentFiles() == [path("calm")])
        try await requireConsistency()
    }

    @Test func aRetriedPackageCopiesOnlyWhatChanged() async throws {
        for index in 0..<10 { try place.write("\(index)", to: "Note.rtfd/\(index)") }
        let reads = Mutex<[RelativePath: Int]>([:]), last = path("S/Note.rtfd/9"), once = Once()
        let report = await run { [place] point in
            guard case .reading(let path) = point else { return }
            reads.withLock { $0[path, default: 0] += 1 }
            if path == last { try once { try place.write("changed", to: "Note.rtfd/9") } }
        }
        #expect(report.status == .complete)
        #expect(read("Note.rtfd/9") == "changed")
        // Two calls for each attempt: one for the contents, one for the end of the file.
        #expect(reads.withLock { $0[path("S/Note.rtfd/0")] } == 2)
    }

    @Test func aPackageWithChangedContentsIsReplacedAsAWhole() async throws {
        try place.write("1", to: "Note.rtfd/a")
        _ = await run()
        try place.write("22", to: "Note.rtfd/a")
        try place.write("3", to: "Note.rtfd/b")
        let report = await run()
        #expect(report.status == .complete)
        #expect(report.copied.files == 2 && report.replaced.files == 1)
        #expect(read("Note.rtfd/a") == "22")
        try await requireConsistency()
    }

    @Test func aPackageCanBeTheSourceItself() async throws {
        let library = place.root.appending(path: "Library.photoslibrary")
        try FileManager.default.moveItem(at: place.source, to: library)
        defer { try? FileManager.default.moveItem(at: library, to: place.source) }
        try Data("1".utf8).write(to: library.appending(path: "photo"))
        saved.value.sources[0].folder?.lastKnownPath = library.path
        #expect(await run().status == .complete)
        #expect(read("photo") == "1")
    }

    @Test func packagesAreRecognizedByTheirType() throws {
        let source = ScanSource(name: path("S"), url: place.source)
        let rules = RuleMatcher(rules: [Rule(kind: .folderName("Out.app"))], exceptions: [path("S/Out.app/keep")])
        var finder = PackageFinder(source: source, matcher: rules)
        #expect(finder.package(around: path("x/A.app/Contents/B.bundle/c"), isFolder: false) == path("S/x/A.app"))
        #expect(finder.package(around: path("A.app"), isFolder: true) == path("S/A.app"))
        #expect(finder.package(around: path("A.app"), isFolder: false) == nil)
        #expect(finder.package(around: path("folder.unknown/x"), isFolder: false) == nil)
        #expect(finder.package(around: path("v1.2/x"), isFolder: false) == nil)
        #expect(finder.package(around: path("Out.app/keep"), isFolder: false) == nil)
    }

    // MARK: Omissions

    @Test func anUnreadableFileIsAnOmission() async throws {
        try place.write("secret", to: "a/locked")
        try place.write("open", to: "a/open")
        let locked = place.source.appending(path: "a/locked").path
        chmod(locked, 0)
        let report = await run()
        #expect(report.status == .omissions)
        #expect(reasons(report) == ["S/a/locked": .unreadable(errno: EACCES)])
        #expect(read("a/open") == "open")
        try await requireConsistency()
        #expect(try await catalog().finishedRuns().map(\.status) == [.omissions])

        chmod(locked, 0o600)
        let second = await run()
        #expect(second.status == .complete)
        #expect(second.copied.files == 1)
    }

    @Test func anIncompleteScanFailsTheRunButKeepsNewFiles() async throws {
        try place.write("1", to: "closed/file")
        try place.write("2", to: "open")
        chmod(place.source.appending(path: "closed").path, 0)
        let report = await run()
        #expect(report.status == .failed)
        #expect(report.failure as? RunFailure == .incompleteScan)
        #expect(reasons(report) == ["S/closed": .unreadable(errno: EACCES)])
        #expect(read("open") == "2")
        try await requireConsistency()
        #expect(try await catalog().finishedRuns().isEmpty)
    }

    @Test func aMissingSourceFailsTheRunAndCanAppearLater() async throws {
        let hidden = place.root.appending(path: "hidden")
        try FileManager.default.moveItem(at: place.source, to: hidden)
        let report = await run()
        #expect(report.status == .failed)
        #expect(reasons(report) == ["S": .unreadable(errno: ENOENT)])
        try FileManager.default.moveItem(at: hidden, to: place.source)
        try place.write("1", to: "one")
        #expect(await run().status == .complete)
        #expect(await run().deletionBlocks.isEmpty)
    }

    @Test func filesOnlyInICloudAreWorkOfTheirOwn() {
        var planner = ChangePlanner(
            sources: [KnownSource(name: path("S"))], matcher: RuleMatcher(rules: [], exceptions: []), cloudMode: .saveSpace)
        func facts(_ kind: FileKind, offloaded: Bool = false) -> FileFacts {
            FileFacts(
                kind: kind, size: 1, modifiedNanoseconds: 1, statusChangedNanoseconds: 1, inode: 1, mode: 0o644, isOffloaded: offloaded)
        }
        planner.add(.entry(.init(path: path("S"), facts: facts(.folder))))
        planner.add(.entry(.init(path: path("S/online"), facts: facts(.file, offloaded: true))))
        planner.add(.entry(.init(path: path("S/local"), facts: facts(.file))))
        planner.add(.finished(isComplete: true))
        let list = Worklist(planner.finish().sources[0])
        #expect(list.files.map(\.path) == [path("local")])
        #expect(list.downloads.map(\.path) == [path("online")])
        #expect(list.omissions.isEmpty)
    }

    @Test func aStrangersFileInCurrentIsLeftAlone() async throws {
        try place.write("1", to: "one")
        _ = await run()
        let stranger = set().appending(path: "Current/S/two")
        try Data("theirs".utf8).write(to: stranger)
        try place.write("mine", to: "two")
        let report = await run()
        #expect(reasons(report) == ["S/two": .nameTaken(by: "two")])
        #expect(try Data(contentsOf: stranger) == Data("theirs".utf8))
    }

    // MARK: Verifying at the source

    @Test func newPermissionsUpdateTheCatalogWithoutANewVersion() async throws {
        try place.write("text", to: "file")
        try FileManager.default.createDirectory(at: place.source.appending(path: "folder"), withIntermediateDirectories: true)
        let first = await run()
        chmod(place.source.appending(path: "file").path, 0o600)
        chmod(place.source.appending(path: "folder").path, 0o700)
        let before = try snapshot(set().appending(path: "Current"))
        let report = await run()
        #expect(report.status == .complete)
        #expect(report.copied.count == 0)
        #expect(report.catalogUpdates == 2)
        #expect(try snapshot(set().appending(path: "Current")) == before)
        let entries = try await entries()
        #expect(entries.allSatisfy { $0.firstRun == first.run })
        #expect(Set(entries.map { $0.version.mode & 0o777 }) == [0o600, 0o700])
        #expect(await run().catalogUpdates == 0)
    }

    @Test func contentsDecideWhenOnlyTheStatusChanged() async throws {
        let time = Date(timeIntervalSince1970: 1_700_000_000)
        try place.write("same", to: "same", modified: time)
        try place.write("AAAA", to: "sneaky", modified: time)
        _ = await run()
        try place.write("same", to: "same", modified: time)
        try place.write("BBBB", to: "sneaky", modified: time)
        let report = await run()
        #expect(report.planned.toVerify.files == 2)
        #expect(report.copied.files == 1 && report.replaced.files == 1 && report.catalogUpdates == 1)
        #expect(read("sneaky") == "BBBB")
        #expect(await run().planned.toVerify.files == 0)
    }

    // MARK: Interruptions

    @Test func aTimeShiftedByICloudIsNoChange() async throws {
        let names = ["file", "Note.rtfd/a"], time = 1_700_000_000, part = 123_456_700
        func setTime(_ name: String, _ shift: Int) {
            let time = timespec(tv_sec: time, tv_nsec: part + shift)
            utimensat(AT_FDCWD, place.source.appending(path: name).path, [time, time], 0)
        }
        for name in names {
            try place.write("text", to: name)
            setTime(name, 0)
        }
        #expect(await run().status == .complete)
        for shift in [80, -57] {
            for name in names { setTime(name, shift) }
            let report = await run()
            #expect(report.status == .complete)
            #expect(report.copied.count == 0 && report.catalogUpdates == 2)
            #expect(await run().catalogUpdates == 0)
        }
        for name in names { setTime(name, 1_000) }
        #expect(await run().planned.changed.files == 2)
    }

    @Test func aCanceledRunIsContinuedWithoutDuplicateWork() async throws {
        for index in 0..<60 { try place.write("contents \(index)", to: "folder \(index % 3)/file \(index)") }
        let task = Mutex<Task<RunReport, Never>?>(nil), published = Atomic(0)
        let canceling = coordinator { point in
            guard case .staged = point, published.add(1, ordering: .relaxed).newValue == 10 else { return }
            while true {
                if let running = task.withLock({ $0 }) { return running.cancel() }
                usleep(1000)
            }
        }
        task.withLock { $0 = Task { await canceling.run() } }
        let first = await task.withLock { $0 }!.value
        #expect(first.status == .canceled)
        #expect(first.failure == nil)
        #expect((10..<60).contains(first.copied.files))
        try await requireConsistency()
        #expect(try await catalog().finishedRuns().isEmpty)

        let before = try snapshot(set().appending(path: "Current"))
        let second = await run()
        #expect(second.status == .complete)
        #expect(first.copied.files + second.copied.files == 60)
        #expect(first.copied.bytes + second.copied.bytes == second.planned.unchanged.bytes + second.planned.new.bytes)
        let after = try snapshot(set().appending(path: "Current"))
        #expect(before.allSatisfy { after[$0.key] == $0.value || $0.value[0] == Int64(S_IFDIR) })
        try await requireConsistency()
    }

    @Test func aRunCanceledBeforeItStartsLeavesNothing() async throws {
        let coordinator = coordinator()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await coordinator.run()
        }
        let report = await task.value
        #expect(report.status == .canceled)
        #expect(report.run == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: place.destination.path).isEmpty)
    }

    @Test func aVanishedDestinationFailsTheRunAndTheNextOneContinues() async throws {
        let image = try DiskImage(in: place.root)
        saved.value.destination.lastKnownPath = image.mount.path
        for index in 0..<40 { try place.write("contents \(index)", to: "folder/file \(index)") }
        let published = Atomic(0)
        let first = await run { point in
            if case .published = point, published.add(1, ordering: .relaxed).newValue == 15 { try image.detach() }
        }
        #expect(first.status == .failed)
        #expect(first.failure as? DestinationError == .connectionLost)
        #expect(first.copied.count == 0)
        // Some files were moved without the catalog knowing, so the run waits for its recovery.
        #expect(try await catalog().latestRun()?.status == .running)
        #expect(try FileManager.default.contentsOfDirectory(atPath: image.mount.path).isEmpty)

        // While it is gone, nothing may appear in its place.
        let absent = await run()
        #expect(absent.status == .failed)
        guard case .wrongVolume? = absent.failure as? DestinationError else { Issue.record("\(absent)"); return }
        #expect(absent.run == nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: image.mount.path).isEmpty)

        try image.attach()
        let last = await run()
        #expect(last.status == .complete)
        #expect(last.recovered == first.run)
        #expect(last.omissions.isEmpty)
        #expect(try await entries().count == 41)
        try await requireConsistency(at: image.mount)
        for index in 0..<40 { #expect(read("folder/file \(index)", at: image.mount) == "contents \(index)") }
        #expect(await run().planned.unchanged.count == 41)
    }

    @Test func aFullDestinationIsNoticedBeforeCopying() async throws {
        let image = try DiskImage(in: place.root)
        saved.value.destination.lastKnownPath = image.mount.path
        let file = open(place.source.appending(path: "large").path, O_CREAT | O_WRONLY, 0o644)
        ftruncate(file, 100_000_000)
        close(file)
        let report = await run()
        #expect(report.status == .failed)
        guard case .notEnoughSpace(needed: 100_000_000, _)? = report.failure as? RunFailure else { Issue.record("\(report)"); return }
        #expect(try await entries().isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: set(at: image.mount).appending(path: "Current").path).isEmpty)
    }

    @Test func lostPermissionsAreReportedOnceAndNamesStayInTheCatalog() async throws {
        let image = try DiskImage(in: place.root, fileSystem: "ExFAT")
        saved.value.destination.lastKnownPath = image.mount.path
        let names = ["one", "two", "e\u{301}", "\u{E8}"]
        for name in names { try place.write("text", to: name) }
        let report = await run()
        #expect(report.status == .complete)
        #expect(report.losesPermissions)
        #expect(report.metadataLosses.isEmpty)
        #expect(try await Set(entries().map(\.path)) == Set(snapshot(place.source).keys))
        #expect(await run().planned.unchanged.files == names.count)
    }

    @Test func whatTheBackupDoesNotKeepIsReported() async throws {
        for name in ["file", "folder/inside", "Text.rtfd/TXT.rtf"] { try place.write("text", to: name) }
        symlink("/nowhere", place.source.appending(path: "link").path)
        #expect(setxattr(place.source.appending(path: "folder").path, "org.glider.test", "v", 1, 0, 0) == 0)
        #expect(setxattr(place.source.appending(path: "link").path, "org.glider.test", "v", 1, 0, XATTR_NOFOLLOW) == 0)
        // What macOS puts on the folders of every new user.
        let list = try #require(acl_from_text("!#acl 1\ngroup:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:deny:delete\n"))
        defer { acl_free(UnsafeMutableRawPointer(list)) }
        for name in ["file", "folder", "Text.rtfd"] {
            #expect(acl_set_file(place.source.appending(path: name).path, ACL_TYPE_EXTENDED, list) == 0)
        }
        let report = await run()
        #expect(report.status == .complete)
        #expect(Set(report.metadataLosses.keys) == [.accessControlList, .extendedAttribute("org.glider.test")])
        func paths(_ loss: MetadataLoss) -> Set<String> { Set(report.metadataLosses[loss]?.examples.map { "\($0.fullPath)" } ?? []) }
        #expect(paths(.accessControlList) == ["S/file", "S/folder", "S/Text.rtfd"])
        #expect(paths(.extendedAttribute("org.glider.test")) == ["S/folder", "S/link"])
        #expect(await run().metadataLosses.isEmpty)
    }

    /// Like new permissions, so earlier states show it, too.
    @Test func aNewCreationDateMakesNoNewVersion() async throws {
        try place.write("text", to: "file")
        _ = await run()
        let url = place.source.appending(path: "file")
        try FileManager.default.setAttributes([.creationDate: Date(timeIntervalSince1970: 1_000_000_000)], ofItemAtPath: url.path)
        #expect(chflags(url.path, UInt32(UF_HIDDEN)) == 0)
        let report = await run()
        #expect(report.catalogUpdates == 1 && report.copied.files == 0)
        let entry = try #require(try await entries().first { $0.path == path("file") })
        #expect(entry.version.createdNanoseconds == 1_000_000_000_000_000_000 && entry.version.finderFlags == .hidden)
    }

    /// No local volume refuses these names, so only the step from the error to the report is checked here.
    @Test func namesTheDestinationCannotKeepAreOmissions() {
        let place = DestinationPlace.current(path("S/CON"))
        #expect(RunReport.Reason(DestinationError.nameTooLong(place))?.code == "nameTooLong")
        #expect(RunReport.Reason(DestinationError.nameReserved(place))?.code == "nameReserved")
    }

    @Test func aLostCatalogIsNotReplacedByAnEmptyOne() async throws {
        try place.write("1", to: "one")
        _ = await run()
        try FileManager.default.removeItem(at: place.catalogs)
        let report = await run()
        #expect(report.failure as? RunFailure == .missingCatalog)
        #expect(!FileManager.default.fileExists(atPath: place.catalogs.path))
        await #expect(throws: RunFailure.missingCatalog) { try await coordinator().preview() }
    }

    @Test func overlapsAreRefused() async throws {
        saved.value.destination.lastKnownPath = place.source.path
        let error = DestinationError.overlapsSource(URL(filePath: place.source.path, directoryHint: .isDirectory))
        #expect(await run().failure as? DestinationError == error)
        await #expect(throws: error) { try await coordinator().preview() }
        #expect(try snapshot(place.source).isEmpty)
    }

    // MARK: Dry run

    @Test func aPreviewTellsHowFarItIs() async throws {
        for number in 0..<4 { try place.write("x", to: "a/\(number)") }
        func progress() async throws -> RunProgress? {
            let coordinator = coordinator(), values = Task { await coordinator.progress.reduce(into: nil) { $0 = $1 } as RunProgress? }
            _ = try await coordinator.preview()
            return await values.value
        }
        let first = try #require(await progress())
        #expect(first.phase == .scanning && first.itemsFound == 6 && first.scannedItem == nil)
        #expect(first.scanned == nil)

        _ = await run()
        // Of the folder and its four files, one is gone. New items do not count.
        try FileManager.default.removeItem(at: place.source.appending(path: "a/0"))
        for number in 0..<9 { try place.write("x", to: "b/\(number)") }
        let second = try #require(await progress())
        #expect(second.itemsKnown == 5 && second.itemsSeenAgain == 4 && second.scanned == 0.8)
    }

    @Test func previewWritesNothing() async throws {
        try place.write("12345", to: "a/file")
        let untouched = try snapshot(place.root)
        let first = try await coordinator().preview()
        #expect(first.isComplete)
        #expect(first.summary.new == ChangePlan.Total(files: 1, folders: 1, bytes: 5))
        #expect(try snapshot(place.root) == untouched)
        #expect(saved.value.backupSetID == nil)

        _ = await run()
        try place.write("123", to: "b")
        let before = try snapshot(place.root)
        let second = try await coordinator().preview()
        #expect(second.summary.new.bytes == 3)
        #expect(second.summary.unchanged.files == 1)
        // Even readers of the catalog take a lock, which SQLite keeps in the file that ends with "-shm".
        let after = try snapshot(place.root)
        #expect(Set(after.keys) == Set(before.keys))
        for (item, facts) in before where !item.description.hasSuffix("-shm") { #expect(after[item] == facts, "\(item)") }
    }
}
