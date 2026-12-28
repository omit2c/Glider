import CryptoKit
import Foundation
import GliderEngine
import Testing
@testable import ICloudProbe

/// Everything here runs in local temporary folders, never in iCloud. Serialized, because the
/// download setting belongs to the whole process.
@Suite(.serialized) struct ICloudProbeTests {
    let base: URL

    init() throws {
        base = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    private final class Lines: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        func add(_ line: String) { lock.withLock { stored.append(line) } }
        var all: [String] { lock.withLock { stored } }
    }

    private func makeTestFolder() throws -> TestFolder {
        let url = base.appending(path: TestFolder.requiredName, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return try TestFolder(url)
    }

    private func write(_ name: String, _ data: Data) throws -> String {
        let url = base.appending(path: name)
        try data.write(to: url)
        return url.path
    }

    // MARK: Metadata

    @Test func differenceNamesWhatChanged() throws {
        let path = try write("a", Data(count: 10))
        try #require(setxattr(path, "org.example.old", "1", 1, 0, 0) == 0)
        try #require(setxattr(path, "org.example.value", "1", 1, 0, 0) == 0)
        let before = try Facts.read(path, xattrValues: true)
        #expect(before.values["dataless"] == "false")
        #expect(before.values["size"] == "10")

        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        try handle.truncate(atOffset: 20)
        try handle.close()
        try #require(removexattr(path, "org.example.old", 0) == 0)
        try #require(setxattr(path, "org.example.new", "1", 1, 0, 0) == 0)
        try #require(setxattr(path, "org.example.value", "2", 1, 0, 0) == 0)
        let difference = before.difference(to: try Facts.read(path, xattrValues: true))

        #expect(difference.lines.contains("size: 10 -> 20"))
        #expect(difference.lines.contains("xattr org.example.old: removed"))
        #expect(difference.lines.contains("xattr org.example.new: added"))
        #expect(difference.lines.contains("xattr org.example.value: value changed"))
        #expect(difference.same.contains("inode"))
        #expect(!difference.changed.contains("inode"))
    }

    @Test func checksumMatchesAndReportsErrno() throws {
        let data = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0) })
        #expect(try sha256(write("big", data)) == SHA256.hash(data: data).hex)
        #expect(throws: ProbeError.posix("open", ENOENT)) { try sha256(base.path + "/missing") }
    }

    @Test func errorTextHasCodesButNoPaths() {
        let error = CocoaError(.fileNoSuchFile, userInfo: [
            NSFilePathErrorKey: "/private/secret", NSUnderlyingErrorKey: POSIXError(.EDEADLK),
        ])
        let text = describe(error)
        #expect(text.contains("NSCocoaErrorDomain 4"))
        #expect(text.contains("EDEADLK"))
        #expect(!text.contains("secret"))
    }

    // MARK: Setting and threads

    @Test func threadSettingAppliesOnlyInside() async throws {
        let seen = try await Blocking.run("test", timeout: .seconds(5)) {
            let before = MaterializePolicy.get(IOPOL_SCOPE_THREAD)
            let inside = try MaterializePolicy.withThread(MaterializePolicy.on) { MaterializePolicy.get(IOPOL_SCOPE_THREAD) }
            return [before, inside, MaterializePolicy.get(IOPOL_SCOPE_THREAD)]
        }
        #expect(seen[1] == MaterializePolicy.on)
        #expect(seen[0] == seen[2])
    }

    @Test func hangingCallTimesOut() async {
        let clock = ContinuousClock(), start = clock.now
        await #expect(throws: ProbeError.timedOut("sleep")) {
            try await Blocking.run("sleep", timeout: .milliseconds(100)) { _ = Darwin.sleep(3) }
        }
        #expect(start.duration(to: clock.now) < .seconds(2))
    }

    // MARK: File calls

    @Test func callsReadLocalContent() throws {
        let data = Data((0..<8192).map { UInt8(truncatingIfNeeded: $0) })
        let path = try write("local", data), head = data.prefix(4096)
        #expect(FileCalls.read(path, expecting: head).text.contains("matches original: true"))
        #expect(FileCalls.pread(path, expecting: head).text.contains("matches original: true"))
        #expect(FileCalls.mmap(path, length: data.count).gotContent)
        #expect(FileCalls.copy(path, to: base.path + "/copy", flags: Int32(COPYFILE_ALL)).gotContent)
        #expect(FileCalls.open(base.path + "/missing").text.contains("ENOENT"))
    }

    /// An offloaded file fails in the same way when its mapped pages are touched.
    @Test func unreadableMappedPageGivesAnErrorInsteadOfACrash() throws {
        let path = try write("mapped", Data(count: 65536))
        let file = open(path, O_RDWR)
        try #require(file >= 0)
        defer { close(file) }
        let memory = try #require(mmap(nil, 65536, PROT_READ, MAP_SHARED, file, 0))
        try #require(memory != MAP_FAILED)
        defer { munmap(memory, 65536) }
        try #require(ftruncate(file, 0) == 0)
        #expect(FileCalls.touch(memory) == EFAULT)
    }

    @Test func listingCountsNestedEntries() throws {
        let nested = base.appending(path: "tree/nested")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        _ = try write("tree/one", Data(count: 1))
        _ = try write("tree/nested/two", Data(count: 1))
        let listing = try Listing.walk(base.path + "/tree")
        #expect(listing.files == 2)
        #expect(listing.folders == 2)
        #expect(listing.datalessFiles == 0)
        #expect(listing.errors.isEmpty)
        #expect(try Listing.names(base.path + "/tree").sorted() == ["nested", "one"])
    }

    // MARK: Cleanup

    @Test func cleanupRemovesOnlyItsOwnFolder() throws {
        let folder = try makeTestFolder()
        let neighbor = folder.url.appending(path: "keep.txt")
        try Data("x".utf8).write(to: neighbor)
        let first = try RunFolder(in: folder), second = try RunFolder(in: folder)
        try first.remove()
        #expect(!FileManager.default.fileExists(atPath: first.url.path))
        #expect(FileManager.default.fileExists(atPath: second.url.path))
        #expect(FileManager.default.fileExists(atPath: neighbor.path))
    }

    @Test func cleanupRefusesAReplacedFolder() throws {
        let run = try RunFolder(in: makeTestFolder())
        // Moved, not deleted, so that the new folder cannot get the same inode.
        try FileManager.default.moveItem(at: run.url, to: base.appending(path: "moved"))
        try FileManager.default.createDirectory(at: run.url, withIntermediateDirectories: false)
        #expect(throws: ProbeError.self) { try run.remove() }
        #expect(FileManager.default.fileExists(atPath: run.url.path))
    }

    // MARK: Whole run

    @Test(.timeLimit(.minutes(1))) func localFolderGivesErrorsAndLeavesNothingBehind() async throws {
        let folder = try makeTestFolder()
        try Data("x".utf8).write(to: folder.url.appending(path: "keep.txt"))
        let previous = MaterializePolicy.get(IOPOL_SCOPE_PROCESS)
        var timing = Timing()
        timing.ubiquity = .milliseconds(200)
        timing.settle = .milliseconds(100)
        let lines = Lines()
        try await ICloudProbe.run(in: folder, timing: timing) { lines.add($0) }

        let all = lines.all
        #expect(all.allSatisfy { $0.wholeMatch(of: /[0-6] (RESULT|INFO|ERROR) .+/) != nil })
        for check in 0...6 {
            #expect(all.contains { $0.hasPrefix("\(check) ERROR") }, "check \(check) reported no error")
        }
        #expect(!all.contains { $0.contains(base.path) })
        #expect(!all.contains { $0.contains("ACTION NEEDED") })
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.url.path) == ["keep.txt"])
        #expect(MaterializePolicy.get(IOPOL_SCOPE_PROCESS) == previous)
    }

    @Test(.timeLimit(.minutes(1))) func cancelledRunStillCleansUp() async throws {
        let folder = try makeTestFolder()
        let previous = MaterializePolicy.get(IOPOL_SCOPE_PROCESS)
        let task = Task { try await ICloudProbe.run(in: folder) { _ in } }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.url.path).isEmpty)
        #expect(MaterializePolicy.get(IOPOL_SCOPE_PROCESS) == previous)
    }

    @Test func appFoldersAreLoggedWithoutForeignNames() async throws {
        for name in ["com~apple~Pages/Documents", "iCloud~org~secretapp/Documents/privatefile", "ABCDE~secretgame"] {
            try FileManager.default.createDirectory(at: base.appending(path: name), withIntermediateDirectories: true)
        }
        let lines = Lines()
        await ICloudProbe.listAppFolders(mobileDocuments: base) { lines.add($0) }
        let text = lines.all.joined(separator: "\n")
        #expect(text.contains("com~apple~Pages"))
        #expect(!text.contains("secret"))
        #expect(!text.contains("privatefile"))
        #expect(text.contains("Documents {missing}"))
        #expect(text.contains("7 RESULT containers: Apple 1, other apps 2"))
    }

    @Test func missingContainerFolderIsAnError() async {
        let lines = Lines()
        await ICloudProbe.listAppFolders(mobileDocuments: base.appending(path: "missing")) { lines.add($0) }
        #expect(lines.all.count == 1)
        #expect(lines.all.first?.hasPrefix("7 ERROR") == true)
    }
}
