import Foundation
import Synchronization
import Testing
@testable import GliderEngine

/// Folders for albums, and photos in shared albums.
@Suite(.timeLimit(.minutes(2))) struct AlbumTests {
    private typealias Item = FakePhotoLibrary.Item

    private let backup: BackupFixture
    private let library: FakePhotoLibrary

    init() throws {
        backup = try BackupFixture(.versioned)
        backup.saved.sources = [.init(photos: PhotoSettings(albums: .folders))]
        library = try FakePhotoLibrary(file: backup.photoFile)
    }

    private func day(_ number: Double) -> Date { Date(timeIntervalSince1970: 1_719_831_600 + number * 86_400) }

    private func photo(_ name: String, _ text: String, on number: Double = 0) -> Item {
        var item = Item([.init(.photo, name, text)], created: day(number))
        item.secondsFromGMT = 3_600
        return item
    }

    private func use(_ settings: PhotoSettings) { backup.saved.sources = [.init(id: backup.saved.sources[0].id, photos: settings)] }

    private func run(_ approval: Approval? = Approval(affected: 100), hook: @escaping @Sendable (RunPoint) throws -> Void = { _ in }) async -> RunReport {
        await backup.photoCoordinator(library, approval, hook: hook).run()
    }

    private var current: URL { backup.set.appending(path: "Current") }

    private func files(_ folder: String) throws -> [String: String] {
        let url = current.appending(path: folder)
        guard FileManager.default.fileExists(atPath: url.path) else { return [:] }
        return try backup.contents(of: url).filter { $0.value != "folder" }.mapValues { String($0.dropFirst(5)) }
    }

    private func folders(_ folder: String) throws -> Set<String> { try Set(backup.contents(of: current.appending(path: folder)).filter { $0.value == "folder" }.keys) }

    /// Three photos in two albums. One is a Live Photo with an edit.
    private func fill() throws {
        try library.change { state in
            state.items["a"] = photo("IMG_1.HEIC", "a")
            state.items["a"]!.files += [
                .init(.pairedVideo, "IMG_1.MOV", "a movie"), .init(.editedPhoto, "FullSizeRender.jpg", "a edited"), .init(.editSteps, "Adjustments.plist", "steps"),
            ]
            state.items["a"]!.adjusted = day(5)
            state.items["b"] = photo("IMG_1.HEIC", "b", on: 40)
            state.items["c"] = photo("IMG_3.HEIC", "c")
            state.albums = [.init("Sea", in: ["Holidays", "2024"], items: ["b", "a"]), .init("Best: of", items: ["a", "c"]), .init("Empty", items: [])]
        }
    }

    // MARK: Folders

    @Test func everyAlbumGetsAFolder() async throws {
        try fill()
        let report = await run()
        #expect(report.status == .complete)
        #expect(report.albums == AlbumReport(albums: 2, copied: 5 + 1, left: 0, isFinished: true))
        let found = try files("Albums")
        #expect(found.filter { $0.key.hasPrefix("Best_ of/") } == ["Best_ of/IMG_1.jpg": "a edited", "Best_ of/IMG_1.MOV": "a movie", "Best_ of/IMG_3.HEIC": "c"])
        // Both are called IMG_1. The older one keeps the name, and nobody can take the movie for part of the other.
        #expect(found["Holidays/2024/Sea/IMG_1.jpg"] == "a edited" && found["Holidays/2024/Sea/IMG_1.MOV"] == "a movie")
        let other = try #require(found.first { $0.value == "b" }?.key)
        #expect(other.wholeMatch(of: /Holidays\/2024\/Sea\/IMG_1_[0-9A-Z]{6}\.HEIC/) != nil && found.count == 6)
        #expect(try backup.contents(of: backup.set.appending(path: ".glider/staging")).isEmpty)

        // They are no part of the backup, and nothing is made twice.
        let date = try FileManager.default.attributesOfItem(atPath: current.appending(path: "Albums/Best_ of/IMG_3.HEIC").path)
        #expect(date[.modificationDate] as? Date == day(0))
        #expect(try await backup.catalog().sources().map(\.folderName).contains("Albums") == false)
        _ = library.takeReads()
        #expect(await run().albums == AlbumReport(albums: 2, isFinished: true))
        #expect(library.takeReads().isEmpty)
        #expect(try files("Albums") == found)
    }

    @Test func foldersFollowTheAlbums() async throws {
        try fill()
        #expect(await run().status == .complete)
        let photos = try files("Photos")
        // A new name costs no copies.
        try library.change { state in
            state.albums[0].name = "Lake"
            state.albums[0].folders = ["Trips"]
            state.albums[1].items = ["c"]
        }
        #expect(await run().albums == AlbumReport(albums: 2, copied: 0, isFinished: true))
        #expect(try files("Albums/Trips/Lake").count == 3 && files("Albums").count == 4)
        #expect(try folders("Albums") == ["Trips", "Trips/Lake", "Best_ of"])
        #expect(try files("Photos") == photos)

        // Another edit, and an edit that was taken back.
        try library.change { state in
            state.items["a"]!.files[2].contents = Data("a edited again".utf8)
            state.items["a"]!.adjusted = day(9)
        }
        #expect(await run().albums?.copied == 1)
        #expect(try files("Albums/Trips/Lake")["IMG_1.jpg"] == "a edited again")
        try library.change { state in
            state.items["a"]!.files.removeSubrange(2...)
            state.items["a"]!.adjusted = nil
        }
        #expect(await run().status == .complete)
        let lake = try files("Albums/Trips/Lake")
        #expect(lake["IMG_1.HEIC"] == "a" && lake["IMG_1.MOV"] == "a movie" && lake.count == 3)

        try library.delete("b")
        #expect(await run().status == .complete)
        #expect(try files("Albums/Trips/Lake").count == 2)

        use(PhotoSettings(albums: .list))
        #expect(await run().albums == AlbumReport(isFinished: true))
        #expect(!FileManager.default.fileExists(atPath: current.appending(path: "Albums").path))
        #expect(try await backup.catalog().albumCopies().isEmpty)
        #expect(await run().albums == nil)
    }

    @Test func whatOthersPutThereStays() async throws {
        try library.change { state in
            for id in ["a", "b", "c"] { state.items[id] = photo("\(id).HEIC", id) }
            state.albums = [.init("Sea", items: ["a", "b"])]
        }
        let sea = current.appending(path: "Albums/Sea")
        #expect(await run().status == .complete)
        try Data("mine".utf8).write(to: sea.appending(path: "c.HEIC"))
        try Data("a, but painted over".utf8).write(to: sea.appending(path: "a.HEIC"))
        // Has the right contents, so it may as well be the copy of Glider.
        try FileManager.default.removeItem(at: sea.appending(path: "b.HEIC"))
        try library.change { $0.albums[0].items = ["c", "b"] }
        #expect(await run().albums?.left == 0)
        var found = try files("Albums/Sea")
        #expect(found["c.HEIC"] == "mine" && found["a.HEIC"] == "a, but painted over" && found["b.HEIC"] == "b")
        #expect(found.values.sorted() == ["a, but painted over", "b", "c", "mine"])

        try library.change { $0.albums = [] }
        #expect(await run().status == .complete)
        found = try files("Albums/Sea")
        #expect(found.values.sorted() == ["a, but painted over", "mine"])
    }

    @Test(arguments: ["albumCopied:1", "albumCopied:3", "finished:1"]) func aCrashLeavesNothingTwice(point: String) async throws {
        try fill()
        try await backup.runUntilKilled(at: point)
        // The backup was complete already.
        #expect(try await backup.catalog().latestRun()?.status == .complete)
        #expect(await run().albums?.left == 0)
        #expect(try files("Albums").count == 6)
        use(PhotoSettings(albums: .list))
        #expect(await run().status == .complete)
        #expect(!FileManager.default.fileExists(atPath: current.appending(path: "Albums").path))
    }

    @Test func aCrashDuringMovesLosesNoCopies() async throws {
        try fill()
        #expect(await run().status == .complete)
        try library.change { $0.albums[0].name = "Lake" }
        try await backup.runUntilKilled(at: "albumCopied:1")
        #expect(await run().albums == AlbumReport(albums: 2, isFinished: true))
        #expect(try files("Albums/Holidays/2024/Lake").count == 3 && files("Albums").count == 6)
    }

    @Test func aCopyThatCannotGoStaysKnown() async throws {
        try fill()
        #expect(await run().status == .complete)
        let copy = current.appending(path: "Albums/Best_ of/IMG_1.jpg")
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: copy.path)
        try library.change { state in
            state.items["a"]!.files[2].contents = Data("a edited again".utf8)
            state.items["a"]!.adjusted = day(9)
        }
        #expect(await run().albums == AlbumReport(albums: 2, copied: 1, left: 1, isFinished: true))
        try FileManager.default.setAttributes([.immutable: false], ofItemAtPath: copy.path)
        #expect(await run().albums == AlbumReport(albums: 2, copied: 1, isFinished: true))
        #expect(try files("Albums/Best_ of") == ["IMG_1.jpg": "a edited again", "IMG_1.MOV": "a movie", "IMG_3.HEIC": "c"])
    }

    @Test func aStopInBetweenKeepsTheBackup() async throws {
        try fill()
        let task = Mutex<Task<RunReport, Never>?>(nil)
        let report = await withCheckedContinuation { (continuation: CheckedContinuation<RunReport, Never>) in
            let run = Task { await run { if case .albumCopied = $0 { task.withLock { $0?.cancel() } } } }
            task.withLock { $0 = run }
            Task { continuation.resume(returning: await run.value) }
        }
        #expect(report.status == .complete)
        #expect(await run().albums?.left == 0)
        #expect(try files("Albums").count == 6)
    }

    @Test func aDamagedCopyDoesNotSpread() async throws {
        let image = try DiskImage(in: backup.root, fileSystem: "HFS+")
        backup.saved.destination = FolderReference(bookmark: Data(), lastKnownPath: image.mount.path)
        try library.change { state in
            state.items["a"] = photo("a.HEIC", "good")
            state.items["b"] = photo("b.HEIC", "b")
        }
        #expect(await run().status == .complete)
        let copy = current.appending(path: "Photos/2024/2024-07/a.HEIC")
        try Data("evil".utf8).write(to: copy)
        try FileManager.default.setAttributes([.modificationDate: day(0)], ofItemAtPath: copy.path)
        try library.change { $0.albums = [.init("Sea", items: ["a", "b"])] }
        #expect(await run().albums == AlbumReport(albums: 1, copied: 1, left: 1, isFinished: true))
        #expect(try files("Albums") == ["Sea/b.HEIC": "b"])
        let use = try await backup.catalog().storageUse()
        #expect(use.folders.first { $0.path == AlbumFolders.name }?.totals.current == .init(files: 1, bytes: 1))
        #expect(try await backup.catalog().storageTotals() == use.totals)
    }

    @Test func photosComeBeforeTheirAlbums() async throws {
        let image = try DiskImage(in: backup.root, fileSystem: "HFS+", megabytes: 20)
        backup.saved.destination = FolderReference(bookmark: Data(), lastKnownPath: image.mount.path)
        try library.change { state in
            state.items["a"] = photo("a.HEIC", String(repeating: "x", count: 12_000_000))
            state.albums = [.init("Sea", items: ["a"])]
        }
        let report = await run()
        #expect(report.status == .complete)
        #expect(report.albums?.left == 1 && report.albums?.copied == 0 && (report.albums?.missingSpace ?? 0) > 0)
        #expect(try files("Photos").count == 1 && files("Albums").isEmpty)
    }

    @Test func albumsMakeRoomForNewPhotos() async throws {
        let image = try DiskImage(in: backup.root, fileSystem: "HFS+", megabytes: 20)
        backup.saved.destination = FolderReference(bookmark: Data(), lastKnownPath: image.mount.path)
        try library.change { state in
            state.items["a"] = photo("a.HEIC", String(repeating: "x", count: 5_000_000))
            state.albums = [.init("Sea", items: ["a"])]
        }
        #expect(await run().albums?.copied == 1)
        try library.change { $0.items["b"] = photo("b.HEIC", String(repeating: "y", count: 11_000_000)) }
        let report = await run()
        #expect(report.status == .complete && (report.albums?.missingSpace ?? 0) > 0)
        #expect(try files("Photos").count == 2 && files("Albums").isEmpty)
    }

    @Test func albumsWithTheSameNameStayApart() throws {
        func album(_ id: String, _ name: String, in folders: [String] = []) -> AlbumFolders.Album {
            let version = Catalog.Version(path: try! RelativePath("x"), facts: .ofPhoto(size: 1, modified: nil, created: nil), sha256: [], linkTarget: nil, attributesSHA256: nil, destination: nil)
            let file = AlbumFolders.File(source: try! RelativePath("Photos/x"), version: version, ending: "x")
            return .init(album: .init(id: id, name: name, folders: folders, items: []), photos: [.init(id: "x", stem: "x", files: [file])])
        }
        let albums = [album("1", "Sea"), album("2", "sea"), album("3", "Deep", in: ["SEA"]), album("4", "../.."), album("5", "")]
        let found = AlbumFolders.folders(for: albums).map { "\($0.folder)" }
        // "SEA" is a folder, so no album may use that name.
        #expect(found[0].hasPrefix("Albums/Sea_") && found[1].hasPrefix("Albums/sea_") && found[2] == "Albums/SEA/Deep" && found[4] == "Albums/Album")
        #expect(found.allSatisfy { !$0.contains("..") } && found[3].split(separator: "/").count == 2)
        #expect(AlbumFolders.folders(for: albums.reversed()).map { "\($0.folder)" } == found)
        let spelled = AlbumFolders.folders(for: [album("1", "Sea")], [try RelativePath("Albums"), try RelativePath("Albums/SEA")])
        #expect("\(spelled[0].folder)" == "Albums/SEA")
    }

    // MARK: Shared albums

    private func share(_ id: String, _ name: String, in album: String, _ text: String? = nil) throws {
        try library.change { state in
            var item = photo(name, text ?? id)
            item.sharedAlbum = album
            // As Photos does it.
            item.files[0].isSizeKnown = false
            state.items[id] = item
        }
    }

    @Test func sharedAlbumsAreLeftOutAtFirst() async throws {
        try library.change { state in
            state.items["a"] = photo("a.HEIC", "a")
            state.sharedAlbums = ["s": "Family"]
        }
        try share("x", "IMG_1.JPG", in: "s")
        #expect(await run().photos == PhotoProgress(items: 1, backedUp: 1))
        #expect(!FileManager.default.fileExists(atPath: current.appending(path: "Shared Albums").path))
        let album = try String(contentsOf: current.appending(path: "Library/albums.json"), encoding: .utf8)
        #expect(!album.contains("Family"))
    }

    @Test func aSharedAlbumKeepsItsFolder() async throws {
        use(PhotoSettings(albums: .folders, includesShared: true))
        try library.change { state in
            state.items["a"] = photo("IMG_1.JPG", "a")
            state.sharedAlbums = ["s": "Family", "t": "Family"]
        }
        try share("x", "IMG_1.JPG", in: "s")
        try share("y", "IMG_1.JPG", in: "s")
        try share("z", "IMG_1.JPG", in: "t")
        let report = await run()
        #expect(report.status == .complete && report.photos == PhotoProgress(items: 4, backedUp: 4))
        let first = try files("Shared Albums")
        #expect(first["Family/IMG_1.JPG"] == "x" && first.count == 3)
        let y = try #require(first.first { $0.value == "y" }?.key), z = try #require(first.first { $0.value == "z" }?.key)
        #expect(y.hasPrefix("Family/IMG_1_") && z.hasPrefix("Family_") && z.hasSuffix("/IMG_1.JPG"))
        // They have their folders already.
        #expect(try files("Albums").isEmpty)
        let list = try String(contentsOf: current.appending(path: "Library/albums.json"), encoding: .utf8)
        #expect(list.contains(#""isShared":true"#) && list.contains("Family"))

        // A photo that comes later joins the others, also under a new name of the album.
        _ = library.takeReads()
        try library.change { $0.sharedAlbums["s"] = "All of us" }
        try share("w", "IMG_9.JPG", in: "s")
        #expect(await run().status == .complete)
        #expect(library.takeReads() == ["IMG_9.JPG"])
        #expect(try files("Shared Albums") == first.merging(["Family/IMG_9.JPG": "w"]) { $1 })
    }

    @Test func sharedAlbumsComeAndGo() async throws {
        use(PhotoSettings(includesShared: true))
        try library.change { state in
            state.items["a"] = photo("a.HEIC", "a")
            state.sharedAlbums = ["s": "Family"]
        }
        for number in 0..<5 { try share("s\(number)", "IMG_\(number).JPG", in: "s") }
        #expect(await run(nil).status == .complete)
        let all = try files("Shared Albums")
        #expect(all.count == 5)

        // Turned off in Glider: nothing happens to the copies, and nothing is missing.
        use(PhotoSettings())
        try library.change { $0.items["b"] = photo("b.HEIC", "b") }
        var report = await run(nil)
        #expect(report.status == .complete && report.photos == PhotoProgress(items: 2, backedUp: 2))
        #expect(try files("Shared Albums") == all)
        #expect(try await backup.catalog().missingPhotos().isEmpty)

        // Turned off in Photos: most photos are gone, but it is the same library.
        use(PhotoSettings(includesShared: true))
        let before = try library.items
        try library.change { state in
            state.sharedAlbums = [:]
            state.items = state.items.filter { $0.value.sharedAlbum == nil }
            state.items["c"] = photo("c.HEIC", "c")
        }
        report = await run(nil)
        #expect(report.status == .complete && report.deletionBlocks.isEmpty)
        #expect(try files("Shared Albums") == all && files("Photos").count == 3)
        #expect(try await backup.catalog().missingPhotos().count == 5)

        // And back again, without another copy.
        _ = library.takeReads()
        try library.change { state in
            state.sharedAlbums = ["s": "Family"]
            state.items.merge(before) { $1 }
        }
        #expect(await run(nil).status == .complete)
        #expect(try library.takeReads().isEmpty && files("Shared Albums") == all)
        #expect(try await backup.catalog().missingPhotos().isEmpty)

        // Leaving an album looks like this, too. So only the user can say that something was deleted.
        try library.delete("s1")
        #expect(await run(nil).status == .complete)
        let missing = try await backup.catalog().missingPhotos()
        #expect(try missing.count == 1 && files("Shared Albums") == all)
        #expect(try await backup.catalog().missingPhotos(includesShared: false).isEmpty)
        #expect(await run(Approval(deletedPhotos: Set(missing))).status == .complete)
        #expect(try files("Shared Albums").count == 4)
    }

    @Test func aCatalogWithPhotosIsUpgraded() async throws {
        let url = backup.root.appending(path: "old.sqlite")
        try SQLiteConnection(at: url).execute(Catalog.migrations[..<3].joined() + """
            PRAGMA user_version = 3;
            INSERT INTO photo VALUES (1, 'a', NULL, '2024/2024-07', 'IMG_1', 0, x'');
            INSERT INTO photo_file VALUES (1, 1, 'heic', 0, 0, CAST('2024/2024-07/IMG_1.HEIC' AS BLOB));
            """)
        let catalog = try Catalog(at: url)
        try await catalog.validate()
        let photo = try #require(await catalog.photoRegistry()["a"])
        #expect(photo.area == .photos && photo.files.values.map { "\($0.fullPath)" } == ["Photos/2024/2024-07/IMG_1.HEIC"])
    }
}

extension AlbumReport {
    fileprivate init(albums: Int = 0, copied: Int = 0, left: Int = 0, isFinished: Bool) {
        self.init()
        (self.albums, self.copied, self.left, self.isFinished) = (albums, copied, left, isFinished)
    }
}

extension FakePhotoLibrary {
    fileprivate var items: [String: Item] {
        get throws {
            var all: [String: Item] = [:]
            try change { all = $0.items }
            return all
        }
    }
}
