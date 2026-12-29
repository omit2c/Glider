import Foundation
import Synchronization
import Testing
@testable import GliderEngine

/// Photos that are only in iCloud, and too little space for all of them.
@Suite(.timeLimit(.minutes(2))) struct PhotoDownloadTests {
    private typealias Item = FakePhotoLibrary.Item

    private let backup: BackupFixture
    private let library: FakePhotoLibrary

    init() throws {
        backup = try BackupFixture(.versioned)
        backup.saved.sources = [.init(photos: PhotoSettings())]
        backup.saved.freeSpaceReserve = 1_000
        library = try FakePhotoLibrary(file: backup.photoFile)
    }

    private func photo(_ size: Int, isLocal: Bool = false) -> Item {
        Item([.init(.photo, "IMG_\(size).HEIC", String(repeating: "x", count: size), isLocal: isLocal)], created: Date(timeIntervalSince1970: 1_719_831_600))
    }

    private func path(_ size: Int) -> String { "Photos/2024/2024-07/IMG_\(size).HEIC" }

    /// What Photos downloads takes this much away. Returns the lowest amount so far.
    private func limitSpace(to space: Int64) -> @Sendable () -> Int64 {
        backup.cloud.change { $0.space = space }
        let lowest = Mutex(space)
        library.downloaded.withLock { [backup] in
            $0 = { size in
                backup.cloud.change {
                    $0.space -= size
                    let space = $0.space
                    lowest.withLock { $0 = min($0, space) }
                }
            }
        }
        return { lowest.withLock(\.self) }
    }

    private func run(hook: @escaping @Sendable (RunPoint) throws -> Void = { _ in }) async -> RunReport {
        await backup.photoCoordinator(library, hook: hook).run()
    }

    private func files() throws -> Set<String> {
        try Set(backup.contents(of: backup.set.appending(path: "Current")).filter { $0.value != "folder" && !$0.key.hasSuffix(".json") }.keys)
    }

    /// These photos and nothing else, all of them whole.
    private func requireCopies(of sizes: some Sequence<Int>) throws {
        let found = try backup.contents(of: backup.set.appending(path: "Current")).filter { $0.value != "folder" && !$0.key.hasSuffix(".json") }
        #expect(found.mapValues { String($0.dropFirst(5)) } == Dictionary(uniqueKeysWithValues: sizes.map { (path($0), String(repeating: "x", count: $0)) }))
        #expect(try FileManager.default.contentsOfDirectory(atPath: backup.set.appending(path: ".glider/staging").path).isEmpty)
    }

    private func reasons(_ report: RunReport) -> [String: RunReport.Reason] {
        Dictionary(uniqueKeysWithValues: report.omissions.map { ("\($0.item.fullPath)", $0.reason) })
    }

    @Test func whatIsOnThisMacComesFirst() async throws {
        try library.change { state in
            for size in 1...6 { state.items["\(size)"] = photo(size, isLocal: size.isMultiple(of: 2)) }
        }
        let staged = Mutex<[String]>([])
        let report = await run { if case .staged(let path) = $0, path.description.hasSuffix(".HEIC") { staged.withLock { $0.append(path.description) } } }
        #expect(report.status == .complete)
        #expect(Set(staged.withLock(\.self).prefix(3)) == [path(2), path(4), path(6)])
        #expect(report.downloaded.files == 3 && report.downloaded.bytes == 9)
        #expect(report.photos == PhotoProgress(items: 6, backedUp: 6))
        #expect(try await backup.catalog().photoProgress() == report.photos)
        // Nothing is fetched twice.
        _ = library.takeReads()
        #expect(await run().status == .complete)
        #expect(library.takeReads().isEmpty)
        try requireCopies(of: 1...6)
    }

    @Test func theRestWaitsForTheNextBackup() async throws {
        try library.change { state in for size in [40, 10, 30, 50, 20] { state.items["\(size)"] = photo(size) } }
        let lowest = limitSpace(to: 1_100)
        let first = await run()
        #expect(first.status == .omissions)
        #expect(try files() == [path(10), path(20), path(30)])
        #expect(reasons(first) == [path(40): .waitsForLocalSpace, path(50): .waitsForLocalSpace])
        #expect(first.photos == PhotoProgress(items: 5, backedUp: 3))
        #expect(lowest() >= 1_000)
        // Photos has given back the space in the meantime.
        _ = limitSpace(to: 2_000)
        _ = library.takeReads()
        let second = await run()
        #expect(second.status == .complete)
        #expect(second.photos == PhotoProgress(items: 5, backedUp: 5))
        #expect(library.takeReads() == ["IMG_40.HEIC", "IMG_50.HEIC"])
        try requireCopies(of: [10, 20, 30, 40, 50])
    }

    @Test func aBackupGoesOnOncePhotosGivesSpaceBack() async throws {
        try library.change { state in
            for size in 1...4 { state.items["\(size * 10)"] = photo(size * 10) }
            state.items["100"] = photo(100, isLocal: true)
            // Large enough to be checked before the downloads. Its contents are shorter, so it is read, but not backed up.
            state.items["video"] = photo(5, isLocal: true)
            state.items["video"]!.files[0].announced = 100_000_000
        }
        let lowest = limitSpace(to: 1_070)
        let coordinator = backup.photoCoordinator(library, space: .seconds(60))
        let waiting: Task<Int, any Error> = Task { [backup] in
            var count = 0, wasWaiting = false
            for await progress in coordinator.progress {
                let isWaiting = progress.phase == .waitingForSpace
                if isWaiting, !wasWaiting {
                    count += 1
                    #expect(lowest() >= 1_000)
                    // What is copied is safe already.
                    let copied = try files()
                    #expect(copied.contains(path(10)))
                    backup.cloud.change { $0.space = 1_000_000_000 }
                }
                wasWaiting = isWaiting
            }
            return count
        }
        let report = await coordinator.run()
        #expect(try await waiting.value == 1)
        #expect(reasons(report) == [path(5): .changedWhileCopying])
        #expect(report.photos == PhotoProgress(items: 6, backedUp: 5))
        #expect(report.times[.waitingForSpace] != nil)
        try requireCopies(of: [10, 20, 30, 40, 100])
    }

    @Test func anItemCountsOnceAllOfItIsBackedUp() async throws {
        try library.change { state in
            var live = photo(10, isLocal: true)
            live.files.append(.init(.pairedVideo, "IMG_10.MOV", String(repeating: "x", count: 500), isLocal: false))
            state.items["live"] = live
        }
        _ = limitSpace(to: 1_100)
        let report = await run()
        #expect(try files() == [path(10)])
        #expect(report.photos == PhotoProgress(items: 1, backedUp: 0))
        #expect(report.photos?.left == 1)
    }

    @Test func filesWithoutAKnownSizeComeLast() async throws {
        try library.change { state in
            state.items["known"] = photo(30)
            state.items["unknown"] = photo(10)
            state.items["unknown"]!.files[0].isSizeKnown = false
        }
        // Less than 1 GB is free besides the reserve.
        _ = limitSpace(to: 1_000_000)
        #expect(await reasons(run()) == [path(10): .waitsForLocalSpace])
        _ = limitSpace(to: 2_000_000_000)
        let report = await run()
        #expect(report.status == .complete)
        #expect(report.photos == PhotoProgress(items: 2, backedUp: 2))
        #expect(try files() == [path(10), path(30)])
    }

    @Test func aFileOfUnknownSizeMayNotTakeMoreThanThereIs() async throws {
        try library.change { state in
            state.items["a"] = photo(10)
            state.items["a"]!.files[0].isSizeKnown = false
        }
        let file = try #require(library.item("a")?.files.first)
        #expect(file.size == nil)
        let session = PhotoSession(library, PhotoSettings(), patience: .seconds(20))
        var known: [KnownSource] = []
        try await session.prepare(&known, nil, .init(isRun: false, stallLimit: .seconds(20), progress: { _ in }))
        let access = PhotoAccess(area: .photos, session: session)
        #expect {
            try access.open(RelativePath(path(10)), watch: SourceWatch(), CopyRoom(bytes: 5, isDownload: true)) {}
        } throws: { if case CloudError.noSpace = $0 { true } else { false } }
        #expect(try access.open(RelativePath(path(10)), watch: SourceWatch(), CopyRoom(bytes: 10, isDownload: true)) {}.facts.size == 10)
    }

    @Test func aLargeVideoOnThisMacNeedsSpaceToo() async throws {
        try library.change { state in
            state.items["small"] = photo(10, isLocal: true)
            state.items["large"] = photo(20, isLocal: true)
            state.items["large"]!.files[0].announced = 100_000_000
        }
        _ = limitSpace(to: 50_000_000)
        let report = await run()
        #expect(reasons(report) == [path(20): .waitsForLocalSpace])
        #expect(try files() == [path(10)])
        // The large one was only asked for.
        #expect(library.takeReads() == ["IMG_10.HEIC", "IMG_20.HEIC"])
    }

    /// Nobody knows before whether it is here, and it must not wait for space that it does not need.
    @Test func aLargeVideoThatStaysInICloudNeedsNoSpace() async throws {
        backup.saved.cloudMode = .localOnly
        try library.change { state in
            state.tellsWhatIsLocal = false
            state.items["large"] = photo(20)
            state.items["large"]!.files[0].announced = 100_000_000
        }
        _ = limitSpace(to: 50_000_000)
        let report = await run()
        #expect(reasons(report) == [path(20): .onlineOnly])
        #expect(report.times[.waitingForSpace] == nil)
    }

    @Test func aSilentDownloadEndsAndTheOthersGoOn() async throws {
        try library.change { state in
            for size in 1...5 { state.items["\(size)"] = photo(size) }
            state.silentItems = ["2"]
        }
        let report = await run()
        #expect(reasons(report) == [path(2): .downloadStalled])
        #expect(report.photos == PhotoProgress(items: 5, backedUp: 4))
        try library.change { $0.silentItems = [] }
        #expect(await run().status == .complete)
    }

    @Test func afterManyFailuresICloudIsNotAskedAnyMore() async throws {
        try library.change { state in
            for size in 1...40 { state.items["\(size)"] = photo(size) }
            state.items["100"] = photo(100, isLocal: true)
            state.silentItems = Set((1...40).map { "\($0)" })
        }
        let report = await run()
        #expect(try files() == [path(100)])
        let counts = Dictionary(grouping: report.omissions, by: \.reason).mapValues(\.count)
        // Up to 3 others were on their way.
        #expect(counts[.downloadStalled, default: 0] >= 12 && counts[.downloadStalled, default: 0] < 20)
        #expect(counts[.downloadStalled, default: 0] + counts[.iCloudNotAvailable, default: 0] == 40)
    }

    @Test func whatPhotosGivesUpDuringTheBackupIsFetched() async throws {
        try library.change { state in for size in 1...3 { state.items["\(size)"] = photo(size, isLocal: true) } }
        let library = library
        // The look is over by then, and nothing has been read yet.
        let report = await run { if case .photosNamed = $0 { try library.change { $0.items["1"]!.files[0].isLocal = false } } }
        #expect(report.status == .complete)
        #expect(report.downloaded.files == 1)
        try requireCopies(of: 1...3)
    }

    @Test func filesThatNeverArriveDoNotHoldUpTheOthersForGood() async throws {
        try library.change { state in
            for size in 1...40 { state.items["\(size)"] = photo(size) }
            // More than it takes to give up, because some of the others start before the last failure counts.
            state.refusedItems = Set((1...20).map { "\($0)" })
        }
        // They come first and look as if iCloud was gone.
        let first = await run()
        #expect(first.photos!.backedUp < 20)
        #expect(first.omissions.contains { $0.reason == .iCloudNotAvailable })
        // Now they come last.
        let second = await run()
        #expect(second.photos == PhotoProgress(items: 40, backedUp: 20))
        try requireCopies(of: 21...40)
    }

    @Test func aFewBadFilesAreNoReasonToStop() async throws {
        try library.change { state in
            for size in 1...12 { state.items["\(size)"] = photo(size) }
            state.refusedItems = ["1", "2", "3", "4"]
        }
        let report = await run()
        #expect(Set(report.omissions.map(\.reason)) == [.downloadFailed("refused")])
        #expect(report.photos == PhotoProgress(items: 12, backedUp: 8))
    }

    @Test func atMostFourAtOnceAndUnknownSizesAlone() async throws {
        try library.change { state in
            for size in 1...20 {
                state.items["\(size)"] = photo(size, isLocal: size.isMultiple(of: 5))
                state.items["\(size)"]!.files[0].isSizeKnown = size > 10
            }
        }
        let running = Mutex<[String: Int]>([:]), order = Mutex<[Int]>([])
        library.reading.withLock {
            $0 = { name in
                let size = Int(name.dropFirst(4).dropLast(5))!
                let isFirst = running.withLock { running in
                    running[name, default: 0] += 1
                    return running[name] == 1
                }
                if isFirst { order.withLock { $0.append(size) } }
                usleep(2_000)
                // The last piece of 4 bytes.
                running.withLock { running in
                    // The two that are known and here are copied by others, before all this.
                    let downloads = running.keys.count { name in !["IMG_15.HEIC", "IMG_20.HEIC"].contains(name) }
                    #expect(downloads <= (size > 10 ? 4 : 1))
                    if running[name]! * 4 >= size { running[name] = nil }
                }
            }
        }
        let report = await run()
        #expect(report.status == .complete)
        // Two of the unknown ones were here already.
        #expect(report.downloaded.files == 16)
        #expect(Set(order.withLock(\.self).suffix(10)) == Set(1...10))
        try requireCopies(of: 1...20)
    }

    @Test func largeVideosTakeTurns() async throws {
        try library.change { state in
            for size in 1...4 {
                state.items["\(size)"] = photo(size, isLocal: true)
                state.items["\(size)"]!.files[0].announced = 100_000_000
            }
        }
        // Enough for one of them. The contents are shorter than announced, so they are read but not backed up.
        _ = limitSpace(to: 100_001_000)
        let report = await run()
        #expect(Set(report.omissions.map(\.reason)) == [.changedWhileCopying])
        #expect(Set(library.takeReads()).count == 4)
    }

    @Test func damagedCopiesDoNotCount() async throws {
        try library.change { state in for size in 1...2 { state.items["\(size)"] = photo(size, isLocal: true) } }
        #expect(await run().photos == PhotoProgress(items: 2, backedUp: 2))
        try FileManager.default.removeItem(at: backup.set.appending(path: "Current/" + path(1)))
        #expect(await IntegrityCheck(try backup.location()).run().problems.count == 1)
        // Only iCloud has it now, and this backup may not ask there.
        try library.change { $0.items["1"]!.files[0].isLocal = false }
        backup.saved.cloudMode = .localOnly
        #expect(await run().photos == PhotoProgress(items: 2, backedUp: 1))
        backup.saved.cloudMode = .keepLocal
        #expect(await run().photos == PhotoProgress(items: 2, backedUp: 2))
        try requireCopies(of: 1...2)
    }

    @Test func aPhotoThatGrowsIsLeftForTheNextBackup() async throws {
        try library.change { state in
            state.items["a"] = photo(10)
            state.items["a"]!.files.append(.init(.editedPhoto, "Edit.jpg", "12345", isLocal: false))
            state.items["a"]!.adjusted = Date(timeIntervalSince1970: 1_719_900_000)
        }
        let library = library
        let report = await run {
            if case .photosNamed = $0 { try library.change { $0.items["a"]!.files[1].contents = Data(repeating: 0x79, count: 100) } }
        }
        #expect(report.omissions.map(\.reason) == [.changedWhileCopying])
        let second = await run()
        #expect(second.status == .complete && second.photos?.left == 0)
    }

    @Test func aStoppedBackupKnowsHowFarItGot() async throws {
        try library.change { state in for size in 1...3 { state.items["\(size)"] = photo(size, isLocal: size == 1) } }
        let running = Mutex<Task<RunReport, Never>?>(nil)
        let gate = AsyncStream.makeStream(of: Void.self)
        let task = Task { [backup, library] in
            for await _ in gate.stream { break }
            return await backup.photoCoordinator(library) { if case .downloading = $0 { running.withLock { $0?.cancel() } } }.run()
        }
        running.withLock { $0 = task }
        gate.continuation.yield()
        let report = await task.value
        #expect(report.status == .canceled)
        #expect(report.photos == PhotoProgress(items: 3, backedUp: 1))
        #expect(try await backup.catalog().photoProgress() == report.photos)
        #expect(await run().photos == PhotoProgress(items: 3, backedUp: 3))
        try requireCopies(of: 1...3)
    }

    @Test func aDestinationThatIsLostDuringADownloadIsWaitedFor() async throws {
        let place = try BackupFixture(.versioned), image = try DiskImage(in: place.root)
        let backup = try BackupFixture(.versioned, destination: image.mount)
        backup.saved.sources = [.init(photos: PhotoSettings())]
        try library.change { state in for size in 1...6 { state.items["\(size)"] = photo(size, isLocal: size == 1) } }
        let count = Mutex(0)
        let coordinator = backup.photoCoordinator(library, reconnects: Array(repeating: .milliseconds(100), count: 600)) { point in
            if case .downloading = point, count.withLock({ $0 += 1; return $0 }) == 2 { try image.detach() }
        }
        let waiting = Task {
            for await progress in coordinator.progress where progress.phase == .waitingForDestination { try image.attach() }
        }
        let report = await coordinator.run()
        try await waiting.value
        #expect(report.status == .complete, "\(String(describing: report.failure)) \(report.omissions)")
        #expect(report.photos == PhotoProgress(items: 6, backedUp: 6))
        let found = try backup.contents(of: backup.set.appending(path: "Current")).filter { $0.key.hasSuffix(".HEIC") }
        #expect(Set(found.keys) == Set((1...6).map(path)))
    }

    /// Like the real library. Everything looks as if it was here.
    @Test(arguments: [CloudMode.saveSpace, .localOnly]) func readingShowsWhatIsOnlyInICloud(mode: CloudMode) async throws {
        backup.saved.cloudMode = mode
        try library.change { state in
            state.tellsWhatIsLocal = false
            for size in 1...6 { state.items["\(size)"] = photo(size, isLocal: size.isMultiple(of: 2)) }
            // Larger than any destination, which only matters if it is downloaded.
            if mode == .localOnly {
                state.items["7"] = photo(7)
                state.items["7"]!.files[0].announced = .max / 8
            }
        }
        let preview = try await backup.photoCoordinator(library).preview()
        #expect(preview.summary.new.files == (mode == .localOnly ? 7 : 6))
        let report = await run()
        if mode == .localOnly {
            #expect(reasons(report) == [path(1): .onlineOnly, path(3): .onlineOnly, path(5): .onlineOnly, path(7): .onlineOnly])
            #expect(report.downloaded.files == 0)
            try requireCopies(of: [2, 4, 6])
        } else {
            #expect(report.status == .complete)
            #expect(report.downloaded.files == 3)
            try requireCopies(of: 1...6)
        }
        #expect(report.photos == (mode == .localOnly ? PhotoProgress(items: 7, backedUp: 3) : PhotoProgress(items: 6, backedUp: 6)))
    }

    @Test func aCrashDuringADownloadLosesNothing() async throws {
        try library.change { state in for size in 1...6 { state.items["\(size)"] = photo(size) } }
        try await backup.runUntilKilled(at: "downloading:4")
        // The other process has changed the library, too.
        let library = try FakePhotoLibrary(file: backup.photoFile)
        let report = await backup.photoCoordinator(library).run()
        #expect(report.status == .complete)
        #expect(report.photos == PhotoProgress(items: 6, backedUp: 6))
        try requireCopies(of: 1...6)
    }
}
