import Foundation
import Synchronization
import Testing
@testable import GliderEngine

private typealias Item = FakePhotoLibrary.Item

/// July 1, 2024, noon in London, plus some days.
private func day(_ number: Double) -> Date { Date(timeIntervalSince1970: 1_719_831_600 + number * 86_400) }

private func photo(_ name: String, _ text: String, on number: Double = 0) -> Item {
    var item = Item([.init(.photo, name, text)], created: day(number))
    item.secondsFromGMT = 3_600
    return item
}

@Suite(.timeLimit(.minutes(2))) struct PhotoTests {
    private let backup: BackupFixture
    private let library: FakePhotoLibrary

    init() throws { (backup, library) = try Self.make(.versioned) }

    private static func make(_ strategy: Strategy) throws -> (BackupFixture, FakePhotoLibrary) {
        let backup = try BackupFixture(strategy)
        backup.saved.sources = [.init(photos: PhotoSettings())]
        return (backup, try FakePhotoLibrary(file: backup.photoFile))
    }

    private func run(
        _ approval: Approval? = nil, hook: @escaping @Sendable (RunPoint) throws -> Void = { _ in }
    ) async -> RunReport {
        await backup.photoCoordinator(library, approval, hook: hook).run()
    }

    /// Contents by path below `Current`, without folders and lists.
    private func files() throws -> [String: String] {
        try backup.contents(of: backup.set.appending(path: "Current")).filter { $0.value != "folder" && !$0.key.hasSuffix(".json") }
            .mapValues { String($0.dropFirst(5)) }
    }

    private func list(_ name: String) throws -> [String: Any] {
        let data = try Data(contentsOf: backup.set.appending(path: "Current/Library/\(name).json"))
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func items() throws -> [[String: Any]] { try #require(list("items")["items"] as? [[String: Any]]) }

    // MARK: Layout

    @Test func statisticsLeaveOutTheLists() async throws {
        try library.change { $0.items["a"] = photo("IMG_1.HEIC", "still") }
        #expect(await run().status == .complete)
        let result = try await backup.catalog().statistics()
        #expect(result.current == .init(files: 1, bytes: 5) && result.years == [2024: .init(files: 1, bytes: 5)])
    }

    @Test func everyFileOfAnItemGetsAName() async throws {
        try library.change { state in
            var live = Item([
                .init(.photo, "IMG_1.HEIC", "still"), .init(.pairedVideo, "IMG_1.MOV", "movie"), .init(.editedPhoto, "FullSizeRender.jpg", "edited"),
                .init(.editedPairedVideo, "FullSizeRender.mov", "edited movie"), .init(.editSteps, "Adjustments.plist", "steps"),
                .init(PhotoRole(rawValue: 110), "Something.dat", "unknown"),
            ], created: day(0))
            live.adjusted = day(5)
            state.items["live"] = live
            state.items["raw"] = Item([.init(.photo, "DSC_2.NEF", "raw"), .init(.alternatePhoto, "DSC_2.JPG", "jpeg")], created: day(31))
            state.items["undated"] = Item([.init(.video, "clip.mp4", "clip")], created: nil)
        }
        let report = await run()
        #expect(report.status == .complete)
        #expect(try files() == [
            "Photos/2024/2024-07/IMG_1.HEIC": "still", "Photos/2024/2024-07/IMG_1.MOV": "movie",
            "Photos/2024/2024-07/IMG_1_edited.jpg": "edited", "Photos/2024/2024-07/IMG_1_edited.mov": "edited movie",
            "Photos/2024/2024-07/IMG_1.AAE": "steps", "Library/Other/2024/2024-07/IMG_1_110.dat": "unknown",
            "Photos/2024/2024-08/DSC_2.NEF": "raw", "Photos/2024/2024-08/DSC_2.JPG": "jpeg", "Photos/Without Date/clip.mp4": "clip",
        ])
        let original = try FileManager.default.attributesOfItem(atPath: backup.set.appending(path: "Current/Photos/2024/2024-07/IMG_1.HEIC").path)
        #expect(original[.modificationDate] as? Date == day(0))
    }

    @Test func sameNamesGetASuffixForAllFiles() async throws {
        try library.change { state in
            state.items["a"] = photo("IMG_1.HEIC", "first", on: 1)
            // Would look like one Live Photo together with the first.
            state.items["b"] = Item([.init(.video, "img_1.mov", "second")], created: day(2))
            // The name that an edited version of the first one would get.
            state.items["c"] = photo("IMG_1_edited.HEIC", "third", on: 3)
        }
        #expect(await run().status == .complete)
        let first = try files()
        #expect(first["Photos/2024/2024-07/IMG_1.HEIC"] == "first")
        #expect(first.count == 3)
        #expect(Set(first.keys.map { String($0.split(separator: "/").last!.prefix { $0 != "." }).lowercased() }).count == 3)
        #expect(first.keys.contains { $0.contains(/img_1_[0-9A-Z]{6}\.mov$/) })

        try library.change { state in
            state.items["a"]!.files.append(.init(.editedPhoto, "FullSizeRender.HEIC", "edited"))
            state.items["a"]!.adjusted = day(9)
        }
        #expect(await run().status == .complete)
        let second = try files()
        #expect(second["Photos/2024/2024-07/IMG_1_edited.HEIC"] == "edited")
        #expect(second.count == 4 && first.allSatisfy { second[$0.key] == $0.value })
    }

    @Test(arguments: [
        ("a/b:c.jpg", "a_b_c"), ("CON.jpg", "_CON"), (".hidden.jpg", "_hidden"), ("name . .jpg", "name"), (".jpg", "Photo"), ("Cafe\u{301}.jpg", "Caf\u{E9}"),
    ])
    func namesFitOnEveryVolume(name: String, expected: String) throws {
        var names = PhotoNames(PhotoRegistry(), known: [])
        #expect(Array(names.place(for: PhotoItem(id: "x", created: nil, files: [.init(role: .photo, name: name, size: 1)])).stem.utf8) == Array(expected.utf8))
        #expect(PhotoNames.clean(String(repeating: "ä", count: 300)).utf8.count <= 180)
    }

    // MARK: Changes

    @Test func anOriginalIsCopiedOnlyOnce() async throws {
        try library.change { $0.items["a"] = photo("IMG_1.HEIC", "original") }
        #expect(await run().status == .complete)
        #expect(library.takeReads() == ["IMG_1.HEIC"])

        // Nothing at all, then another date, a favorite and a caption.
        #expect(await run().copied.files == 0)
        try library.change { state in
            state.items["a"]!.created = day(400)
            state.items["a"]!.isFavorite = true
            state.items["a"]!.caption = "At the sea"
        }
        #expect(await run().status == .complete)
        #expect(library.takeReads().isEmpty)
        #expect(try files() == ["Photos/2024/2024-07/IMG_1.HEIC": "original"])
        let item = try #require(items().first)
        #expect(item["caption"] as? String == "At the sea" && item["isFavorite"] as? Bool == true)
        #expect(item["taken"] as? String == day(400).ISO8601Format())
    }

    @Test func editsAreReplacedAndReverted() async throws {
        try library.change { state in
            state.items["a"] = photo("IMG_1.HEIC", "original")
            state.items["a"]!.files += [.init(.editedPhoto, "FullSizeRender.heic", "bright"), .init(.editSteps, "Adjustments.plist", "steps 1")]
            state.items["a"]!.adjusted = day(1)
        }
        #expect(await run().status == .complete)
        _ = library.takeReads()
        // The same size, so only the date tells.
        try library.change { state in
            state.items["a"]!.files[1] = .init(.editedPhoto, "FullSizeRender.heic", "darker")
            state.items["a"]!.files[2] = .init(.editSteps, "Adjustments.plist", "steps 2")
            state.items["a"]!.adjusted = day(2)
        }
        #expect(await run().status == .complete)
        #expect(library.takeReads() == ["Adjustments.plist", "FullSizeRender.heic"])
        #expect(try files()["Photos/2024/2024-07/IMG_1_edited.heic"] == "darker")

        try library.change { state in
            state.items["a"]!.files.removeLast(2)
            state.items["a"]!.adjusted = nil
        }
        #expect(await run(Approval(affected: 10)).status == .complete)
        #expect(try files() == ["Photos/2024/2024-07/IMG_1.HEIC": "original"])
    }

    @Test func anEditWithAnotherTypeIsAnotherFile() async throws {
        try library.change { state in
            state.items["a"] = photo("IMG_1.HEIC", "original")
            state.items["a"]!.files.append(.init(.editedPhoto, "FullSizeRender.heic", "one"))
            state.items["a"]!.adjusted = day(1)
        }
        #expect(await run().status == .complete)
        try library.change { state in
            state.items["a"]!.files[1] = .init(.editedPhoto, "FullSizeRender.jpg", "two")
            state.items["a"]!.adjusted = day(2)
        }
        // The old one stays until the new one is safe.
        library.keepContents(of: "a", isLocal: false)
        backup.saved.cloudMode = .localOnly
        #expect(await run(Approval(affected: 10)).status == .omissions)
        #expect(try files()["Photos/2024/2024-07/IMG_1_edited.heic"] == "one")
        library.keepContents(of: "a", isLocal: true)
        #expect(await run(Approval(affected: 10)).status == .complete)
        #expect(await run(Approval(affected: 10)).status == .complete)
        #expect(try files() == ["Photos/2024/2024-07/IMG_1.HEIC": "original", "Photos/2024/2024-07/IMG_1_edited.jpg": "two"])
    }

    @Test func anOriginalThatPhotosDoesNotListAnyMoreStays() async throws {
        try library.change { state in
            state.items["a"] = photo("IMG_1.HEIC", "still")
            state.items["a"]!.files.append(.init(.pairedVideo, "IMG_1.MOV", "movie"))
        }
        #expect(await run().status == .complete)
        try library.change { $0.items["a"]!.files.removeLast() }
        let report = await run()
        #expect(report.status == .complete)
        #expect(try files().count == 2)
        #expect(Array(report.skipped.values) == [.notConfirmed])
    }

    // MARK: Deletions

    @Test(arguments: [Strategy.mirror, .incremental, .versioned])
    func confirmedDeletionsFollowTheStrategy(strategy: Strategy) async throws {
        let (backup, library) = try Self.make(strategy)
        func run() async -> RunReport { await backup.photoCoordinator(library).run() }
        try library.change { state in for number in 0..<30 { state.items["\(number)"] = photo("IMG_\(number).HEIC", "\(number)", on: Double(number) / 10) } }
        #expect(await run().status == .complete)
        try library.delete("7")
        let report = await run()
        #expect(report.status == .complete)
        #expect(report.deleted.files == 1)
        let place = "Photos/2024/2024-07/IMG_7.HEIC"
        #expect(FileManager.default.fileExists(atPath: backup.set.appending(path: "Current/\(place)").path) == (strategy == .incremental))
        // The name is not given to anyone else.
        try library.change { $0.items["new"] = photo("IMG_7.HEIC", "another") }
        #expect(await run().status == .complete)
        let current = try backup.contents(of: backup.set.appending(path: "Current"))
        #expect(current[place] == (strategy == .incremental ? "file 7" : nil))
        #expect(current.values.contains("file another"))
    }

    @Test func missingWithoutConfirmationIsOnlyListed() async throws {
        try library.change { state in for number in 0..<30 { state.items["\(number)"] = photo("IMG_\(number).HEIC", "\(number)") } }
        #expect(await run().status == .complete)
        // Its list of changes has expired.
        try library.change { state in
            state.library = UUID()
            state.items["7"] = nil
        }
        for _ in 0..<2 {
            let report = await run()
            #expect(report.status == .complete)
            #expect(report.skipped.count == 1 && report.deleted.files == 0)
            #expect(try files().count == 30)
        }
        #expect(try items().contains { $0["state"] as? String == "missing" && $0["name"] as? String == "IMG_7.HEIC" })

        // Goes only for what the user has seen.
        let missing = try await backup.catalog().missingPhotos()
        #expect(missing == [try RelativePath("Photos/2024/2024-07/IMG_7.HEIC")])
        try library.change { $0.items["8"] = nil }
        #expect(await run(Approval(deletedPhotos: Set(missing))).deleted.files == 1)
        #expect(try await backup.catalog().missingPhotos() == [RelativePath("Photos/2024/2024-07/IMG_8.HEIC")])
        #expect(try files().count == 29)
    }

    @Test func aDeletionIsNotForgottenByAnInterruption() async throws {
        try library.change { state in for number in 0..<30 { state.items["\(number)"] = photo("IMG_\(number).HEIC", "\(number)") } }
        #expect(await run().status == .complete)
        try library.delete("7")
        struct Stop: Error {}
        #expect(await run { if $0 == .photosNamed { throw Stop() } }.status == .failed)
        #expect(await run().deleted.files == 1)
    }

    @Test func aRepairedLibraryIsFoundAgain() async throws {
        try library.change { state in
            for number in 0..<10 {
                state.items["old \(number)"] = photo("IMG_\(number).HEIC", "\(number)")
                state.items["old \(number)"]!.cloudID = "cloud \(number)"
            }
        }
        #expect(await run().status == .complete)
        let before = try files()
        _ = library.takeReads()
        try library.change { state in
            state.library = UUID()
            state.items = Dictionary(uniqueKeysWithValues: state.items.map { ($0.key.replacing("old", with: "new"), $0.value) })
        }
        let report = await run()
        #expect(report.status == .complete && report.skipped.isEmpty)
        #expect(library.takeReads().isEmpty)
        #expect(try files() == before)
    }

    @Test func anotherLibraryChangesNothing() async throws {
        try library.change { state in for number in 0..<10 { state.items["\(number)"] = photo("IMG_\(number).HEIC", "\(number)") } }
        #expect(await run().status == .complete)
        let before = try files()
        try library.change { state in
            state.library = UUID()
            state.items = [:]
            for number in 0..<20 { state.items["other \(number)"] = photo("IMG_\(number).HEIC", "other \(number)") }
        }
        let preview = try await backup.photoCoordinator(library).preview()
        #expect(preview.summary.new.files == 0)
        for _ in 0..<2 {
            let report = await run()
            #expect(report.deletionBlocks[try RelativePath("Photos")] == .sourceReplaced)
            #expect(try files() == before)
        }
        // The user says it is the same, and then nobody asks again.
        #expect(await run(Approval(allowsNewFolder: true)).copied.files == 21)   // and the list of items
        let report = await run()
        #expect(report.status == .complete && report.deletionBlocks.isEmpty && report.copied.files == 0)
        #expect(try files().count == 30)
    }

    @Test(arguments: [true, false]) func anEmptyLibraryChangesNothing(isConfirmed: Bool) async throws {
        try library.change { state in
            state.items = ["a": photo("IMG_1.HEIC", "1"), "b": photo("IMG_2.HEIC", "2")]
            state.items["a"]!.files.append(.init(PhotoRole(rawValue: 16), "x.dat", "other"))
            state.albums = [.init("Sea", items: ["a"])]
        }
        #expect(await run().status == .complete)
        let before = try backup.contents(of: backup.set.appending(path: "Current"))
        let items = library["a"]!, other = library["b"]!
        if isConfirmed { try library.delete("a", "b") } else { try library.change { $0.items = [:] } }
        try library.change { $0.albums = [] }
        let report = await run()
        #expect(report.deletionBlocks == [try RelativePath("Photos"): .sourceEmpty, try RelativePath("Library"): .sourceEmpty])
        #expect(try backup.contents(of: backup.set.appending(path: "Current")) == before)

        // It was only a moment, and nothing has to be copied again.
        try library.change { state in
            state.items = ["a": items, "b": other]
            state.albums = [.init("Sea", items: ["a"])]
        }
        _ = library.takeReads()
        #expect(await run().status == .complete)
        #expect(library.takeReads().isEmpty)
        #expect(try backup.contents(of: backup.set.appending(path: "Current")) == before)
        if isConfirmed {
            try library.delete("a", "b")
            #expect(await run(Approval(affected: 10, allowsEmptySource: true)).status == .complete)
            #expect(try files().isEmpty && self.items().isEmpty)
        }
    }

    @Test func treatingMissingPhotosAsDeletedIsNotForAnotherLibrary() async throws {
        try library.change { state in for number in 0..<10 { state.items["\(number)"] = photo("IMG_\(number).HEIC", "\(number)") } }
        #expect(await run().status == .complete)
        let before = try files()
        try library.change { state in
            state.library = UUID()
            state.items = ["other": photo("IMG_1.HEIC", "other")]
        }
        let gone = Set(try before.keys.map { try RelativePath($0) })
        let report = await run(Approval(deletedPhotos: gone))
        #expect(report.deletionBlocks[try RelativePath("Photos")] == .sourceReplaced)
        #expect(try files() == before)
        #expect(try await backup.catalog().photoRegistry().photos.allSatisfy { $0.state == .present })
    }

    @Test func copiesThatTheRegistryDoesNotKnowAreTakenOver() async throws {
        try library.change { state in
            for number in 0..<3 { state.items["\(number)"] = photo("IMG_1.HEIC", "still \(number)", on: Double(number)) }
            state.items["0"]!.files.append(.init(.pairedVideo, "IMG_1.MOV", "movie"))
        }
        #expect(await run().status == .complete)
        let before = try files()
        // As after the import of a catalog that is older than the last backup.
        let id = try #require(backup.saved.backupSetID).uuidString
        try SQLiteConnection(at: backup.catalogs.appending(path: "\(id).sqlite")).execute("DELETE FROM photo_file; DELETE FROM photo")
        _ = library.takeReads()
        let report = await run()
        #expect(report.status == .complete && report.skipped.isEmpty)
        #expect(library.takeReads().isEmpty)
        #expect(try files() == before)
    }

    @Test(arguments: [true, false]) func withoutALibraryNothingIsDeleted(isAccessible: Bool) async throws {
        try library.change { $0.items = ["a": photo("IMG_1.HEIC", "1"), "b": photo("IMG_2.HEIC", "2")] }
        #expect(await run().status == .complete)
        try library.change {
            $0.items["a"] = nil
            $0.isAccessible = isAccessible
            $0.isBroken = true
        }
        let report = await run()
        #expect(report.status == .failed)
        #expect(report.failure as? RunFailure == .incompleteScan)
        #expect(try files().count == 2)
    }

    // MARK: Trouble

    @Test func wrongContentsAreNotBackedUp() async throws {
        try library.change { state in
            state.items["a"] = photo("IMG_1.HEIC", "too short")
            state.items["a"]!.files[0].announced = 20
            state.items["b"] = photo("IMG_2.HEIC", "fine")
        }
        let report = await run()
        #expect(report.status == .omissions)
        #expect(report.omissions.map(\.reason) == [.changedWhileCopying])
        #expect(try files() == ["Photos/2024/2024-07/IMG_2.HEIC": "fine"])
    }

    @Test func anItemWithoutItsOriginalIsReported() async throws {
        try library.change { state in
            state.items["a"] = Item([], created: day(0))
            state.items["b"] = Item([.init(.editedPhoto, "FullSizeRender.heic", "edited")], created: day(0))
            state.items["c"] = photo("IMG_1.HEIC", "fine")
        }
        let report = await run()
        #expect(report.status == .omissions && report.omissions.map(\.reason) == [.noOriginal, .noOriginal])
        #expect(try files().values.sorted() == ["edited", "fine"])
    }

    @Test func anEditThatPhotosStillKnowsIsNotGone() async throws {
        try library.change { state in
            state.items["a"] = photo("IMG_1.HEIC", "original")
            state.items["a"]!.files.append(.init(.editedPhoto, "FullSizeRender.heic", "edited"))
            state.items["a"]!.adjusted = day(1)
        }
        #expect(await run().status == .complete)
        try library.change { $0.items["a"]!.files.removeLast() }
        #expect(await run().deleted.files == 0)
        try library.change { state in
            state.items["a"]!.files = []
            state.items["a"]!.adjusted = nil
        }
        #expect(await run().deleted.files == 0)
        #expect(try files().count == 2)
    }

    @Test func oneBrokenItemDoesNotStopTheOthers() async throws {
        try library.change { state in
            state.items["a"] = photo("IMG_1.HEIC", "broken")
            state.items["b"] = photo("IMG_2.HEIC", "fine")
            state.brokenItems = ["a"]
        }
        let report = await run()
        #expect(report.status == .omissions && report.omissions.map(\.reason) == [.unreadable(errno: EIO)])
        #expect(try files() == ["Photos/2024/2024-07/IMG_2.HEIC": "fine"])
    }

    @Test(arguments: [-1e12, -6.2e10, 1e11, 1e13]) func strangeDatesDoNoHarm(seconds: Double) async throws {
        try library.change { state in
            state.items["a"] = Item([.init(.photo, "IMG_1.HEIC", "old")], created: Date(timeIntervalSince1970: seconds))
            state.items["b"] = photo("IMG_2.HEIC", "fine")
        }
        #expect(await run().status == .complete)
        #expect(try files().count == 2 && items().count == 2)
        #expect(await run().copied.files == 0)
    }

    @Test func damagedCopiesAreMadeAgain() async throws {
        try library.change { $0.items["a"] = photo("IMG_1.HEIC", "original") }
        #expect(await run().status == .complete)
        let copies = ["Photos/2024/2024-07/IMG_1.HEIC", "Library/items.json"].map { backup.set.appending(path: "Current/\($0)") }
        let before = try copies.map { try Data(contentsOf: $0) }
        for (copy, contents) in zip(copies, before) {
            let time = try FileManager.default.attributesOfItem(atPath: copy.path)[.modificationDate]!
            let file = try FileHandle(forWritingTo: copy)
            try file.write(contentsOf: Data(repeating: 0, count: contents.count))
            try file.close()
            try FileManager.default.setAttributes([.modificationDate: time], ofItemAtPath: copy.path)
        }
        #expect(await IntegrityCheck(try backup.location()).run().problems.count == 2)
        // Its date in Photos is another one by now, which must not make it a new version.
        try library.change { $0.items["a"]!.created = day(100) }
        let report = await run()
        #expect(report.status == .complete)
        #expect(report.repairedCopies.map(\.fullPath.description) == ["Photos/2024/2024-07/IMG_1.HEIC"])
        #expect(try Data(contentsOf: copies[0]) == before[0])
        // The list says something new, so it is a new version. The damaged one is an earlier version now, as with any file.
        #expect(try items().first?["taken"] as? String == day(100).ISO8601Format())
        #expect(await IntegrityCheck(try backup.location()).run().problems.count == 1)
    }

    @Test func anEditDuringTheCopyIsNoticed() async throws {
        try library.change { state in
            state.items["a"] = photo("IMG_1.HEIC", "original")
            state.items["a"]!.files.append(.init(.editedPhoto, "FullSizeRender.heic", "first edit"))
            state.items["a"]!.adjusted = day(1)
        }
        let isDone = Atomic(false)
        try library.reading.withLock { [library] in
            $0 = { name in
                guard name == "FullSizeRender.heic", !isDone.exchange(true, ordering: .relaxed) else { return }
                try library.change { state in
                    state.items["a"]!.files[1] = .init(.editedPhoto, "FullSizeRender.heic", "second edit")
                    state.items["a"]!.adjusted = day(2)
                }
            }
        }
        #expect(await run().status == .complete)
        #expect(try files()["Photos/2024/2024-07/IMG_1_edited.heic"] == "second edit")
        _ = library.takeReads()
        #expect(await run().status == .complete)
        #expect(library.takeReads().isEmpty)
    }

    @Test func onlyWhatIsOnThisMac() async throws {
        backup.saved.cloudMode = .localOnly
        try library.change { state in
            state.items["a"] = photo("IMG_1.HEIC", "here")
            state.items["b"] = photo("IMG_2.HEIC", "in iCloud")
            state.items["b"]!.files[0].isLocal = false
        }
        let preview = try await backup.photoCoordinator(library).preview()
        #expect(preview.summary.onlineOnly.files == 1)
        let report = await run()
        #expect(report.status == .omissions && report.omissions.map(\.reason) == [.onlineOnly])
        #expect(try files() == ["Photos/2024/2024-07/IMG_1.HEIC": "here"])
        #expect(library.takeReads() == ["IMG_1.HEIC"])
    }

    @Test func aPhotoIsRestoredWithAllItsFiles() async throws {
        try library.change { state in
            state.items["a"] = photo("IMG_1.HEIC", "still")
            state.items["a"]!.files += [.init(.pairedVideo, "IMG_1.MOV", "movie"), .init(PhotoRole(rawValue: 110), "x.dat", "other")]
            state.items["b"] = photo("IMG_2.HEIC", "another", on: 1)
        }
        let coordinator = backup.photoCoordinator(library)
        #expect(try await coordinator.photos(in: coordinator.preview()) == PhotoCount(items: 2, toCopy: 2))
        #expect(await run().status == .complete)
        try library.change { state in
            state.items["a"]!.files.append(.init(.editedPhoto, "Edit.jpg", "edited"))
            state.items["a"]!.adjusted = day(3)
        }
        let next = backup.photoCoordinator(library)
        #expect(try await next.photos(in: next.preview()) == PhotoCount(items: 2, toCopy: 1))
        let second = try #require(await run().run)
        try library.delete("a")
        let third = try #require(await run().run)

        func restore(_ selection: RestoreSelection, to name: String) async throws -> [String: String] {
            let service = try RestoreService(backup.location()), folder = backup.root.appending(path: name)
            let report = try await service.restore(service.plan(selection, to: .folder(folder)))
            #expect(report.failure == nil && report.problems.isEmpty)
            return try backup.contents(of: folder)
        }
        let catalog = try backup.catalog(), entries = try await catalog.search("IMG_1.MOV")
        let movie = try #require(entries.first)
        let all = ["IMG_1.HEIC": "file still", "IMG_1.MOV": "file movie", "IMG_1_110.dat": "file other", "IMG_1_edited.jpg": "file edited"]
        #expect(try await restore(.photo(movie.id, run: nil), to: "deleted") == all)
        #expect(try await restore(.photo(movie.id, run: second), to: "second") == all)
        #expect(try await restore(.photo(movie.id, run: second - 1), to: "first") == all.filter { $0.key != "IMG_1_edited.jpg" })
        #expect(third > second)
        let other = try #require(await catalog.search("IMG_2").first { $0.version.kind == .file })
        #expect(try await restore(.photo(other.id, run: third), to: "other") == ["IMG_2.HEIC": "file another"])
    }

    @Test func aPreviewSavesNoNames() async throws {
        try library.change { $0.items["a"] = photo("IMG_1.HEIC", "1") }
        #expect(await run().status == .complete)
        try library.change { $0.items["b"] = photo("IMG_2.HEIC", "2") }
        let plan = try await backup.photoCoordinator(library).preview()
        #expect(plan.summary.new.files == 1)
        #expect(try await backup.catalog().photoRegistry().photos.count == 1)
    }

    @Test(arguments: ["photosNamed:1", "published:3", "journaled:1", "recorded:2"])
    func aCrashChangesNoNames(point: String) async throws {
        try library.change { state in
            for number in 0..<6 {
                state.items["\(number)"] = photo("IMG.HEIC", "still \(number)", on: Double(number))
                state.items["\(number)"]!.files.append(.init(.pairedVideo, "IMG.MOV", "movie \(number)"))
            }
        }
        try await backup.runUntilKilled(at: point)
        let names = try await backup.catalog().photoRegistry().photos.map { [$0.id, $0.stem] }
        #expect(names.count == 6)
        // The library now shows other dates, which would lead to other names.
        try library.change { state in for number in 0..<6 { state.items["\(number)"]!.created = day(40 - Double(number)) } }
        #expect(await run().status == .complete)
        #expect(try await backup.catalog().photoRegistry().photos.map { [$0.id, $0.stem] } == names)
        let found = try files()
        #expect(found.count == 12)
        for number in 0..<6 {
            let still = try #require(found.first { $0.value == "still \(number)" }?.key)
            #expect(found[still.replacing(".HEIC", with: ".MOV")] == "movie \(number)")
        }
    }

    // MARK: Lists

    @Test func theListsLeadToTheFiles() async throws {
        try library.change { state in
            state.items["a"] = photo("IMG_1.HEIC", "still")
            state.items["a"]!.cloudID = "cloud a"
            state.items["a"]!.files.append(.init(.pairedVideo, "IMG_1.MOV", "movie"))
            state.albums = [.init("Sea", in: ["Holidays", "2024"], items: ["a"])]
        }
        #expect(await run().status == .complete)
        let item = try #require(items().first), files = try #require(item["files"] as? [[String: Any]])
        #expect(item["cloudID"] as? String == "cloud a" && item["name"] as? String == "IMG_1.HEIC")
        #expect(files.map { $0["path"] as? String } == ["Photos/2024/2024-07/IMG_1.HEIC", "Photos/2024/2024-07/IMG_1.MOV"])
        #expect(files.map { $0["type"] as? String } == ["photo", "live photo video"])
        #expect(files[0]["sha256"] as? String == Checksum.sha256(of: Data("still".utf8)).hex)
        let album = try #require((list("albums")["albums"] as? [[String: Any]])?.first)
        #expect(album["name"] as? String == "Sea" && album["folders"] as? [String] == ["Holidays", "2024"] && album["items"] as? [String] == ["a"])

        // Without any news, the lists are not written again.
        #expect(await run().copied.files == 0)
        backup.saved.sources = [.init(id: backup.saved.sources[0].id, photos: PhotoSettings(albums: .none))]
        #expect(await run(Approval(affected: 10)).status == .complete)
        #expect(throws: (any Error).self) { try list("albums") }
        #expect(try items().count == 1)
    }

    @Test func albumsCanBeTurnedOffAndOnAgain() async throws {
        let (backup, library) = try Self.make(.incremental)
        try library.change { state in
            state.items["a"] = photo("IMG_1.HEIC", "still")
            state.albums = [.init("Sea", items: ["a"])]
        }
        for (albums, name) in [(PhotoSettings.Albums.list, "Sea"), (.none, "Sea"), (.list, "Mountains"), (.list, "Mountains")] {
            backup.saved.sources = [.init(id: backup.saved.sources[0].id, photos: PhotoSettings(albums: albums))]
            try library.change { $0.albums[0].name = name }
            #expect(await backup.photoCoordinator(library, Approval(affected: 10)).run().status == .complete)
            let list = try String(contentsOf: backup.set.appending(path: "Current/Library/albums.json"), encoding: .utf8)
            #expect(list.contains(name))
        }
    }

    @Test func deletedPhotosThatStayKeepTheirDetails() async throws {
        let (backup, library) = try Self.make(.incremental)
        try library.change { state in
            for number in 0..<3 { state.items["\(number)"] = photo("IMG_\(number).HEIC", "\(number)") }
            state.items["1"]!.caption = "At the sea"
        }
        #expect(await backup.photoCoordinator(library).run().status == .complete)
        try library.delete("1")
        #expect(await backup.photoCoordinator(library, Approval(affected: 10)).run().status == .complete)
        let list = try String(contentsOf: backup.set.appending(path: "Current/Library/items.json"), encoding: .utf8)
        let line = try #require(list.split(separator: "\n").first { $0.contains("At the sea") })
        #expect(line.contains(#""state":"deleted""#) && line.contains("IMG_1.HEIC"))
    }

    // MARK: Preset

    @Test func presetsKeepTheirKind() throws {
        let photos = backup.saved
        try PresetStore.write(photos, to: backup.presetFile)
        #expect(try PresetStore.read(backup.presetFile) == photos)
        #expect(photos.photos == PhotoSettings() && photos.sources[0].folder == nil)
        #expect(SavedSettings(photos, profiles: [], backupSet: UUID()).preset.photos == PhotoSettings())

        var mixed = photos
        mixed.sources.append(.init(folderName: "S", folder: FolderReference(bookmark: Data(), lastKnownPath: "/S")))
        #expect(mixed.problems == [.photosWithOthers])
    }

    @Test func withoutPhotosThereIsNoBackup() async throws {
        #expect(await backup.coordinator().run().failure as? RunFailure == .photosNotAvailable)
    }
}

extension FakePhotoLibrary {
    /// Puts all contents of an item on this Mac or only in iCloud.
    fileprivate func keepContents(of id: String, isLocal: Bool) {
        try! change { state in for index in state.items[id]!.files.indices { state.items[id]!.files[index].isLocal = isLocal } }
    }
}
