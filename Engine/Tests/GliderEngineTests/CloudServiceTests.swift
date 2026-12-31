import Foundation
import Synchronization
import Testing
@testable import GliderEngine

/// OneDrive, played by the same fake cloud as iCloud. It behaves as `docs/decisions/0008-onedrive.md` has measured.
@Suite(.timeLimit(.minutes(2))) struct CloudServiceTests {
    private static let oneDrive = "Library/CloudStorage/OneDrive-Personal"

    // MARK: Which one it is

    @Test(arguments: [
        ("/Users/a/Library/CloudStorage/OneDrive-Personal", "OneDrive"), ("/Users/a/Library/CloudStorage/OneDrive-A&B/Sub/file", "OneDrive"),
        ("/Users/a/Library/CloudStorage/OneDrive-SharedLibraries-A", "OneDrive"), ("/Users/a/Library/CloudStorage/Dropbox/x", "Dropbox"),
        ("/Users/a/Library/Mobile Documents/com~apple~CloudDocs/OneDrive-Old", "iCloud"), ("/Users/a/Library/CloudStorage", "iCloud"),
        ("/Users/a/Documents", "iCloud"),
    ])
    func thePlaceTellsTheService(_ path: String, _ name: String) { #expect(CloudService(path: path).name == name) }

    @Test func aPresetKnowsTheServiceOfEachFile() {
        func preset(_ sources: [(String, String)]) -> Preset {
            Preset(name: "Test", sources: sources.map { .init(folderName: $0.0, folder: .init(bookmark: Data(), lastKnownPath: $0.1)) },
                   destination: .init(bookmark: Data(), lastKnownPath: "/x"), strategy: .mirror)
        }
        let mixed = preset([("Work", "/Users/a/Library/CloudStorage/OneDrive-A"), ("More", "/Users/a/Library/CloudStorage/OneDrive-B/Sub"), ("Desktop", "/Users/a/Desktop")])
        #expect(mixed.cloudServices == [.oneDrive, .iCloud])
        #expect(mixed.cloudService(of: path("Work")) == .oneDrive && mixed.cloudService(of: path("More/a/b")) == .oneDrive)
        #expect(mixed.cloudService(of: path("Desktop/a")) == .iCloud && mixed.cloudService(of: path("Gone/a")) == .iCloud)
        #expect(preset([]).cloudServices == [.iCloud])
        // A source can contain the folders of a service.
        let home = preset([("Home", "/Users/a")])
        #expect(home.cloudService(of: path("Home/Library/CloudStorage/OneDrive-A/file")) == .oneDrive)
    }

    @Test func eachAccountIsAFolderToAdd() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: "storage-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = root.appending(path: "Library/CloudStorage")
        #expect(CloudFolder.oneDrives(in: storage).isEmpty)
        for name in ["OneDrive-Work", "OneDrive-Personal", "Dropbox"] {
            try FileManager.default.createDirectory(at: storage.appending(path: name), withIntermediateDirectories: true)
        }
        try Data().write(to: storage.appending(path: "OneDrive-file"))
        let found = CloudFolder.oneDrives(in: storage)
        #expect(found.map(\.displayName) == ["OneDrive-Personal", "OneDrive-Work"])
        #expect(found.allSatisfy { $0.checked().problem == nil && !$0.isDrive })
        var preset = Preset(name: "Test", sources: [], destination: .init(bookmark: Data(), lastKnownPath: "/x"), strategy: .mirror)
        for _ in 1...2 { try preset.addSources(for: found) }
        #expect(preset.sources.map(\.folderName) == ["OneDrive-Personal", "OneDrive-Work"])
        #expect(preset.cloudServices == [.oneDrive])

        chmod(found[0].url.path, 0)
        defer { chmod(found[0].url.path, 0o755) }
        #expect(found[0].checked().problem == EACCES)
    }

    // MARK: Releases while the app of the service is closed

    /// All files are only online, and nothing can be released.
    private func start(_ folder: String = oneDrive, files: Int = 3) throws -> BackupFixture {
        let backup = try BackupFixture(.mirror, folder: folder), names = (0..<files).map { "\($0)" }
        for name in names {
            try backup.write("contents of \(name)", to: name)
            try backup.offload(name)
        }
        backup.cloud.change { $0.refusing = Set(names) }
        return backup
    }

    private let refused = RunReport.KeptReason.refused("NSCocoaErrorDomain 512, NSFileProviderErrorDomain -2008")

    @Test func whatWasRefusedIsReleasedAtTheEndOfTheRun() async throws {
        let backup = try start(), attempts = Mutex<[RelativePath: Int]>([:])
        let report = await backup.run { point in
            guard case .releasing(let path) = point else { return }
            // Four attempts right after the backup, and the fifth one is the second chance.
            let count = attempts.withLock { $0[path, default: 0] += 1; return $0[path]! }
            if count == 5 { backup.cloud.change { $0.refusing = [] } }
        }
        #expect(report.status == .complete && report.released.files == 3 && report.keptDownloads.isEmpty, "\(report.keptDownloads)")
        for name in ["0", "1", "2"] { #expect(try backup.isOffloaded(name)) }
        #expect(attempts.withLock { $0.values.sorted() } == [5, 5, 5])
        try await backup.requireConsistency()
        #expect(await backup.run().copied.count == 0)
    }

    @Test func theNextRunReleasesWhatWasRefusedUntilTheEnd() async throws {
        let backup = try start(), attempts = Mutex<[RelativePath: Int]>([:])
        let report = await backup.run { if case .releasing(let path) = $0 { attempts.withLock { $0[path, default: 0] += 1 } } }
        #expect(report.status == .complete && report.released.files == 0)
        #expect(report.keptDownloads.count == 3 && report.keptDownloads.values.allSatisfy { $0 == refused })
        // Only the first one finds out whether it works again.
        #expect(attempts.withLock { $0.values.sorted() } == [5, 5, 8])

        backup.cloud.change { $0.refusing = [] }
        let next = await backup.run()
        #expect(next.status == .complete && next.released.files == 3 && next.downloaded.files == 0, "\(next.keptDownloads)")
        for name in ["0", "1", "2"] { #expect(try backup.isOffloaded(name)) }
    }

    @Test func aPackageThatWasRefusedIsReleasedByTheNextRun() async throws {
        let backup = try BackupFixture(.versioned, folder: Self.oneDrive)
        for name in ["Note.rtfd/1", "Note.rtfd/sub/2"] { try backup.write("text of \(name)", to: name) }
        try backup.offload("Note.rtfd")
        backup.cloud.change { $0.refusing = ["Note.rtfd"] }
        #expect(await backup.run().keptDownloads.map(\.value) == [refused])
        backup.cloud.change { $0.refusing = [] }
        #expect(await backup.run().status == .complete)
        #expect(try backup.isOffloaded("Note.rtfd"))
        try await backup.requireConsistency()
    }

    /// iCloud needs no app, so a refusal is final there.
    @Test func whatICloudRefusesStays() async throws {
        let backup = try start("source"), attempts = Mutex(0)
        let report = await backup.run { if case .releasing = $0 { attempts.withLock { $0 += 1 } } }
        #expect(report.keptDownloads.count == 3 && attempts.withLock(\.self) == 12)
        backup.cloud.change { $0.refusing = [] }
        #expect(await backup.run().released.files == 0)
    }

    @Test func aStopBeforeTheSecondChanceLeavesItToTheNextRun() async throws {
        let backup = try start(), attempts = Mutex<[RelativePath: Int]>([:])
        let report = await backup.run { point in
            guard case .releasing(let path) = point else { return }
            if attempts.withLock({ $0[path, default: 0] += 1; return $0[path]! }) == 5 { throw CancellationError() }
        }
        #expect(report.status == .canceled && report.keptDownloads.values.allSatisfy { $0 == .unfinished })
        backup.cloud.change { $0.refusing = [] }
        #expect(await backup.run().released.files == 3)
    }

    /// Otherwise a OneDrive that is closed would fill up the Mac.
    @Test func downloadsThatCannotBeReleasedLeaveTheReserveFree() async throws {
        let backup = try BackupFixture(.mirror, folder: Self.oneDrive), names = (10..<30).map { "\($0)" }
        for name in names {
            try backup.write(String(repeating: name, count: 500), to: name)
            try backup.offload(name)
        }
        backup.cloud.change { ($0.refusing, $0.space) = (Set(names), 10_000) }
        backup.saved.freeSpaceReserve = 4_000
        let report = await backup.run()
        #expect(report.status == .omissions)
        #expect(backup.cloud.mostOccupied <= 6_000)
        #expect(report.downloaded.files == 6 && report.keptDownloads.count == 6)
        #expect(report.omissions.count == 14 && report.omissions.allSatisfy { $0.reason == .notEnoughLocalSpace(needed: 1_000) })

        // The next one goes on as soon as the space is there again.
        backup.cloud.change { $0.refusing = [] }
        #expect(await backup.run().status == .complete)
        #expect(try backup.current().count == 20)
        for name in names { #expect(try backup.isOffloaded(name)) }
    }

    // MARK: Two services

    @Test func aOneDriveThatIsAwayDoesNotHoldUpICloud() async throws {
        let backup = try BackupFixture(.mirror, folder: Self.oneDrive)
        let documents = backup.root.appending(path: "Documents")
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        backup.saved.sources.append(.init(folderName: "D", folder: .init(bookmark: Data(), lastKnownPath: documents.path)))
        let away = (0..<30).map { "away \($0)" }
        for name in away {
            try backup.write(name, to: name)
            try backup.offload(name)
        }
        for number in 0..<40 {
            // Larger, so that they come later.
            let file = documents.appending(path: "\(number)")
            try Data(String(repeating: "x", count: 100).utf8).write(to: file)
            try backup.cloud.offload(file)
        }
        backup.cloud.change { $0.failing = Set(away) }
        let report = await backup.coordinator(pauses: [.milliseconds(20), .milliseconds(20)]).run()
        #expect(report.downloaded.files == 40 && report.released.files == 40)
        #expect(report.omissions.count == 30 && report.omissions.allSatisfy { $0.item.source == path("S") })
        #expect(report.omissions.contains { $0.reason == .iCloudNotAvailable })
    }
}
