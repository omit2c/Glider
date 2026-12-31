import Foundation
import Testing
@testable import GliderEngine

@Suite(.timeLimit(.minutes(2))) struct PhotoExclusionTests {
    private typealias Item = FakePhotoLibrary.Item

    // MARK: What is left out

    /// Files as "role.extension:size".
    private func traits(_ files: String..., change: (inout PhotoTraits) -> Void = { _ in }) -> PhotoTraits {
        var traits = PhotoTraits(files: files.map { text in
            let parts = text.split(whereSeparator: { ".:".contains($0) })
            return (.init(role: .init(rawValue: Int(parts[0])!), fileExtension: String(parts[1]), position: 0), parts.count > 2 ? Int64(parts[2]) : nil)
        })
        change(&traits)
        return traits
    }

    private func left(_ exclusions: PhotoExclusions, _ photo: PhotoTraits) -> [String]? {
        switch exclusions.choice(for: photo) {
        case .nothing: []
        case .files(let keys): keys.map { "\($0.role.rawValue).\($0.fileExtension)" }.sorted()
        case .everything: nil
        }
    }

    @Test func kindsLeaveOutWholeItems() {
        let photo = traits("1.heic:10"), live = traits("1.heic", "9.mov", "5.jpg", "10.mov", "7.aae"), video = traits("2.mov", "6.mov")
        #expect(PhotoExclusions().choice(for: video) == .nothing)
        #expect(left(.init(kinds: [.videos]), video) == nil && left(.init(kinds: [.videos]), live) == [])
        #expect(left(.init(kinds: [.livePhotoMovies]), live) == ["10.mov", "9.mov"] && left(.init(kinds: [.livePhotoMovies]), video) == [])
        // Nothing would be left of it, because Photos does not list the photo.
        #expect(left(.init(kinds: [.livePhotoMovies]), traits("9.mov")) == [])
        for (kind, change) in [
            (.hidden, { $0.isHidden = true }), (.screenshots, { $0.isScreenshot = true }), (.unselectedBurstPhotos, { $0.isUnselectedBurstPhoto = true }),
        ] as [(PhotoExclusions.Kind, (inout PhotoTraits) -> Void)] {
            #expect(left(.init(kinds: [kind]), photo) == [])
            #expect(left(.init(kinds: [kind]), traits("1.heic", change: change)) == nil)
            #expect(left(.init(kinds: Set(PhotoExclusions.Kind.allCases).subtracting([kind])), traits("1.heic", change: change)) == [])
        }
    }

    @Test func rawFilesAreLeftOutAloneOrWithTheirPhoto() {
        let pair = traits("1.dng", "4.jpg"), swapped = traits("1.heic", "4.nef"), alone = traits("1.dng", "5.jpg", "7.aae"), live = traits("1.dng", "9.mov")
        #expect(left(.init(raw: .duplicates), pair) == ["1.dng"] && left(.init(raw: .duplicates), swapped) == ["4.nef"])
        #expect(left(.init(raw: .duplicates), alone) == [] && left(.init(raw: .duplicates), live) == [])
        #expect(left(.init(raw: .all), pair) == ["1.dng"] && left(.init(raw: .all), swapped) == ["4.nef"])
        #expect(left(.init(raw: .all), alone) == nil && left(.init(raw: .all), live) == nil && left(.init(raw: .all), traits("1.heic")) == [])
    }

    @Test func sizeAndDataRateNeedToBeKnown() {
        #expect(left(.init(largerThan: 100), traits("1.heic:100", "5.jpg:500")) == [] && left(.init(largerThan: 100), traits("2.mov:101")) == nil)
        #expect(left(.init(largerThan: 100), traits("2.mov")) == [])
        // A minute of ProRes in HD, and of something with half its rate.
        let proRes = "2.mov:1700000000", fast = "2.mov:900000000", exclusions = PhotoExclusions(kinds: [.highDataRate])
        #expect(left(exclusions, traits(proRes) { $0.duration = 60 }) == nil && left(exclusions, traits(fast) { $0.duration = 60 }) == [])
        #expect(left(exclusions, traits(proRes)) == [] && left(exclusions, traits("2.mov") { $0.duration = 60 }) == [])
        // Cut to a tenth. The length of the original is not known then.
        #expect(left(exclusions, traits(fast) { ($0.duration, $0.isEdited) = (6, true) }) == [])
    }

    @Test func settingsAreSavedAndOldOnesStayReadable() throws {
        let old = try JSONDecoder().decode(PhotoSettings.self, from: Data(#"{"albums": "list", "includesShared": false}"#.utf8))
        #expect(old == PhotoSettings() && old.exclusions.isEmpty)
        #expect(try !String(decoding: JSONEncoder().encode(old), as: UTF8.self).contains("exclusions"))
        let new = PhotoSettings(exclusions: .init(kinds: [.videos, .hidden, .highDataRate], raw: .duplicates, largerThan: 5))
        let data = try JSONEncoder().encode(new)
        #expect(try JSONDecoder().decode(PhotoSettings.self, from: data) == new)
        // Two sets with the same contents can have another order.
        #expect(String(decoding: data, as: UTF8.self).contains(#"["hidden","highDataRate","videos"]"#))
        var preset = Preset(name: "x", sources: [.init(photos: new)], destination: .init(bookmark: Data(), lastKnownPath: "/x"), strategy: .mirror)
        #expect(preset.problems.isEmpty)
        preset.photos?.exclusions.largerThan = 0
        #expect(preset.problems == [.invalidPhotoExclusions])
    }

    // MARK: In a backup

    private let backup: BackupFixture
    private let library: FakePhotoLibrary

    init() throws {
        backup = try BackupFixture(.mirror)
        backup.saved.sources = [.init(photos: PhotoSettings())]
        library = try FakePhotoLibrary(file: backup.photoFile)
    }

    private func item(_ files: Item.File..., month: Int = 7, change: (inout Item) -> Void = { _ in }) -> Item {
        // The middle of a month in 2024, so that the time zone does not matter.
        var item = Item(files, created: Date(timeIntervalSince1970: 1_705_320_000 + Double(month - 1) * 30.5 * 86_400))
        change(&item)
        return item
    }

    private func leaveOut(_ exclusions: PhotoExclusions) { backup.saved.photos?.exclusions = exclusions }
    /// No approval, so every question would stop it.
    private func run() async -> RunReport { await backup.photoCoordinator(library, nil).run() }

    private func files() throws -> Set<String> {
        try Set(backup.contents(of: backup.set.appending(path: "Current")).filter { $0.value != "folder" && !$0.key.hasSuffix(".json") }.keys)
    }

    private func list(_ name: String) throws -> [[String: Any]] {
        let data = try Data(contentsOf: backup.set.appending(path: "Current/Library/\(name).json"))
        return try #require((JSONSerialization.jsonObject(with: data) as? [String: Any])?[name] as? [[String: Any]])
    }

    private func fill() throws {
        try library.change { state in
            state.items["photo"] = item(.init(.photo, "IMG_1.HEIC", "photo"))
            state.items["video"] = item(.init(.video, "IMG_2.MOV", "a video", isLocal: false), month: 8) { $0.caption = "Secret" }
            state.items["live"] = item(.init(.photo, "IMG_3.HEIC", "live"), .init(.pairedVideo, "IMG_3.MOV", "movie"))
            state.items["raw"] = item(.init(.photo, "IMG_4.DNG", "raw"), .init(.alternatePhoto, "IMG_4.JPG", "jpeg"))
            state.albums = [.init("All", items: ["photo", "video", "live", "raw"])]
        }
    }

    @Test func whatIsLeftOutIsNeitherCopiedNorMissing() async throws {
        try fill()
        leaveOut(.init(kinds: [.videos, .livePhotoMovies], raw: .duplicates))
        let coordinator = backup.photoCoordinator(library, nil), plan = try await coordinator.preview()
        #expect(coordinator.photos(in: plan) == PhotoCount(items: 3, toCopy: 3, excluded: .init(files: 3, bytes: 7 + 5 + 3)))
        #expect(plan.summary.excludedItems == 3)

        let report = await run()
        #expect(report.status == .complete && report.omissions.isEmpty && report.skipped.isEmpty)
        #expect(report.photos == PhotoProgress(items: 3, backedUp: 3))
        #expect(library.takeReads() == ["IMG_1.HEIC", "IMG_3.HEIC", "IMG_4.JPG"])
        #expect(try files() == ["Photos/2024/2024-07/IMG_1.HEIC", "Photos/2024/2024-07/IMG_3.HEIC", "Photos/2024/2024-07/IMG_4.JPG"])
        // No trace of it, neither an empty folder nor what the user wrote about it.
        #expect(try backup.contents(of: backup.set.appending(path: "Current"))["Photos/2024/2024-08"] == nil)
        #expect(try Set(list("items").compactMap { $0["id"] as? String }) == ["photo", "live", "raw"])
        #expect(try list("albums").first?["items"] as? [String] == ["photo", "live", "raw"])

        // It comes as soon as the user wants it.
        leaveOut(.init())
        #expect(await run().photos == PhotoProgress(items: 4, backedUp: 4))
        #expect(try files().count == 6 && list("items").count == 4)
    }

    @Test(arguments: [Strategy.mirror, .incremental, .versioned])
    func copiesFromBeforeStayUntilTheUserRemovesThem(strategy: Strategy) async throws {
        backup.saved.strategy = strategy
        try fill()
        #expect(await run().status == .complete)
        let all = try files()
        #expect(all.count == 6)

        let exclusions = PhotoExclusions(kinds: [.videos, .livePhotoMovies], raw: .duplicates)
        leaveOut(exclusions)
        let left = try await backup.cleanup().plan(backup.saved.excludedFiles(profiles: []))
        for _ in 0..<2 {
            let report = await run()
            #expect(report.status == .complete && report.deleted.files == 0 && report.held.isEmpty && report.deletionBlocks.isEmpty && report.skipped.isEmpty)
            #expect(report.photos == PhotoProgress(items: 3, backedUp: 3))
        }
        #expect(try files() == all)
        #expect(try await backup.catalog().missingPhotos().isEmpty)

        // The same before and after a backup that knows about the exclusions.
        #expect(left.total == .init(files: 3, bytes: 7 + 5 + 3))
        let report = try await backup.cleanUp(.excludedPhotos(exclusions))
        #expect(report.removed.files == 3 && report.failure == nil)
        let rest: Set = ["Photos/2024/2024-07/IMG_1.HEIC", "Photos/2024/2024-07/IMG_3.HEIC", "Photos/2024/2024-07/IMG_4.JPG"]
        #expect(try files() == rest)
        _ = library.takeReads()
        #expect(await run().status == .complete)
        #expect(try files() == rest && library.takeReads().isEmpty && list("items").count == 3)
        let catalog = try backup.catalog(), photos = try #require(await catalog.sources().first { $0.folderName == "Photos" })
        #expect(try await Set(catalog.copies().filter { $0.sourceID == photos.id }.map { "Photos/\($0.path)" }) == rest)
    }

    @Test func aPhotoThatIsOnlyInTheBackupIsNeverRemoved() async throws {
        backup.saved.strategy = .incremental
        try library.change { state in
            for name in ["deleted", "missing", "here"] { state.items[name] = item(.init(.video, "\(name).MOV", name)) }
            for number in 0..<20 { state.items["\(number)"] = item(.init(.photo, "IMG_\(number).HEIC", "\(number)")) }
        }
        #expect(await run().status == .complete)
        try library.delete("deleted")
        #expect(await run().status == .complete)
        try library.change { state in
            state.library = UUID()
            state.items["missing"] = nil
        }
        leaveOut(.init(kinds: [.videos]))
        #expect(await run().status == .complete)
        #expect(try await backup.cleanUp(backup.saved.excludedFiles(profiles: [])).removed.files == 1)
        let left = try files()
        #expect(left.count == 22 && !left.contains("Photos/2024/2024-07/here.MOV"))
    }

    @Test func aRawFileIsOnlyRemovedIfItsJPEGIsThere() async throws {
        try fill()
        try library.change { state in
            state.refusedItems = ["raw"]
            state.items["raw"]!.files[1].isLocal = false
        }
        #expect(await run().status == .omissions)
        leaveOut(.init(raw: .duplicates))
        #expect(try await backup.cleanup().plan(backup.saved.excludedFiles(profiles: [])).isEmpty)
        try library.change { $0.refusedItems = [] }
        #expect(await run().status == .complete)
        #expect(try await backup.cleanup().plan(backup.saved.excludedFiles(profiles: [])).versions.map(\.path.description) == ["2024/2024-07/IMG_4.DNG"])
    }

    @Test func everythingCanBeLeftOutWithoutAQuestion() async throws {
        try library.change { state in for number in 0..<30 { state.items["\(number)"] = item(.init(.video, "\(number).MOV", "\(number)")) } }
        #expect(await run().status == .complete)
        leaveOut(.init(kinds: [.videos]))
        let report = await run()
        #expect(report.status == .complete && report.held.isEmpty && report.deletionBlocks.isEmpty && report.deleted.files == 0)
        #expect(try files().count == 30)
    }

    /// The movie of an edit is another file then, and the old one must not look like a photo that has disappeared.
    @Test func editsOfWhatIsLeftOutChangeNothing() async throws {
        try library.change { state in
            state.items["live"] = item(
                .init(.photo, "IMG_3.HEIC", "live"), .init(.pairedVideo, "IMG_3.MOV", "movie"), .init(.editedPhoto, "Full.jpg", "edited"),
                .init(.editedPairedVideo, "Full.mov", "edited movie")) { $0.adjusted = Date(timeIntervalSince1970: 1_720_000_000) }
        }
        #expect(await run().status == .complete)
        leaveOut(.init(kinds: [.livePhotoMovies]))
        try library.change { $0.items["live"]!.files[3] = .init(.editedPairedVideo, "Full.mp4", "another movie") }
        let report = await run()
        #expect(report.status == .complete && report.skipped.isEmpty && report.deleted.files == 0)
        #expect(try files().count == 4)
    }

    @Test func anAlbumShowsTheJPEGOfARawPhoto() async throws {
        try fill()
        backup.saved.photos = PhotoSettings(albums: .folders, exclusions: .init(kinds: [.videos], raw: .duplicates))
        #expect(await run().status == .complete)
        let found = try files().filter { $0.hasPrefix("Albums/") }
        #expect(found == ["Albums/All/IMG_1.HEIC", "Albums/All/IMG_3.HEIC", "Albums/All/IMG_3.MOV", "Albums/All/IMG_4.JPG"])
    }
}
