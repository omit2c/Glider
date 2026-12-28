import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import GliderEngine

@Suite(.timeLimit(.minutes(2))) struct DestinationStoreTests {
    // MARK: Helpers

    /// `source` and `destination` in a new temporary folder that goes away with the test.
    private final class Workspace {
        let root: URL
        var source: URL { root.appending(path: "source") }
        var destination: URL { root.appending(path: "destination") }
        var set: URL { destination.appending(path: "Backups/Test") }

        init() throws {
            root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appending(path: "destination-\(UUID().uuidString)")
            for folder in [source, destination] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
        }
        deinit { try? FileManager.default.removeItem(at: root) }
    }

    private let place: Workspace
    private let mac = Writer(macID: "mac-1", macName: "First Mac")
    private let otherMac = Writer(macID: "mac-2", macName: "Second Mac")

    init() throws { place = try Workspace() }

    private func path(_ string: String) throws -> RelativePath { try RelativePath(string) }

    private func address(_ folder: URL? = nil) throws -> DestinationAddress {
        let folder = folder ?? place.destination
        return try DestinationAddress(folder: folder, subfolder: path("Backups/Test"), volume: VolumeIdentity(of: folder))
    }

    /// A new backup set this Mac may write to.
    private func makeStore(on folder: URL? = nil, simulation: OpenFolder.Simulation? = nil) throws -> DestinationStore {
        let store = try DestinationStore.create(at: address(folder), avoiding: [place.source], simulation: simulation)
        try store.claim(as: mac)
        return store
    }

    private func write(_ text: String, to url: URL, modified: Date? = nil) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        if let modified { try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path) }
    }

    private func read(_ relative: String, in set: URL? = nil) -> String? {
        (try? Data(contentsOf: (set ?? place.set).appending(path: relative))).map { String(decoding: $0, as: UTF8.self) }
    }

    private func names(in relative: String) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: place.set.appending(path: relative).path).sorted()
    }

    private func open(_ name: String) throws -> SourceFile {
        try SourceFile(path("S/\(name)"), in: ScanSource(name: path("S"), url: place.source))
    }

    /// Writes a source file and stages it.
    private func staged(_ text: String, name: String = "file", step: String = "1", in store: DestinationStore) throws -> StagedCopy {
        try write(text, to: place.source.appending(path: name))
        return try store.stage(open(name), run: "R", worker: "w", step: step)
    }

    private func publish(_ copy: StagedCopy, as target: String, in store: DestinationStore) throws {
        try store.perform(Move(from: copy.place, to: .current(path(target)), copy: copy.destination))
    }

    // MARK: Creating and opening

    @Test func createsTheLayoutAndOpensItAgain() throws {
        let store = try DestinationStore.create(at: address(), avoiding: [place.source])
        #expect(try names(in: "") == [".glider", "Current", "Deleted", "Versions"])
        #expect(try names(in: ".glider") == ["backup-set.json", "staging"])
        #expect(store.backupSet.format == BackupSet.currentFormat)
        #expect(try DestinationStore.find(at: address()) == store.backupSet)
        let again = try DestinationStore.open(at: address(), expecting: store.backupSet.id, avoiding: [place.source])
        #expect(again.backupSet == store.backupSet)
        #expect(try again.freeSpace() > 0)
        try again.flush()
    }

    @Test func refusesAMissingDestination() throws {
        let volume = try VolumeIdentity(of: place.destination)
        let gone = DestinationAddress(folder: place.root.appending(path: "gone"), subfolder: try path("Test"), volume: volume)
        #expect(throws: DestinationError.missingDestination) { try DestinationStore.create(at: gone, avoiding: []) }
        #expect(throws: DestinationError.missingDestination) { try DestinationStore.open(at: gone, expecting: UUID(), avoiding: []) }
        #expect(!FileManager.default.fileExists(atPath: gone.folder.path))
        #expect(throws: DestinationError.noBackupSet) { try DestinationStore.open(at: address(), expecting: UUID(), avoiding: []) }
        #expect(!FileManager.default.fileExists(atPath: place.set.path))
    }

    @Test func refusesTheEmptyMountPointOfAnUnmountedVolume() throws {
        let image = try DiskImage(in: place.root)
        let address = try address(image.mount)
        let id = try DestinationStore.create(at: address, avoiding: []).backupSet.id
        try image.detach()

        let local = try VolumeIdentity(of: image.mount)
        #expect(throws: DestinationError.wrongVolume(found: local)) { try DestinationStore.create(at: address, avoiding: []) }
        #expect(throws: DestinationError.wrongVolume(found: local)) { try DestinationStore.open(at: address, expecting: id, avoiding: []) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: image.mount.path).isEmpty)

        try image.attach()
        #expect(try DestinationStore.open(at: address, expecting: id, avoiding: []).backupSet.id == id)
    }

    @Test func networkSharesAreRecognizedWithoutUserOrServerName() {
        #expect(VolumeIdentity(mountedFrom: "//me@NAS._smb._tcp.local/Home") == .network(share: "home"))
        #expect(VolumeIdentity(mountedFrom: "//nas.local/home") == .network(share: "home"))
        #expect(VolumeIdentity(mountedFrom: "//nas.local/other") != .network(share: "home"))
    }

    @Test func refusesOverlapWithASource() throws {
        let set = place.set
        // The source contains the destination.
        for source in [place.root, place.destination, set] {
            #expect(throws: DestinationError.overlapsSource(source)) { try DestinationStore.create(at: address(), avoiding: [source]) }
        }
        #expect(!FileManager.default.fileExists(atPath: set.path))
        // A link and another spelling do not hide it.
        let link = place.root.appending(path: "link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: place.destination)
        #expect(throws: DestinationError.overlapsSource(link)) { try DestinationStore.create(at: address(), avoiding: [link]) }
        let shouted = place.root.appending(path: "DESTINATION")
        #expect(throws: DestinationError.overlapsSource(shouted)) { try DestinationStore.create(at: address(), avoiding: [shouted]) }

        // The destination contains the source.
        let store = try DestinationStore.create(at: address(), avoiding: [place.source])
        let inside = set.appending(path: "Current")
        #expect(throws: DestinationError.overlapsSource(inside)) {
            try DestinationStore.open(at: address(), expecting: store.backupSet.id, avoiding: [place.source, inside])
        }
        let missing = set.appending(path: "Current/missing")
        #expect(throws: DestinationError.overlapsSource(missing)) {
            try DestinationStore.open(at: address(), expecting: store.backupSet.id, avoiding: [missing])
        }
    }

    @Test func refusesAFolderItDoesNotOwn() throws {
        try write("mine", to: place.set.appending(path: "notes.txt"))
        #expect(throws: DestinationError.notOwned) { try DestinationStore.create(at: address(), avoiding: []) }
        #expect(try names(in: "") == ["notes.txt"])
    }

    @Test func finishesACreationThatWasInterrupted() throws {
        for folder in ["Current", ".glider/staging"] {
            try FileManager.default.createDirectory(at: place.set.appending(path: folder), withIntermediateDirectories: true)
        }
        try write("{", to: place.set.appending(path: ".glider/backup-set.json.new"))
        #expect(throws: DestinationError.noBackupSet) { try DestinationStore.open(at: address(), expecting: UUID(), avoiding: []) }
        _ = try DestinationStore.create(at: address(), avoiding: [])

        // The same folders with contents are somebody's data.
        try FileManager.default.removeItem(at: place.set.appending(path: ".glider/backup-set.json"))
        try write("mine", to: place.set.appending(path: "Current/file"))
        #expect(throws: DestinationError.notOwned) { try DestinationStore.create(at: address(), avoiding: []) }
    }

    @Test func refusesExistingForeignNewerAndDamagedSets() throws {
        let set = try DestinationStore.create(at: address(), avoiding: []).backupSet
        #expect(throws: DestinationError.alreadyABackupSet(set.id)) { try DestinationStore.create(at: address(), avoiding: []) }
        #expect(throws: DestinationError.otherBackupSet(set.id)) {
            try DestinationStore.open(at: address(), expecting: UUID(), avoiding: [])
        }
        let nested = DestinationAddress(folder: place.set, subfolder: try path("Current/Inner"), volume: try address().volume)
        #expect(throws: DestinationError.insideAnotherBackupSet) { try DestinationStore.create(at: nested, avoiding: []) }

        try FileManager.default.removeItem(at: place.set.appending(path: "Versions"))
        #expect(throws: DestinationError.damaged("Versions")) { try DestinationStore.open(at: address(), expecting: set.id, avoiding: []) }

        let identity = place.set.appending(path: ".glider/backup-set.json")
        try write(#"{"format": 2, "somethingNew": true}"#, to: identity)
        #expect(throws: DestinationError.newerFormat(2)) { try DestinationStore.open(at: address(), expecting: set.id, avoiding: []) }
        try write("{", to: identity)
        #expect(throws: DestinationError.damaged(".glider/backup-set.json")) {
            try DestinationStore.open(at: address(), expecting: set.id, avoiding: [])
        }
    }

    // MARK: Writer

    @Test func onlyOneMacWritesUntilTheUserDecides() throws {
        let first = try DestinationStore.create(at: address(), avoiding: [])
        #expect(try first.claim(as: mac) == nil)
        let second = try DestinationStore.open(at: address(), expecting: first.backupSet.id, avoiding: [])
        let held = try #require(try second.currentWriter())
        #expect(held.writer == mac)
        #expect(throws: DestinationError.heldByAnotherMac(held)) { try second.claim(as: otherMac) }
        try first.confirmClaim()

        #expect(try second.claim(as: otherMac, takingOver: held) == held)
        #expect(throws: DestinationError.notTheWriter) { try first.confirmClaim() }
        // A takeover holds only for the record the user saw.
        let third = try DestinationStore.open(at: address(), expecting: first.backupSet.id, avoiding: [])
        let now = try #require(try third.currentWriter())
        #expect(throws: DestinationError.heldByAnotherMac(now)) { try third.claim(as: mac, takingOver: held) }

        // The loser must not remove the winner's record.
        #expect(throws: DestinationError.notTheWriter) { try first.releaseClaim() }
        try second.releaseClaim()
        #expect(try third.claim(as: mac) == nil)
    }

    @Test func theSameMacRecoversItsOwnRecord() throws {
        let crashed = try makeStore()
        let next = try DestinationStore.open(at: address(), expecting: crashed.backupSet.id, avoiding: [])
        #expect(try next.claim(as: mac)?.writer == mac)
        #expect(throws: DestinationError.notTheWriter) { try crashed.confirmClaim() }
        try next.confirmClaim()
    }

    @Test func anUnreadableWriterRecordNeedsATakeover() throws {
        let store = try DestinationStore.create(at: address(), avoiding: [])
        try write("", to: place.set.appending(path: ".glider/writer.json"))
        #expect(throws: DestinationError.heldByAnotherMac(.unreadable)) { try store.claim(as: mac) }
        #expect(try store.claim(as: mac, takingOver: .unreadable) == .unreadable)
    }

    @Test func aMacRecognizesTheRecordItCouldNotFinish() throws {
        let store = try DestinationStore.create(at: address(), avoiding: [])
        let glider = place.set.appending(path: ".glider"), record = glider.appending(path: "writer.json")
        func note(_ writer: Writer) -> URL { glider.appending(path: "writer.\(writer.macID).claiming") }
        func notes() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: glider.path).filter { $0.hasSuffix(".claiming") }
        }

        // The other Mac was interrupted. This one must not take that for its own record, now or later.
        try write("", to: record)
        try write("", to: note(otherMac))
        for _ in 1...2 { #expect(throws: DestinationError.heldByAnotherMac(.unreadable)) { try store.claim(as: mac) } }
        #expect(try notes() == [note(otherMac).lastPathComponent])
        #expect(try store.claim(as: otherMac) == .unreadable)
        #expect(try store.currentWriter()?.writer == otherMac)
        #expect(try notes().isEmpty)
        try store.releaseClaim()

        // With two notes, nobody knows.
        try write("", to: record)
        try write("", to: note(mac))
        try write("", to: note(otherMac))
        #expect(throws: DestinationError.heldByAnotherMac(.unreadable)) { try store.claim(as: mac) }
        #expect(throws: DestinationError.heldByAnotherMac(.unreadable)) { try store.claim(as: otherMac) }
        #expect(try notes().count == 2)
    }

    @Test func nothingIsWrittenWithoutAClaim() throws {
        let store = try DestinationStore.create(at: address(), avoiding: [])
        #expect(throws: DestinationError.notTheWriter) { try staged("text", in: store) }
        #expect(throws: DestinationError.notTheWriter) { try store.createFolder(path("S")) }
    }

    // MARK: Staging

    @Test func copiesContentsAndMetadata() throws {
        let store = try makeStore()
        let text = String(repeating: "Glider ", count: 400_000)   // several chunks
        let url = place.source.appending(path: "file")
        let modified = Date(timeIntervalSince1970: 1_600_000_000)
        try write(text, to: url, modified: modified)
        chmod(url.path, 0o640)
        let value = Array("value".utf8)
        for name in ["org.glider.test", "com.apple.metadata:_kMDItemUserTags", "com.apple.ResourceFork", "com.apple.quarantine", "com.apple.lastuseddate#PS"] {
            #expect(setxattr(url.path, name, value, value.count, 0, 0) == 0)
        }
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)

        let copy = try store.stage(open("file"), run: "R", worker: "w", step: "1")
        #expect(copy.sha256 == Array(SHA256.hash(data: Data(text.utf8))))
        #expect(copy.facts.size == Int64(text.utf8.count))
        #expect(copy.destination.size == copy.facts.size)
        #expect(copy.destination.modifiedNanoseconds == 1_600_000_000_000_000_000)
        #expect(copy.losses.isEmpty)

        let result = place.set.appending(path: ".glider/staging/R/w/1").path
        var info = stat()
        #expect(lstat(result, &info) == 0)
        #expect(info.st_mode & 0o777 == 0o640)
        var buffer = [CChar](repeating: 0, count: 4096)
        let count = listxattr(result, &buffer, buffer.count, 0)
        let kept = Set(buffer.prefix(count).split(separator: 0).map { String(decoding: $0.map(UInt8.init), as: UTF8.self) })
        #expect(kept.subtracting(["com.apple.provenance"]) == ["org.glider.test", "com.apple.metadata:_kMDItemUserTags", "com.apple.ResourceFork"])
        #expect(try staged("", name: "empty", step: "2", in: store).sha256 == Array(SHA256.hash(data: Data())))
    }

    @Test func keepsUnusualTimes() throws {
        let store = try makeStore()
        // Just below a full second, and before 1970.
        for (index, time) in [timespec(tv_sec: 1_700_000_000, tv_nsec: 999_999_999), timespec(tv_sec: -2, tv_nsec: 500_000_000)].enumerated() {
            let url = place.source.appending(path: "file")
            try write("text", to: url)
            #expect(utimensat(AT_FDCWD, url.path, [time, time], 0) == 0)
            let copy = try store.stage(open("file"), run: "R", worker: "w", step: "\(index)")
            #expect(copy.losses.isEmpty)
            let expected = Int64(time.tv_sec) * 1_000_000_000 + Int64(time.tv_nsec) / 100 * 100
            #expect(copy.destination.modifiedNanoseconds == expected)
        }
    }

    @Test func neverOverwritesAStagedFile() throws {
        let store = try makeStore()
        let first = try staged("first", in: store)
        #expect(throws: DestinationError.nameTaken(first.place, by: "1")) { try staged("second", in: store) }
        #expect(read(".glider/staging/R/w/1") == "first")
        try store.discard(first)
        try store.discard(first)
        #expect(try names(in: ".glider/staging/R/w").isEmpty)
    }

    @Test func noticesASourceThatChangesWhileCopied() throws {
        let store = try makeStore()
        let url = place.source.appending(path: "file")
        let changes: [() throws -> Void] = [
            { let file = try FileHandle(forWritingTo: url); try file.seekToEnd(); try file.write(contentsOf: Data("more".utf8)); try file.close() },
            { truncate(url.path, 3) },
            { try Data("other".utf8).write(to: url, options: .atomic) },
            { try FileManager.default.removeItem(at: url) },
        ]
        for (index, change) in changes.enumerated() {
            try write(String(repeating: "x", count: 3_000_000), to: url)
            var checkpoints = 0
            #expect(throws: SourceError.changed(try path("S/file"))) {
                try store.stage(open("file"), run: "R", worker: "w", step: "\(index)") {
                    checkpoints += 1
                    if checkpoints == 2 { try change() }
                }
            }
        }
        #expect(try names(in: ".glider/staging/R/w").isEmpty)
    }

    @Test func cancellationLeavesNothingBehind() throws {
        let store = try makeStore()
        try write("text", to: place.source.appending(path: "file"))
        #expect(throws: CancellationError.self) {
            try store.stage(open("file"), run: "R", worker: "w", step: "1") { throw CancellationError() }
        }
        #expect(try names(in: ".glider/staging/R/w").isEmpty)
    }

    @Test func clearsTheStagingAreaOfOneRun() throws {
        let store = try makeStore()
        _ = try staged("a", step: "1", in: store)
        _ = try staged("b", step: "2", in: store)
        _ = try store.stage(open("file"), run: "R", worker: "other", step: "1")
        try write("", to: place.set.appending(path: ".glider/staging/R/.DS_Store"))
        #expect(try names(in: ".glider/staging/R") == [".DS_Store", "other", "w"])
        try store.clearStaging(of: "R")
        try store.clearStaging(of: "R")
        #expect(try names(in: ".glider/staging").isEmpty)
        // The folder comes back when it is needed again.
        try publish(staged("c", step: "3", in: store), as: "S/file", in: store)
        #expect(read("Current/S/file") == "c")
    }

    @Test func recognizesACopyThatIsAlreadyInPlace() throws {
        let store = try makeStore()
        let time = Date(timeIntervalSince1970: 1_700_000_000)
        try write("text", to: place.source.appending(path: "file"), modified: time)
        try publish(store.stage(open("file"), run: "R", worker: "w", step: "1"), as: "S/file", in: store)
        let again = try store.stage(open("file"), run: "R", worker: "w", step: "2")
        #expect(try store.holds(again, at: .current(path("S/file"))))
        #expect(try !store.holds(again, at: .current(path("S/FILE"))))
        #expect(try !store.holds(again, at: .current(path("S/other"))))
        // Same size and time, other contents.
        try write("TEXT", to: place.source.appending(path: "file"), modified: time)
        let other = try store.stage(open("file"), run: "R", worker: "w", step: "3")
        #expect(try !store.holds(other, at: .current(path("S/file"))))

        symlink("nowhere", place.source.appending(path: "link").path)
        let source = ScanSource(name: try path("S"), url: place.source)
        try publish(store.stageLink(path("S/link"), in: source, run: "R", worker: "w", step: "4"), as: "S/link", in: store)
        let link = try store.stageLink(path("S/link"), in: source, run: "R", worker: "w", step: "5")
        #expect(try store.holds(link, at: .current(path("S/link"))))
        #expect(try !store.holds(link, at: .current(path("S/file"))))
    }

    @Test func checksumAndProgressCoverTheWholeFile() throws {
        let store = try makeStore()
        let text = String(repeating: "x", count: 2_500_000)
        try write(text, to: place.source.appending(path: "file"))
        var copied = 0, read = 0
        let copy = try store.stage(open("file"), run: "R", worker: "w", step: "1", progress: { copied += $0 })
        #expect(try open("file").checksum(progress: { read += $0 }) == copy.sha256)
        #expect(copied == 2_500_000 && read == 2_500_000)
        #expect(throws: SourceError.changed(try path("S/file"))) {
            let file = try open("file")
            try write("other", to: place.source.appending(path: "file"))
            _ = try file.checksum()
        }
    }

    @Test func sourceErrorsAreNotDestinationErrors() throws {
        #expect(throws: SourceError.missing(try path("S/gone"))) { try open("gone") }
        let locked = place.source.appending(path: "locked")
        try write("text", to: locked)
        chmod(locked.path, 0)
        #expect(throws: SourceError.failed(try path("S/locked"), errno: EACCES)) { try open("locked") }

        // A link is never followed, neither at the end nor on the way.
        try write("secret", to: place.root.appending(path: "outside/file"))
        for (link, target) in [("link", "../outside/file"), ("folder", "../outside")] {
            #expect(symlink(target, place.source.appending(path: link).path) == 0)
        }
        #expect(throws: SourceError.changed(try path("S/link"))) { try open("link") }
        #expect(throws: SourceError.changed(try path("S/folder/file"))) { try open("folder/file") }
        #expect(mkfifo(place.source.appending(path: "pipe").path, 0o600) == 0)
        #expect(throws: SourceError.changed(try path("S/pipe"))) { try open("pipe") }
    }

    @Test func storesLinksAsLinks() throws {
        let store = try makeStore()
        #expect(symlink("../does/not/exist", place.source.appending(path: "link").path) == 0)
        let source = ScanSource(name: try path("S"), url: place.source)
        let copy = try store.stageLink(path("S/link"), in: source, run: "R", worker: "w", step: "1")
        #expect(copy.facts.kind == .link)
        #expect(copy.linkTarget == Array("../does/not/exist".utf8))
        try publish(copy, as: "S/link", in: store)
        let target = try FileManager.default.destinationOfSymbolicLink(atPath: place.set.appending(path: "Current/S/link").path)
        #expect(target == "../does/not/exist")
        #expect(try store.look(at: .current(path("S/link")))?.kind == .link)
    }

    // MARK: Folders

    @Test func createsAndRemovesFolders() throws {
        let store = try makeStore()
        try store.createFolder(path("S/a/empty"))
        try store.createFolder(path("S/a/empty"))
        #expect(try names(in: "Current/S/a/empty").isEmpty)
        #expect(try store.removeFolder(path("S/a")) == false)
        #expect(try store.removeFolder(path("S/a/empty")))
        #expect(try store.removeFolder(path("S/a/empty")))
        // The store must not believe in the folder it just removed.
        try publish(staged("text", in: store), as: "S/a/empty/file", in: store)
        #expect(read("Current/S/a/empty/file") == "text")
    }

    @Test func recreatesAFolderThatVanished() throws {
        let store = try makeStore()
        try publish(staged("1", step: "1", in: store), as: "S/a/1", in: store)
        try FileManager.default.removeItem(at: place.set.appending(path: "Current/S"))
        try FileManager.default.removeItem(at: place.set.appending(path: ".glider/staging/R/w"))
        try publish(staged("2", step: "2", in: store), as: "S/a/2", in: store)
        #expect(read("Current/S/a/2") == "2")
    }

    @Test func aLinkInAParentFolderLeadsNowhere() throws {
        let store = try makeStore()
        let outside = place.root.appending(path: "outside")
        try write("untouched", to: outside.appending(path: "file"))
        try store.createFolder(path("S"))
        try FileManager.default.createSymbolicLink(at: place.set.appending(path: "Current/S/a"), withDestinationURL: outside)
        let copy = try staged("text", in: store)
        let target = DestinationPlace.current(try path("S/a/new"))
        #expect(throws: DestinationError.linkInPath(target)) { try publish(copy, as: "S/a/new", in: store) }
        #expect(throws: DestinationError.linkInPath(.current(try path("S/a/deep/er")))) { try store.createFolder(path("S/a/deep/er")) }
        #expect(throws: DestinationError.linkInPath(.current(try path("S/a/file")))) { try store.look(at: .current(path("S/a/file"))) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path) == ["file"])

        // Also when the folder was known to be real before.
        try publish(copy, as: "S/b/1", in: store)
        try FileManager.default.removeItem(at: place.set.appending(path: "Current/S/b"))
        try FileManager.default.createSymbolicLink(at: place.set.appending(path: "Current/S/b"), withDestinationURL: outside)
        let second = try staged("text", step: "2", in: store)
        #expect(throws: DestinationError.linkInPath(.current(try path("S/b/2")))) { try publish(second, as: "S/b/2", in: store) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.path) == ["file"])
    }

    // MARK: Moves

    @Test func publishesReplacesArchivesAndBringsBack() throws {
        let store = try makeStore()
        let file = try path("S/a/file")
        let first = try staged("first", step: "1", in: store)
        let publishing = Move(from: first.place, to: .current(file), copy: first.destination)
        #expect(try store.state(of: publishing) == .pending)
        try store.perform(publishing)
        #expect(try store.state(of: publishing) == .done)
        try store.perform(publishing)   // repeating a finished step is harmless
        #expect(read("Current/S/a/file") == "first")
        #expect(try store.look(at: .current(file)) == FoundItem(kind: .file, copy: first.destination))

        let second = try staged("second!", step: "2", in: store)
        let replacing = Move(from: second.place, to: .current(file), copy: second.destination, replacing: first.destination)
        #expect(try store.state(of: replacing) == .pending)
        try store.perform(replacing)
        #expect(try store.state(of: replacing) == .done)
        try store.perform(replacing)
        #expect(read("Current/S/a/file") == "second!")

        for archive in [DestinationPlace.versions(run: "R1", file), .deleted(run: "R1", file)] {
            let away = Move(from: .current(file), to: archive, copy: second.destination)
            try store.perform(away)
            try store.perform(away)
            #expect(try store.look(at: .current(file)) == nil)
            #expect(try store.look(at: archive)?.copy == second.destination)
            try store.perform(Move(from: archive, to: .current(file), copy: second.destination))
        }
        #expect(read("Current/S/a/file") == "second!")
        #expect(try names(in: "Deleted/R1/S/a").isEmpty)
    }

    @Test func leavesFilesChangedFromOutsideAlone() throws {
        let store = try makeStore()
        let file = try path("S/file")
        let first = try staged("first", step: "1", in: store)
        try publish(first, as: "S/file", in: store)
        try write("edited by hand", to: place.set.appending(path: "Current/S/file"))
        let found = try #require(try store.look(at: .current(file)))

        let second = try staged("second", step: "2", in: store)
        let replacing = Move(from: second.place, to: .current(file), copy: second.destination, replacing: first.destination)
        let archiving = Move(from: .current(file), to: .versions(run: "R1", file), copy: first.destination)
        for move in [replacing, archiving] {
            let conflict = DestinationError.changedOutside(.current(file), found: found)
            #expect(try store.state(of: move) == .blocked(conflict))
            #expect(throws: conflict) { try store.perform(move) }
        }
        #expect(read("Current/S/file") == "edited by hand")

        try FileManager.default.removeItem(at: place.set.appending(path: "Current/S/file"))
        for move in [replacing, archiving] {
            #expect(throws: DestinationError.changedOutside(.current(file), found: nil)) { try store.perform(move) }
        }
        // The same time and size do not make a folder a match.
        try store.createFolder(file)
        #expect(throws: DestinationError.self) { try store.perform(replacing) }
        #expect(read(".glider/staging/R/w/2") == "second")
    }

    @Test func aNewPathNeverReplacesAnything() throws {
        let store = try makeStore()
        try write("foreign", to: place.set.appending(path: "Current/S/file"))
        let copy = try staged("mine", in: store)
        #expect(throws: DestinationError.nameTaken(.current(try path("S/file")), by: "file")) { try publish(copy, as: "S/file", in: store) }
        // A file stands where a folder is needed.
        #expect(throws: DestinationError.self) { try publish(copy, as: "S/file/below", in: store) }
        #expect(read("Current/S/file") == "foreign")
        #expect(read(".glider/staging/R/w/1") == "mine")
    }

    @Test func noticesNamesThatDifferOnlyInCaseOrUnicodeForm() throws {
        let store = try makeStore()
        try #require(!store.isCaseSensitive, "This test needs a case-insensitive temporary folder")
        try publish(staged("1", step: "1", in: store), as: "S/Name", in: store)
        try publish(staged("2", step: "2", in: store), as: "S/caf\u{E9}", in: store)
        let copy = try staged("3", step: "3", in: store)
        #expect(throws: DestinationError.nameTaken(.current(try path("S/NAME")), by: "Name")) { try publish(copy, as: "S/NAME", in: store) }
        #expect(throws: DestinationError.nameTaken(.current(try path("S/cafe\u{301}")), by: "caf\u{E9}")) {
            try publish(copy, as: "S/cafe\u{301}", in: store)
        }
        // Two folders must not be merged silently.
        #expect(throws: DestinationError.nameTaken(.current(try path("s")), by: "S")) { try store.createFolder(path("s")) }
        #expect(throws: DestinationError.nameTaken(.current(try path("s/other")), by: "S")) { try publish(copy, as: "s/other", in: store) }
        #expect(try names(in: "Current/S").count == 2)

        let paths = try ["S/a", "S/A", "S/b", "S/\u{E9}", "S/e\u{301}"].map(path)
        #expect(store.collisions(among: paths) == [[paths[1], paths[0]], [paths[4], paths[3]]])
    }

    @Test func caseSensitiveVolumesKeepBothNames() throws {
        let image = try DiskImage(in: place.root, fileSystem: "Case-sensitive APFS")
        let store = try makeStore(on: image.mount)
        #expect(store.isCaseSensitive)
        try publish(staged("1", step: "1", in: store), as: "S/Name", in: store)
        try publish(staged("2", step: "2", in: store), as: "s/name", in: store)
        #expect(try store.collisions(among: [path("S/a"), path("S/A")]).isEmpty)
    }

    @Test func reportsNamesThatAreTooLong() throws {
        let store = try makeStore()
        let copy = try staged("text", in: store)
        let longest = "S/" + String(repeating: "n", count: 255)
        try publish(copy, as: longest, in: store)
        #expect(read("Current/" + longest) == "text")
        let next = try staged("text", step: "2", in: store)
        #expect(throws: DestinationError.nameTooLong(.current(try path(longest + "n")))) { try publish(next, as: longest + "n", in: store) }
        // A path that fits in Current but not in Versions could never be replaced later.
        let deep = Array(repeating: String(repeating: "d", count: 99), count: 10).joined(separator: "/")
        #expect(throws: DestinationError.nameTooLong(.current(try path(deep)))) { try publish(next, as: deep, in: store) }
    }

    // MARK: Other volumes

    @Test func aFullDiskDamagesNothing() throws {
        let image = try DiskImage(in: place.root, megabytes: 20)
        let store = try makeStore(on: image.mount)
        let first = try staged("first", step: "1", in: store)
        try publish(first, as: "S/file", in: store)
        let free = try store.freeSpace()
        try write(String(repeating: "x", count: 30_000_000), to: place.source.appending(path: "big"))
        #expect(throws: DestinationError.full) { try store.stage(open("big"), run: "R", worker: "w", step: "2") }

        let set = image.mount.appending(path: "Backups/Test")
        #expect(read("Current/S/file", in: set) == "first")
        #expect(try FileManager.default.contentsOfDirectory(atPath: set.appending(path: ".glider/staging/R/w").path).isEmpty)
        try store.flush()
        #expect(try store.freeSpace() > free / 2)
        try publish(staged("small", step: "3", in: store), as: "S/small", in: store)
    }

    @Test func aVolumeThatDisappearsIsALostConnection() throws {
        let image = try DiskImage(in: place.root, megabytes: 40)
        let store = try makeStore(on: image.mount)
        let first = try staged("first", step: "1", in: store)
        try publish(first, as: "S/file", in: store)
        try write(String(repeating: "x", count: 8_000_000), to: place.source.appending(path: "big"))
        var checkpoints = 0
        #expect(throws: DestinationError.connectionLost) {
            try store.stage(open("big"), run: "R", worker: "w", step: "2") {
                checkpoints += 1
                if checkpoints == 3 { try image.detach() }
            }
        }
        let file = try path("S/file")
        let calls: [() throws -> Void] = [
            { _ = try store.look(at: .current(file)) },
            { try store.perform(Move(from: .current(file), to: .versions(run: "R", file), copy: first.destination)) },
            { try store.createFolder(file) },
            { _ = try store.removeFolder(file) },
            { _ = try store.freeSpace() },
            { try store.flush() },
            { try store.confirmClaim() },
        ]
        for call in calls { #expect(throws: DestinationError.connectionLost) { try call() } }
        // Nothing may appear in the local folder that is left.
        #expect(try FileManager.default.contentsOfDirectory(atPath: image.mount.path).isEmpty)

        try image.attach()
        let again = try DestinationStore.open(at: address(image.mount), expecting: store.backupSet.id, avoiding: [])
        #expect(try again.claim(as: mac)?.writer == mac)
        #expect(try again.look(at: .current(file))?.copy == first.destination)
    }

    @Test func worksOnExFATAndReportsWhatItCannotKeep() throws {
        let image = try DiskImage(in: place.root, fileSystem: "ExFAT", megabytes: 40)
        let store = try makeStore(on: image.mount)
        let file = try path("S/file")
        let url = place.source.appending(path: "file")
        try write("text", to: url)
        chmod(url.path, 0o640)
        let copy = try store.stage(open("file"), run: "R", worker: "w", step: "1")
        #expect(copy.losses.isEmpty)
        #expect(store.losesPermissions)
        try publish(copy, as: "S/file", in: store)
        // Without exclusive rename, the name must still be protected.
        let second = try staged("other", step: "2", in: store)
        #expect(throws: DestinationError.nameTaken(.current(file), by: "file")) { try publish(second, as: "S/file", in: store) }
        try store.perform(Move(from: .current(file), to: .versions(run: "R", file), copy: copy.destination))
        #expect(read("Versions/R/S/file", in: image.mount.appending(path: "Backups/Test")) == "text")
    }

    // MARK: Servers

    /// What the store asks of a simulated server, in order.
    private final class Requests: Sendable {
        private let list = Mutex<[(OpenFolder.Simulation.Request, RelativePath)]>([])
        func add(_ request: OpenFolder.Simulation.Request, _ path: RelativePath) { list.withLock { $0.append((request, path)) } }
        /// Returns what came in since the last call.
        func take() -> [(request: OpenFolder.Simulation.Request, path: RelativePath)] {
            list.withLock { list in
                defer { list = [] }
                return list.map { ($0.0, $0.1) }
            }
        }
    }

    @Test func aServerThatTouchesFilesAfterwardsDoesNotChangeTheirTime() throws {
        let requests = Requests(), set = place.set
        let store = try makeStore(simulation: .init { request, path in
            requests.add(request, path)
            // The real server does this up to two seconds after closing, unless the time was set after that.
            if request == .close { utimes(set.appending(path: path.description).path, nil) }
            return request == .renameExclusively ? ENOTSUP : nil
        })
        try store.createFolder(path("S"))
        let time = Date(timeIntervalSince1970: 1_600_000_000)
        func copy(_ name: String) throws -> [OpenFolder.Simulation.Request] {
            _ = requests.take()
            let copy = try store.stage(open("file"), run: "R", worker: "w", step: name)
            #expect(copy.losses.isEmpty)
            #expect(copy.destination.modifiedNanoseconds == 1_600_000_000_000_000_000)
            try publish(copy, as: "S/\(name)", in: store)
            return requests.take().map(\.request)
        }
        try write("text", to: place.source.appending(path: "file"), modified: time)
        // Asked once, when the backup set was created, and never again for a file.
        #expect(requests.take().filter { $0.request == .renameExclusively }.count == 1)
        _ = try copy("1")
        #expect(try copy("2") == [.create, .uncache, .flush, .close, .setAttributes, .look, .look, .rename])
        #expect(setxattr(place.source.appending(path: "file").path, "org.glider.test", "v", 1, 0, 0) == 0)
        #expect(try copy("3") == [.create, .uncache, .flush, .close, .open, .setAttributes, .look, .look, .rename])

        try write("foreign", to: set.appending(path: "Current/S/4"))
        #expect(throws: DestinationError.nameTaken(.current(try path("S/4")), by: "4")) { try copy("4") }
        #expect(read("Current/S/4") == "foreign")
    }

    @Test func aShareThatCannotFlushTheVolumeFlushesAMarker() throws {
        let store = try makeStore(simulation: .init { request, _ in request == .flushVolume ? ENOTSUP : nil })
        #expect(read(".glider/flush") == "\n")
        try store.flush()
        #expect(read(".glider/flush") == "\n")
    }

    @Test func aFailedFlushLeavesNoSetBehind() throws {
        #expect(throws: DestinationError.failed(nil, errno: EPERM)) {
            try makeStore(simulation: .init { request, _ in request == .flushVolume ? EPERM : nil })
        }
        #expect(try DestinationStore.find(at: address()) == nil)
        _ = try makeStore()
    }

    @Test func aFileThatTheServerCannotStoreIsNotStaged() throws {
        let store = try makeStore(simulation: .init { request, _ in request == .flush ? ENOSPC : nil })
        #expect(throws: DestinationError.full) { try staged("text", in: store) }
        #expect(try names(in: ".glider/staging/R/w").isEmpty)
    }

    @Test func permissionsAreNotSentToAVolumeThatLosesThem() throws {
        let image = try DiskImage(in: place.root, fileSystem: "ExFAT", megabytes: 40)
        let store = try makeStore(on: image.mount)
        #expect(!store.losesPermissions)
        for step in ["1", "2"] {
            let copy = try staged("text", step: step, in: store)
            #expect(copy.losses.isEmpty)
            #expect(store.losesPermissions)
        }
    }

    /// A stand-in for an SMB share after someone listed its folders: it finds names only in the system's form.
    private func makeListedShare() throws -> DestinationStore {
        try makeStore(simulation: .init { request, path in
            if request == .renameExclusively { return ENOTSUP }
            return path == path.inSystemForm ? nil : ENOENT
        })
    }

    @Test(arguments: ["\u{FC}ber/\u{E9}", "u\u{308}ber/e\u{301}", "\u{D55C}\u{AE00}/\u{304C}", "\u{212B}/\u{2126}", "\u{2241}/\u{F900}"])
    func findsAccentedCopiesOnAShareAfterAListing(_ name: String) throws {
        let store = try makeListedShare()
        let target = DestinationPlace.current(try path("S/\(name)")), archived = DestinationPlace.versions(run: "R", try path("S/\(name)"))
        let first = try staged("old", step: "1", in: store)
        try store.perform(Move(from: first.place, to: target, copy: first.destination))
        // Stored in the form that a listing returns.
        #expect(read("Current/S/" + name.inSystemForm) == "old")
        #expect(try names(in: "Current/S").map { Array($0.utf8) } == [Array(name.inSystemForm.split(separator: "/")[0].utf8)])
        #expect(try store.look(at: target)?.copy == first.destination)
        #expect(try store.holds(first, at: target))

        let second = try staged("newer", step: "2", in: store)
        #expect(throws: DestinationError.self) { try store.perform(Move(from: second.place, to: target, copy: second.destination)) }
        #expect(read("Current/S/" + name.inSystemForm) == "old")
        try store.perform(Move(from: target, to: archived, copy: first.destination))
        try store.perform(Move(from: second.place, to: target, copy: second.destination))
        #expect(try store.look(at: archived)?.copy == first.destination)
        #expect(try store.holds(second, at: target))
    }

    @Test func localVolumesGetTheOriginalBytes() throws {
        let store = try makeStore()
        try publish(staged("text", in: store), as: "S/\u{E9}", in: store)
        #expect(try names(in: "Current/S").map { Array($0.utf8) } == [Array("\u{E9}".utf8)])
    }

    @Test func aForeignFileInTheOtherFormIsStillTaken() throws {
        let store = try makeListedShare()
        try write("foreign", to: place.destination.appending(path: "Backups/Test/Current/S/e\u{301}"))
        let error = try #require(throws: DestinationError.self) { try publish(staged("mine", in: store), as: "S/\u{E9}", in: store) }
        guard case .nameTaken(.current(try path("S/\u{E9}")), _) = error else { Issue.record("\(error)"); return }
        #expect(read("Current/S/e\u{301}") == "foreign")
    }

    @Test func refusesNamesAServerWouldChange() throws {
        let server = try makeStore(simulation: .init { _, _ in nil })
        let reserved = ["CON", "aux.txt", "Com1.tar.gz", "sub/nul/file", "lpt9", "a\u{F022}b"]
        for name in reserved {
            let target = DestinationPlace.current(try path("S/\(name)"))
            #expect(throws: DestinationError.nameReserved(target)) { try server.path(target) }
        }
        for name in ["console", "com0", "a.con", "COM10", "nul-1", "a:b", "trailing. "] { try server.path(.current(path("S/\(name)"))) }
        let long = DestinationPlace.current(try path("S/" + String(repeating: "\u{E9}", count: 128)))
        #expect(throws: DestinationError.nameTooLong(long)) { try server.path(long) }
        // Within the limit, though the form that is sent has 381 bytes.
        try server.path(.current(path("S/" + String(repeating: "\u{E9}", count: 127))))
        // 171 bytes, sent as 513.
        let hangul = DestinationPlace.current(try path("S/" + String(repeating: "\u{D55C}", count: 57)))
        #expect(throws: DestinationError.nameTooLong(hangul)) { try server.path(hangul) }

        try FileManager.default.removeItem(at: place.destination.appending(path: "Backups"))
        let local = try makeStore()
        try publish(staged("text", in: local), as: "S/CON", in: local)
        #expect(read("Current/S/CON") == "text")
    }

    @Test func toleratesOnlyCoarserTimes() {
        let time: Int64 = 1_700_000_001_234_567_800
        func matches(_ found: Int64) -> Bool {
            FoundItem(kind: .file, copy: .init(size: 1, modifiedNanoseconds: found))
                .matches(.init(size: 1, modifiedNanoseconds: time))
        }
        #expect(matches(time))
        #expect(matches(1_700_000_001_000_000_000))   // whole seconds
        #expect(matches(1_700_000_002_000_000_000))   // two seconds, rounded up
        #expect(matches(time + 99))
        #expect(!matches(time + 100))
        #expect(!matches(time - 1))
        #expect(!matches(1_700_000_004_000_000_000))
    }

    @Test func parallelCallsShareNewFolders() async throws {
        let store = try makeStore()
        try write("text", to: place.source.appending(path: "file"))
        let source = ScanSource(name: try path("S"), url: place.source)
        let pool = IOThreadPool(name: "test", threads: 8)
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<200 {
                group.addTask {
                    try await pool.run { job in
                        let copy = try store.stage(
                            SourceFile(RelativePath("S/file"), in: source), run: "R", worker: "w", step: "\(index)", checkpoint: job.checkpoint)
                        let target = try RelativePath("S/a/\(index % 5)/b/\(index)")
                        try store.perform(Move(from: copy.place, to: .current(target), copy: copy.destination))
                    }
                }
            }
            try await group.waitForAll()
        }
        #expect(try names(in: "Current/S/a/3/b").count == 40)
    }
}

