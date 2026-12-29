import Foundation
import Synchronization
import Testing
@testable import GliderEngine

/// A source without a folder on this Mac. All it has is in memory.
private final class MemorySource: SourceAccess {
    struct File {
        var text: String
        var modified: Int64
        var inode: UInt64
    }

    let name = try! RelativePath("S")
    let folder: ScanSource? = nil
    let downloadPlace = FileManager.default.temporaryDirectory
    private let files = Mutex<[String: File]>([:])
    /// How often contents were asked for.
    let opened = Atomic(0)

    subscript(path: String) -> File? {
        get { files.withLock { $0[path] } }
        set { files.withLock { $0[path] = newValue } }
    }

    private func facts(of file: File) -> FileFacts {
        FileFacts(
            kind: .file, size: Int64(file.text.utf8.count), modifiedNanoseconds: file.modified * 1_000_000_000, statusChangedNanoseconds: 0,
            inode: file.inode, mode: 0o644, isOffloaded: false)
    }

    private let folderFacts = FileFacts(
        kind: .folder, size: 0, modifiedNanoseconds: 0, statusChangedNanoseconds: 0, inode: 0, mode: 0o755, isOffloaded: false)

    private func file(at path: RelativePath) -> File? { path.belowSource.flatMap { self[$0.description] } }

    func find() -> (identity: SourceIdentity?, errno: Int32) { (SourceIdentity(volumeID: "memory", rootID: "1"), 0) }

    func scan(_ matcher: RuleMatcher, _ thresholds: SuggestionThresholds, to channel: ScanChannel) -> Bool? {
        guard channel.send(.entry(ScannedEntry(path: name, facts: folderFacts))) else { return nil }
        var folders: Set<RelativePath> = []
        for (path, file) in files.withLock({ $0 }).sorted(by: { $0.key < $1.key }) {
            let path = try! RelativePath(path)
            if let parent = path.parent {
                for folder in parent.andParents.reversed() where folders.insert(folder).inserted {
                    guard channel.send(.entry(ScannedEntry(path: name.appending(folder), facts: folderFacts))) else { return nil }
                }
            }
            guard channel.send(.entry(ScannedEntry(path: name.appending(path), facts: facts(of: file)))) else { return nil }
        }
        return true
    }

    func open(_ path: RelativePath, watch: SourceWatch) throws -> SourceFile {
        guard let file = file(at: path) else { throw SourceError.missing(path) }
        opened.add(1, ordering: .relaxed)
        let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        try Data(file.text.utf8).write(to: temporary)
        let result = try SourceFile(path, takingOver: temporary, facts: facts(of: file), watch: watch)
        #expect(!FileManager.default.fileExists(atPath: temporary.path))
        return result
    }

    func facts(of path: RelativePath, kind: FileKind) throws -> FileFacts {
        guard let file = file(at: path) else { throw SourceError.missing(path) }
        return facts(of: file)
    }

    func isMissing(_ path: RelativePath) -> Bool { file(at: path) == nil }
    func losses(ofFolder path: RelativePath) -> Set<MetadataLoss> { [] }
}

@Suite(.timeLimit(.minutes(2))) struct SourceAccessTests {
    private let source = MemorySource()

    private func run(_ fixture: BackupFixture) async -> RunReport {
        let coordinator = fixture.coordinator()
        coordinator.openSource.withLock { $0 = { [source] _ in source } }
        return await coordinator.run()
    }

    @Test func backsUpASourceThatIsNoFolder() async throws {
        let fixture = try BackupFixture(.versioned)
        source["2024/a.txt"] = .init(text: "one", modified: 1_000_000, inode: 1)
        source["2024/b.txt"] = .init(text: "two", modified: 2_000_000, inode: 2)
        source["c.txt"] = .init(text: "three", modified: 3_000_000, inode: 3)
        // Only looks like a file package.
        source["Trip.app/d.txt"] = .init(text: "four", modified: 4_000_000, inode: 4)

        var report = await run(fixture)
        #expect(report.status == .complete)
        #expect(report.metadataLosses.isEmpty)
        #expect(try fixture.current() == [
            "2024": "folder", "2024/a.txt": "file one", "2024/b.txt": "file two", "c.txt": "file three", "Trip.app": "folder",
            "Trip.app/d.txt": "file four",
        ])
        let copy = try FileManager.default.attributesOfItem(atPath: fixture.set.appending(path: "Current/S/2024/a.txt").path)
        #expect(copy[.modificationDate] as? Date == Date(timeIntervalSince1970: 1_000_000))
        #expect(source.opened.load(ordering: .relaxed) == 4)

        source["2024/a.txt"] = .init(text: "changed", modified: 5_000_000, inode: 1)
        source["c.txt"] = nil
        report = await run(fixture)
        #expect(report.status == .complete)
        #expect(try fixture.current() == [
            "2024": "folder", "2024/a.txt": "file changed", "2024/b.txt": "file two", "Trip.app": "folder", "Trip.app/d.txt": "file four",
        ])
        #expect(try fixture.archived("Versions") == ["2024/a.txt": "file one"])
        #expect(try fixture.archived("Deleted") == ["c.txt": "file three"])
        // Nothing that is unchanged is read again.
        #expect(source.opened.load(ordering: .relaxed) == 5)
    }

    @Test func contentsOfAnotherSizeAreNotTaken() throws {
        let file = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: UUID().uuidString)
        try Data("short".utf8).write(to: file)
        let path = try RelativePath("S/a.txt")
        let facts = FileFacts(
            kind: .file, size: 9, modifiedNanoseconds: 0, statusChangedNanoseconds: 0, inode: 1, mode: 0o644, isOffloaded: false)
        #expect(throws: SourceError.changed(path)) { try SourceFile(path, takingOver: file, facts: facts, watch: SourceWatch()) }
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }
}
