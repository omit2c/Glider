import Foundation
import Testing
@testable import GliderEngine

/// XMP files next to the photos.
@Suite(.timeLimit(.minutes(2))) struct PhotoSidecarTests {
    private typealias Item = FakePhotoLibrary.Item

    private let backup: BackupFixture
    private let library: FakePhotoLibrary
    private let folder = "Photos/2024/2024-07/"

    init() throws {
        backup = try BackupFixture(.mirror)
        backup.saved.sources = [.init(photos: PhotoSettings())]
        backup.saved.photos?.writesSidecars = true
        library = try FakePhotoLibrary(file: backup.photoFile)
        try library.change { state in
            state.items["live"] = item(.init(.photo, "IMG_1.HEIC", "live"), .init(.pairedVideo, "IMG_1.MOV", "movie"))
            state.items["raw"] = item(.init(.photo, "IMG_2.DNG", "raw"), .init(.alternatePhoto, "IMG_2.JPG", "jpeg"))
        }
    }

    private func item(_ files: Item.File...) -> Item {
        var item = Item(files, created: Date(timeIntervalSince1970: 1_721_000_000))
        item.secondsFromGMT = 7_200
        return item
    }

    /// No approval, so every question would stop it.
    private func run() async -> RunReport { await backup.photoCoordinator(library, nil).run() }

    private func files(in place: String = "Current") throws -> [String: String] {
        try backup.contents(of: backup.set.appending(path: place)).filter { $0.value != "folder" && !$0.key.hasPrefix("Library/") }
    }

    private func sidecars(in place: String = "Current") throws -> [String] { try files(in: place).keys.filter { $0.hasSuffix(".xmp") }.sorted() }

    private func text(_ name: String) throws -> String {
        try String(contentsOf: backup.set.appending(path: "Current/\(folder)\(name)"), encoding: .utf8)
    }

    // MARK: Contents

    /// The value of every element, by its name, as an XML parser reads it.
    private func values(_ item: PhotoItem) throws -> [String: [String]] {
        final class Reader: NSObject, XMLParserDelegate {
            var names: [String] = [], found: [String: [String]] = [:], text = ""
            func parser(_: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
                names.append(name)
                text = ""
            }
            func parser(_: XMLParser, foundCharacters characters: String) { text += characters }
            func parser(_: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
                if let property = names.last(where: { !$0.hasPrefix("rdf:") }), names.last == name,
                   !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { found[property, default: []].append(text) }
                text = ""
                names.removeLast()
            }
        }
        let parser = try XMLParser(data: #require(PhotoSidecar.contents(of: item))), reader = Reader()
        parser.delegate = reader
        #expect(parser.parse(), "\(String(describing: parser.parserError))")
        return reader.found
    }

    @Test func saysWhatPhotosShows() throws {
        var item = PhotoItem(id: "a", created: Date(timeIntervalSince1970: 1_721_000_000.25), files: [])
        (item.secondsFromGMT, item.isFavorite) = (-12_600, true)
        (item.latitude, item.longitude) = (48.142_386_7, -0.5)
        (item.caption, item.keywords) = ("Sea & <sand> \"now\"\u{1}\nand later", ["sun", "R&D"])
        let found = try values(item)
        #expect(found["exif:DateTimeOriginal"] == ["2024-07-14T20:03:20.250-03:30"] && found["photoshop:DateCreated"] == found["exif:DateTimeOriginal"])
        #expect(found["exif:GPSLatitude"] == ["48,8.543202N"] && found["exif:GPSLongitude"] == ["0,30.000000W"])
        #expect(found["dc:description"] == ["Sea & <sand> \"now\"\nand later"] && found["tiff:ImageDescription"] == found["dc:description"])
        #expect(found["dc:subject"] == ["R&D", "sun"] && found["digiKam:TagsList"] == ["R&D", "sun"])
        #expect(found["xmp:Rating"] == ["5"])
    }

    @Test func leavesOutWhatNobodyKnows() throws {
        var item = PhotoItem(id: "a", created: Date(timeIntervalSince1970: 1_721_000_000), files: [])
        // A guess would hide the right time inside the file.
        #expect(PhotoSidecar.contents(of: item) == nil)
        item.caption = " \u{2}"
        #expect(PhotoSidecar.contents(of: item) == nil)
        item.secondsFromGMT = 0
        #expect(try values(item) == ["exif:DateTimeOriginal": ["2024-07-14T23:33:20Z"], "photoshop:DateCreated": ["2024-07-14T23:33:20Z"]])
        // The time of a place before there were time zones.
        item.secondsFromGMT = 3_208
        #expect(try values(item)["exif:DateTimeOriginal"] == ["2024-07-15T00:26:20+00:53"])
        item.created = Date(timeIntervalSince1970: 1e15)
        #expect(PhotoSidecar.contents(of: item) == nil)
    }

    @Test func theSettingIsOffAtFirst() throws {
        var settings = PhotoSettings()
        #expect(try !settings.writesSidecars && !String(decoding: JSONEncoder().encode(settings), as: UTF8.self).contains("sidecars"))
        settings.writesSidecars = true
        #expect(try JSONDecoder().decode(PhotoSettings.self, from: JSONEncoder().encode(settings)).writesSidecars)
    }

    // MARK: Backups

    @Test func eachPictureGetsOneAndOnlyChangesAreWritten() async throws {
        let first = await run()
        #expect(first.status == .complete, "\(first.omissions) \(String(describing: first.failure))")
        #expect(first.photos == PhotoProgress(items: 2, backedUp: 2))
        // None for the movie, which belongs to the photo.
        #expect(try sidecars() == ["IMG_1.HEIC.xmp", "IMG_2.DNG.xmp", "IMG_2.JPG.xmp"].map { folder + $0 })
        #expect(await run().copied.files == 0)

        _ = library.takeReads()
        try library.change { $0.items["live"]!.caption = "At the sea" }
        let second = await run()
        #expect(second.status == .complete && library.takeReads().isEmpty)
        // The file and the list of items.
        #expect(second.copied.files == 2)
        #expect(try text("IMG_1.HEIC.xmp").contains("At the sea") && !text("IMG_2.JPG.xmp").contains("sea"))
        #expect(try text("IMG_1.HEIC") == "live")
        #expect(await IntegrityCheck(try backup.location()).run().problems.isEmpty)
    }

    @Test func theyFollowTheirPhoto() async throws {
        backup.saved.photos?.hidden = .separate
        #expect(await run().status == .complete)
        try library.change { state in
            state.items["live"]!.isHidden = true
            state.items["live"]!.caption = "Secret"
            state.items["raw"]!.files.append(.init(.editedPhoto, "Edit.jpg", "edited"))
            state.items["raw"]!.adjusted = Date(timeIntervalSince1970: 1_722_000_000)
        }
        #expect(await run().status == .complete)
        let raw = ["IMG_2.DNG.xmp", "IMG_2.JPG.xmp"].map { folder + $0 }
        #expect(try sidecars() == raw + [folder + "IMG_2_edited.jpg.xmp", "Photos/Hidden/2024/2024-07/IMG_1.HEIC.xmp"])
        // The edit is reverted, and the other photo is deleted.
        try library.change { state in
            state.items["raw"]!.files.removeLast()
            state.items["raw"]!.adjusted = nil
        }
        try library.delete("live")
        #expect(await run().status == .complete)
        #expect(try sidecars() == raw)
    }

    @Test func turningThemOnAndOffNeedsNoConfirmation() async throws {
        backup.saved.strategy = .versioned
        backup.saved.photos?.writesSidecars = false
        try library.change { state in for number in 10..<60 { state.items["\(number)"] = item(.init(.photo, "IMG_\(number).HEIC", "\(number)")) } }
        #expect(await run().status == .complete)
        #expect(try sidecars().isEmpty)
        let pictures = try files()

        backup.saved.photos?.writesSidecars = true
        #expect(await run().status == .complete)
        #expect(try sidecars().count == 53)
        // All of them change at once.
        try library.change { state in for id in state.items.keys { state.items[id]!.isFavorite = true } }
        let changed = await run()
        #expect(changed.status == .complete && changed.held.isEmpty)
        #expect(try sidecars().allSatisfy { try text(String($0.dropFirst(folder.count))).contains("<xmp:Rating>5<") })

        backup.saved.photos?.writesSidecars = false
        let last = await run()
        #expect(last.status == .complete && last.held.isEmpty)
        #expect(try files() == pictures)
        #expect(try sidecars(in: "Deleted").count == 53)
    }

    /// They must not make a loss of photos look smaller either.
    @Test func theLimitsCountPhotosOnly() async throws {
        try library.change { state in for number in 100..<300 { state.items["\(number)"] = item(.init(.photo, "IMG_\(number).HEIC", "\(number)")) } }
        #expect(await run().status == .complete)
        let before = try files()
        // 21 of about 206 files are above 10 percent, but not of twice as many.
        try library.change { state in
            for number in 100..<121 { state.items["\(number)"] = nil; state.deleted.append("\(number)") }
        }
        let report = await run()
        #expect(report.held.values.first?.affected == 21)
        #expect(try files() == before)
    }

    @Test func whatIsLeftOutHasNone() async throws {
        backup.saved.photos?.exclusions.raw = .duplicates
        #expect(await run().status == .complete)
        #expect(try sidecars() == ["IMG_1.HEIC.xmp", "IMG_2.JPG.xmp"].map { folder + $0 })
        // From before the exclusion, they go together.
        backup.saved.photos?.exclusions.raw = nil
        #expect(await run().status == .complete)
        let exclusions = PhotoExclusions(raw: .duplicates), left = try await backup.catalog().files(leftOutBy: exclusions)
        #expect(Set(left.map(\.description)).isSuperset(of: [folder + "IMG_2.DNG", folder + "IMG_2.DNG.xmp"]))
        #expect(!left.contains { $0.description.contains("IMG_2.JPG") || $0.description.contains("IMG_1") })
    }

    /// Some viewers write into these files if they may.
    @Test func whatAViewerHasWrittenStays() async throws {
        #expect(await run().status == .complete)
        try Data("stars".utf8).write(to: backup.set.appending(path: "Current/\(folder)IMG_1.HEIC.xmp"))
        try library.change { $0.items["live"]!.caption = "At the sea" }
        let report = await run()
        #expect(report.omissions.map(\.reason) == [.destinationChanged])
        #expect(try text("IMG_1.HEIC.xmp") == "stars")
    }

    @Test func aCrashLosesNothing() async throws {
        try await backup.runUntilKilled(at: "published:4")
        let library = try FakePhotoLibrary(file: backup.photoFile)
        #expect(await backup.photoCoordinator(library).run().status == .complete)
        #expect(try sidecars().count == 3)
    }

    @Test func theListAndARestoreKnowThem() async throws {
        #expect(await run().status == .complete)
        let list = try String(contentsOf: backup.set.appending(path: "Current/Library/items.json"), encoding: .utf8)
        #expect(list.contains(#""path":"\#(folder)IMG_1.HEIC.xmp""#) && list.contains(#""type":"metadata""#))
        let files = try await backup.catalog().photoFiles(with: RelativePath(folder + "IMG_1.HEIC"))
        #expect(files.map(\.description).contains(folder + "IMG_1.HEIC.xmp"))
    }
}
