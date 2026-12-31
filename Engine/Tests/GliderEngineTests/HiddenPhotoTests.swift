import Foundation
import Testing
@testable import GliderEngine

/// The folder for photos that are hidden in Photos.
@Suite(.timeLimit(.minutes(2))) struct HiddenPhotoTests {
    private typealias Item = FakePhotoLibrary.Item

    private let backup: BackupFixture
    private let library: FakePhotoLibrary

    init() throws {
        backup = try BackupFixture(.mirror)
        backup.saved.sources = [.init(photos: PhotoSettings())]
        backup.saved.photos?.hidden = .separate
        library = try FakePhotoLibrary(file: backup.photoFile)
        try library.change { state in
            state.items["plain"] = item(.init(.photo, "IMG_1.HEIC", "plain"))
            state.items["secret"] = item(.init(.photo, "IMG_2.HEIC", "secret"), .init(.pairedVideo, "IMG_2.MOV", "secret movie"), .init(.editBasePhoto, "IMG_2.HEIC", "base"))
            state.albums = [.init("All", items: ["plain", "secret"])]
        }
    }

    private func item(_ files: Item.File...) -> Item { Item(files, created: Date(timeIntervalSince1970: 1_721_000_000)) }
    private func hide(_ isHidden: Bool = true) throws { try library.change { $0.items["secret"]!.isHidden = isHidden } }
    /// No approval, so every question would stop it.
    private func run() async -> RunReport { await backup.photoCoordinator(library, nil).run() }

    /// Everything in the backup set that is no folder, no list and no record.
    private func files() throws -> Set<String> {
        try Set(backup.contents(of: backup.set).filter { $0.value != "folder" && !$0.key.hasPrefix(".glider") && !$0.key.hasSuffix(".json") }.keys)
    }

    private let shown: Set = [
        "Current/Photos/2024/2024-07/IMG_1.HEIC", "Current/Photos/2024/2024-07/IMG_2.HEIC", "Current/Photos/2024/2024-07/IMG_2.MOV",
    ]
    private let hidden: Set = [
        "Current/Photos/2024/2024-07/IMG_1.HEIC", "Current/Photos/Hidden/2024/2024-07/IMG_2.HEIC", "Current/Photos/Hidden/2024/2024-07/IMG_2.MOV",
    ]
    private func pictures() throws -> Set<String> { try files().filter { !$0.contains("Library/") } }

    private func listed(_ id: String) throws -> [String] {
        let data = try Data(contentsOf: backup.set.appending(path: "Current/Library/items.json"))
        let items = try #require((JSONSerialization.jsonObject(with: data) as? [String: Any])?["items"] as? [[String: Any]])
        return try #require(items.first { $0["id"] as? String == id }?["files"] as? [[String: Any]]).compactMap { $0["path"] as? String }.sorted()
    }

    // MARK: Settings

    @Test func theSettingAndTheExclusionAreOne() throws {
        var settings = PhotoSettings()
        #expect(settings.hidden == .included)
        #expect(try !String(decoding: JSONEncoder().encode(settings), as: UTF8.self).contains("idden"))
        settings.hidden = .separate
        #expect(try JSONDecoder().decode(PhotoSettings.self, from: JSONEncoder().encode(settings)) == settings && settings.exclusions.isEmpty)
        settings.exclusions.kinds = [.hidden, .videos]
        #expect(settings.hidden == .excluded)
        settings.exclusions.kinds.remove(.hidden)
        #expect(settings.hidden == .separate)
        settings.hidden = .excluded
        settings.hidden = .included
        #expect(settings.exclusions.kinds == [.videos] && settings.hidden == .included)
    }

    @Test func everyPlaceHasExactlyOneForHiddenPhotos() throws {
        for (area, path, hidden) in [
            (.photos, "2024/2024-07/a.HEIC", "Hidden/2024/2024-07/a.HEIC"), (.library, "Other/Without Date/a.bin", "Other/Hidden/Without Date/a.bin"),
            (.library, "items.json", nil), (.library, "Other/Shared Albums/Trip/a.bin", nil), (.shared, "Hidden/a.HEIC", nil),
        ] as [(PhotoArea, String, String?)] {
            let place = try PhotoRegistry.Place(area: area, path: RelativePath(path))
            #expect(place.whenHidden?.path.description == hidden && place.whenShown == place)
            if let other = place.whenHidden { #expect(other.whenShown == place && place.both == [place, other]) }
        }
    }

    // MARK: Backups

    @Test func hiddenPhotosHaveAFolderOfTheirOwnAndNoneInAlbums() async throws {
        backup.saved.photos?.albums = .folders
        try hide()
        let report = await run()
        #expect(report.status == .complete && report.photos == PhotoProgress(items: 2, backedUp: 2))
        #expect(try pictures() == hidden.union(["Current/Albums/All/IMG_1.HEIC"]))
        #expect(try files().contains { $0.hasPrefix("Current/Library/Other/Hidden/2024/2024-07/IMG_2") })
        #expect(try listed("secret").count == 3 && listed("secret").allSatisfy { $0.contains("/Hidden/") })
        #expect(try await backup.catalog().hiddenPhotos() == .found)
        _ = library.takeReads()
        #expect(await run().copied.files == 0 && library.takeReads().isEmpty)
    }

    /// The photos are only in iCloud by then, so another download would fail.
    @Test(arguments: [Strategy.mirror, .incremental, .versioned])
    func copiesMoveWithoutBeingFetchedAgain(strategy: Strategy) async throws {
        backup.saved.strategy = strategy
        backup.saved.photos?.albums = .folders
        #expect(await run().status == .complete)
        let albums: Set = ["Current/Albums/All/IMG_1.HEIC", "Current/Albums/All/IMG_2.HEIC", "Current/Albums/All/IMG_2.MOV"]
        #expect(try pictures() == shown.union(albums))
        let first = try #require(try await backup.catalog().latestRun())
        try library.change { state in
            state.refusedItems = ["secret"]
            for index in state.items["secret"]!.files.indices { state.items["secret"]!.files[index].isLocal = false }
        }
        _ = library.takeReads()

        for isHidden in [true, false, true] {
            try hide(isHidden)
            let coordinator = backup.photoCoordinator(library, nil), plan = try await coordinator.preview()
            #expect(plan.summary.moved.files == 3 && plan.summary.new.files == 0 && plan.summary.removed.files == 0 && coordinator.photos(in: plan)?.toCopy == 0)
            let report = await run()
            #expect(report.status == .complete && report.photos == PhotoProgress(items: 2, backedUp: 2) && report.held.isEmpty && report.skipped.isEmpty)
            #expect(report.moved.files == 3 || strategy == .versioned)
            #expect(try pictures().filter { $0.hasPrefix("Current/") } == (isHidden ? hidden.union(["Current/Albums/All/IMG_1.HEIC"]) : shown.union(albums)))
            #expect(library.takeReads().isEmpty)
            #expect(try listed("secret").allSatisfy { $0.contains("/Hidden/") == isHidden })
            #expect(await run().moved.files == 0)
        }
        // Only earlier states need the copies at their old place.
        #expect(try files().contains { $0.hasPrefix("Deleted/") } == (strategy == .versioned))
        #expect(try await backup.catalog().missingPhotos().isEmpty)
        let month = backup.set.appending(path: "Current/Photos/2024/2024-07").path
        #expect(FileManager.default.fileExists(atPath: month))
        if strategy == .versioned {
            let state = try await backup.catalog().state(of: first.id, source: 1).map(\.path.description)
            #expect(state.contains("2024/2024-07/IMG_2.HEIC") && !state.contains("Hidden/2024/2024-07/IMG_2.HEIC"))
        }
    }

    @Test func theSettingAloneMovesManyPhotosWithoutAQuestion() async throws {
        backup.saved.photos?.hidden = .included
        try library.change { state in
            for number in 0..<40 {
                state.items["\(number)"] = item(.init(.photo, "X_\(number).HEIC", "\(number)"))
                state.items["\(number)"]!.isHidden = true
            }
        }
        #expect(await run().status == .complete)
        #expect(try files().filter { $0.contains("/Hidden/") }.isEmpty)
        backup.saved.photos?.hidden = .separate
        let report = await run()
        #expect(report.status == .complete && report.held.isEmpty && report.moved.files == 40)
        backup.saved.photos?.hidden = .included
        #expect(await run().moved.files == 40)
        #expect(try files().filter { $0.contains("/Hidden/") }.isEmpty)
    }

    @Test func aCopyThatIsNoGoodIsNotMoved() async throws {
        #expect(await run().status == .complete)
        let copy = backup.set.appending(path: "Current/Photos/2024/2024-07/IMG_2.HEIC")
        try FileManager.default.removeItem(at: copy)
        try hide()
        let report = await run()
        #expect(report.status == .complete && report.photos == PhotoProgress(items: 2, backedUp: 2))
        #expect(try pictures() == hidden)
        #expect(try String(contentsOf: backup.set.appending(path: "Current/Photos/Hidden/2024/2024-07/IMG_2.HEIC"), encoding: .utf8) == "secret")
    }

    @Test(arguments: [Strategy.mirror, .versioned], ["journaled:1", "published:2", "moved:1", "settled:1", "recorded:1"])
    func aCrashDuringTheMoveLosesNothing(strategy: Strategy, point: String) async throws {
        backup.saved.strategy = strategy
        #expect(await run().status == .complete)
        try hide()
        _ = library.takeReads()
        try await backup.runUntilKilled(at: point)
        let report = await run()
        #expect(report.status == .complete && report.photos == PhotoProgress(items: 2, backedUp: 2) && report.missingCopies.isEmpty)
        #expect(try pictures().filter { $0.hasPrefix("Current/") } == hidden)
        #expect(library.takeReads().isEmpty)
        let again = await run()
        #expect(again.copied.files == 0 && again.moved.files == 0 && again.planned.outOfScope.files == 0)
    }

    /// Nothing may leave the old place before there is something at the new one.
    @Test func whatCannotBeCopiedStaysWhereItIs() async throws {
        #expect(await run().status == .complete)
        let copy = backup.set.appending(path: "Current/Photos/2024/2024-07/IMG_2.HEIC")
        // Somebody has touched it, so Glider does not take it for its own any more.
        try Data("other".utf8).write(to: copy)
        try library.change { state in
            state.items["secret"]!.isHidden = true
            state.items["secret"]!.files[0].isLocal = false
        }
        backup.saved.cloudMode = .localOnly
        let report = await run()
        #expect(report.status == .omissions)
        #expect(try String(contentsOf: copy, encoding: .utf8) == "other")
        #expect(try pictures().contains("Current/Photos/Hidden/2024/2024-07/IMG_2.MOV"))
    }

    @Test func anEditOfAHiddenPhotoTakesItsNewPlace() async throws {
        try library.change { state in
            state.items["secret"]!.files.append(.init(.editedPhoto, "Full.jpg", "first"))
            state.items["secret"]!.adjusted = Date(timeIntervalSince1970: 1_722_000_000)
        }
        #expect(await run().status == .complete)
        try library.change { state in
            state.items["secret"]!.isHidden = true
            state.items["secret"]!.files[3] = .init(.editedPhoto, "Full.jpg", "second edit")
            state.items["secret"]!.adjusted = Date(timeIntervalSince1970: 1_723_000_000)
        }
        let report = await run()
        #expect(report.status == .complete && report.photos == PhotoProgress(items: 2, backedUp: 2))
        #expect(try pictures().filter { $0.hasPrefix("Current/") } == hidden.union(["Current/Photos/Hidden/2024/2024-07/IMG_2_edited.jpg"]))
        #expect(try String(contentsOf: backup.set.appending(path: "Current/Photos/Hidden/2024/2024-07/IMG_2_edited.jpg"), encoding: .utf8) == "second edit")
    }

    @Test func leavingThemOutFindsTheirCopiesInBothPlaces() async throws {
        try hide()
        #expect(await run().status == .complete)
        backup.saved.photos?.hidden = .excluded
        let report = await run()
        #expect(report.status == .complete && report.deleted.files == 0)
        #expect(try pictures() == hidden)
        #expect(try await backup.cleanUp(backup.saved.excludedFiles(profiles: [])).removed.files == 3)
        #expect(try pictures() == ["Current/Photos/2024/2024-07/IMG_1.HEIC"])
    }

    // MARK: A locked album

    @Test func aLockedAlbumLooksLikeMissingPhotos() async throws {
        #expect(await run().status == .complete)
        #expect(try await backup.catalog().hiddenPhotos() == .none)
        try hide()
        #expect(await run().status == .complete)
        try library.change { state in
            state.library = UUID()
            state.items["secret"] = nil
        }
        #expect(await run().status == .complete)
        let catalog = try backup.catalog()
        #expect(try await catalog.hiddenPhotos() == .disappeared)
        #expect(try await catalog.missingPhotos().filter { !$0.description.contains("Library/") }.map { "Current/\($0)" } == hidden.subtracting(shown).sorted())
        #expect(try pictures() == hidden)

        try library.change { state in
            state.items["secret"] = item(.init(.photo, "IMG_2.HEIC", "secret"), .init(.pairedVideo, "IMG_2.MOV", "secret movie"), .init(.editBasePhoto, "IMG_2.HEIC", "base"))
            state.items["secret"]!.isHidden = true
        }
        _ = library.takeReads()
        #expect(await run().status == .complete)
        #expect(library.takeReads().isEmpty)
        #expect(try await catalog.hiddenPhotos() == .found)
        #expect(try await catalog.missingPhotos().isEmpty)
    }

    @Test func aPhotoIsRestoredWithItsMovieFromTheHiddenFolder() async throws {
        #expect(await run().status == .complete)
        try hide()
        #expect(await run().status == .complete)
        let found = try await backup.catalog().photoFiles(with: RelativePath("Photos/Hidden/2024/2024-07/IMG_2.HEIC"))
        #expect(try found.contains(RelativePath("Photos/Hidden/2024/2024-07/IMG_2.MOV")) && found.count == 6)
    }
}
