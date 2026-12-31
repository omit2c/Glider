import Foundation
import Synchronization
import Testing
@testable import GliderEngine

/// An iCloud that is away or wants fewer requests for a while.
@Suite(.timeLimit(.minutes(2))) struct CloudPauseTests {
    // MARK: When to ask

    private struct Clock {
        var pauses: CloudPauses
        var now = ContinuousClock.now

        init(_ delays: Int...) { pauses = CloudPauses(delays.map { .seconds($0) }) }

        /// Moves on to the end of a pause and tells how long it was, or nothing without one.
        mutating func skipPause() -> Duration? {
            guard case .pause(let left) = pauses.ask(at: now) else { return nil }
            now += left
            return left
        }

        mutating func ask() -> Int? {
            guard case .go(let round) = pauses.ask(at: now) else { return nil }
            return round
        }

        mutating func fail(_ failure: CloudPauses.Failure = .init(isFinal: true)) {
            guard let round = ask() else { return }
            pauses.failed(failure, round: round, limit: 12, at: now)
            pauses.finished(round: round)
        }

        mutating func arrive() {
            guard let round = ask() else { return }
            pauses.arrived(limit: 12)
            pauses.finished(round: round)
        }
    }

    @Test func manyFailuresInARowLeadToLongerAndLongerPauses() {
        var clock = Clock(30, 60)
        for _ in 0..<11 { clock.fail() }
        #expect(clock.skipPause() == nil)
        clock.pauses.finished(round: 0)
        clock.fail()
        #expect(clock.skipPause() == .seconds(30))
        // One file is enough to see that nothing has changed.
        clock.fail()
        #expect(clock.skipPause() == .seconds(60))
        clock.fail()
        #expect(clock.pauses.isGivenUp && clock.pauses.ask(at: clock.now) == .unavailable)
    }

    @Test func oneAtATimeUntilEnoughHasArrived() throws {
        var clock = Clock(30, 60)
        clock.fail(.init(busy: CloudBusy(retryAfter: nil, answer: "busy")))
        #expect(clock.skipPause() == .seconds(30))
        let asked = clock.ask(), round = try #require(asked)
        guard case .wait = clock.pauses.ask(at: clock.now) else { Issue.record("Two at once"); return }
        clock.pauses.arrived(limit: 12)
        clock.pauses.finished(round: round)
        for _ in 0..<11 { clock.arrive() }
        #expect(clock.ask() != nil && clock.ask() != nil)
        // The pauses start over.
        clock.fail(.init(busy: CloudBusy(retryAfter: nil, answer: "busy")))
        #expect(clock.skipPause() == .seconds(30))
    }

    @Test func iCloudMaySayHowLong() {
        var clock = Clock(30, 60)
        clock.fail(.init(busy: CloudBusy(retryAfter: .seconds(200), answer: "busy")))
        #expect(clock.skipPause() == .seconds(200))
        clock.fail(.init(busy: CloudBusy(retryAfter: .seconds(5), answer: "busy")))
        #expect(clock.skipPause() == .seconds(60))
    }

    @Test func aLittleAfterEachPauseIsEnoughToGoOn() {
        var clock = Clock(30, 60)
        for pause in [30, 60, 60, 60, 60] {
            clock.arrive()
            clock.fail(.init(busy: CloudBusy(retryAfter: nil, answer: "busy")))
            #expect(clock.skipPause() == .seconds(pause))
        }
    }

    @Test func whatBeganBeforeAPauseDoesNotCount() throws {
        var clock = Clock(30, 60)
        let asked = clock.ask(), round = try #require(asked)
        clock.fail(.init(busy: CloudBusy(retryAfter: nil, answer: "busy")))
        clock.pauses.failed(.init(busy: CloudBusy(retryAfter: nil, answer: "busy")), round: round, limit: 12, at: clock.now)
        #expect(clock.skipPause() == .seconds(30))
        #expect(clock.ask() != nil)
    }

    /// Otherwise a few files that never arrive would hold up every backup.
    @Test func filesThatFailedLastTimeLeadToNoPause() {
        var clock = Clock(30, 60)
        for _ in 0..<12 { clock.fail(.init(isFinal: true, isKnown: true)) }
        #expect(clock.pauses.isGivenUp && clock.pauses.round == 0)
    }

    @Test func recognizesABusyICloudBehindOtherErrors() {
        func error(_ code: Int, _ info: [String: Any] = [:]) -> NSError {
            let cause = NSError(domain: "CKErrorDomain", code: code, userInfo: info)
            return NSError(domain: "PHPhotosErrorDomain", code: 3169, userInfo: [NSUnderlyingErrorKey: cause, NSLocalizedDescriptionKey: "secret.jpg"])
        }
        #expect(CloudBusy(error(7, ["CKRetryAfter": 42.0])) == CloudBusy(retryAfter: .seconds(42), answer: "PHPhotosErrorDomain 3169, CKErrorDomain 7"))
        #expect(CloudBusy(error(6))?.retryAfter == nil && CloudBusy(error(6)) != nil)
        #expect(CloudBusy(error(11)) == nil)
        #expect(CloudBusy(NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)) == nil)
    }

    // MARK: Whole backups

    private func photo(_ size: Int) -> FakePhotoLibrary.Item {
        .init([.init(.photo, "IMG_\(size).HEIC", String(repeating: "x", count: size), isLocal: false)], created: Date(timeIntervalSince1970: 1_719_831_600))
    }

    private func photoBackup(_ count: Int) throws -> (BackupFixture, FakePhotoLibrary) {
        let backup = try BackupFixture(.versioned)
        backup.saved.sources = [.init(photos: PhotoSettings())]
        let library = try FakePhotoLibrary(file: backup.photoFile)
        try library.change { state in for size in 1...count { state.items["\(size)"] = photo(size) } }
        return (backup, library)
    }

    /// Calls `body` as soon as the backup waits for iCloud.
    private func onPause(_ coordinator: RunCoordinator, _ body: @escaping @Sendable () throws -> Void) -> Task<Bool, any Error> {
        Task {
            var wasWaiting = false
            for await progress in coordinator.progress where progress.phase == .waitingForICloud && !wasWaiting {
                wasWaiting = true
                try body()
            }
            return wasWaiting
        }
    }

    @Test func aBusyICloudGetsAPauseAndLosesNothing() async throws {
        let (backup, library) = try photoBackup(40)
        // Every tenth request is one too many, and nothing works for a while then.
        let requests = Mutex(0), end = Mutex(ContinuousClock.now), tooEarly = Mutex(0)
        library.reading.withLock {
            $0 = { _ in
                if end.withLock({ .now < $0 }) {
                    tooEarly.withLock { $0 += 1 }
                    throw CloudBusy(retryAfter: .milliseconds(100), answer: "busy")
                }
                // About one in five pieces of this backup.
                guard requests.withLock({ $0 += 1; return $0.isMultiple(of: 40) }) else { return }
                end.withLock { $0 = .now + .milliseconds(80) }
                throw CloudBusy(retryAfter: .milliseconds(100), answer: "busy")
            }
        }
        let report = await backup.photoCoordinator(library, pauses: [.milliseconds(5), .milliseconds(5)]).run()
        #expect(report.status == .complete, "\(report.omissions)")
        #expect(report.photos == PhotoProgress(items: 40, backedUp: 40))
        #expect(report.times[.waitingForICloud] != nil)
        // Only those that were on their way when a pause began.
        #expect(tooEarly.withLock(\.self) <= 3 * (requests.withLock(\.self) / 40))
    }

    @Test func whatFailedBeforeThePauseIsAskedForAgain() async throws {
        let (backup, library) = try photoBackup(30)
        try library.change { $0.refusedItems = Set((1...30).map { "\($0)" }) }
        let coordinator = backup.photoCoordinator(library, pauses: Array(repeating: .milliseconds(500), count: 6))
        let pause = onPause(coordinator) { try library.change { $0.refusedItems = [] } }
        let report = await coordinator.run()
        #expect(try await pause.value)
        #expect(report.status == .complete, "\(report.omissions)")
        #expect(report.photos == PhotoProgress(items: 30, backedUp: 30))
    }

    @Test func afterAllPausesTheBackupGivesUp() async throws {
        let (backup, library) = try photoBackup(40)
        try library.change { $0.refusedItems = Set((1...40).map { "\($0)" }) }
        let report = await backup.photoCoordinator(library, pauses: [.milliseconds(20), .milliseconds(20)]).run()
        let counts = Dictionary(grouping: report.omissions, by: \.reason).mapValues(\.count)
        // 12 before the first pause and one after each. Up to 3 others were on their way.
        #expect((14...17).contains(counts[.downloadFailed("refused"), default: 0]))
        #expect(report.omissions.count == 40 && counts[.iCloudNotAvailable] == 40 - counts[.downloadFailed("refused"), default: 0])
    }

    @Test func filesInICloudDriveWaitAsWell() async throws {
        let backup = try BackupFixture(.mirror), names = (0..<60).map { "\($0)" }
        for name in names {
            try backup.write(name, to: name)
            try backup.offload(name)
        }
        backup.cloud.change { $0.failing = Set(names) }
        let coordinator = backup.coordinator(pauses: Array(repeating: .milliseconds(500), count: 6))
        let pause = onPause(coordinator) { backup.cloud.change { $0.failing = [] } }
        let report = await coordinator.run()
        #expect(try await pause.value)
        #expect(report.status == .complete, "\(report.omissions)")
        #expect(try backup.current().count == 60)
        #expect(report.released.files == 60)
    }

    @Test func aStopDuringAPauseTakesNoTime() async throws {
        let (backup, library) = try photoBackup(20)
        library.reading.withLock { $0 = { _ in throw CloudBusy(retryAfter: nil, answer: "busy") } }
        let coordinator = backup.photoCoordinator(library, pauses: [.seconds(600)])
        let running = Task { await coordinator.run() }
        let pause = onPause(coordinator) { running.cancel() }
        #expect(await running.value.status == .canceled)
        #expect(try await pause.value)
    }

    // MARK: A large library

    /// All of its items are only in iCloud, and there can be far too many for `FakePhotoLibrary`.
    private final class LargeLibrary: PhotoLibrary {
        struct Calls {
            var identified: [Int] = []
            var identifiedBeforeCopying = 0
            var delivered = 0
            var busyUntil = ContinuousClock.now
            var pauses = 0
        }

        static let photos = 400
        let count: Int
        let calls = Mutex(Calls())
        let isCopying = Mutex(false)
        let hasIdentifiers: Bool

        init(_ count: Int, hasIdentifiers: Bool = true) {
            self.count = count
            self.hasIdentifiers = hasIdentifiers
        }

        func requireAccess() {}
        func changeToken() -> Data { Data([1]) }
        func deletedItems(since token: Data) -> Set<String>? { [] }
        func items(_ body: (PhotoItem) throws -> Void) throws { for number in 0..<count { try body(item(number)) } }
        func item(_ id: String) -> PhotoItem? { Int(id).map(item) }
        func albums() -> [PhotoAlbum] { [] }
        func sharedAlbums(_ body: (PhotoItem) throws -> Void) -> [PhotoAlbum] { [] }
        func isLocal(_ file: PhotoFile, of item: String) -> Bool { false }

        func cloudIdentifiers(of ids: [String]) -> [String: String] {
            let isCopying = isCopying.withLock(\.self)
            calls.withLock {
                $0.identified.append(ids.count)
                if !isCopying { $0.identifiedBeforeCopying += ids.count }
            }
            return hasIdentifiers ? Dictionary(uniqueKeysWithValues: ids.map { ($0, "cloud \($0)") }) : [:]
        }

        /// Every hundredth request is one too many.
        func read(
            _ file: PhotoFile, of item: String, downloading: Bool, waiting: (Duration) throws -> Void, _ body: (Data) throws -> Void
        ) throws {
            try calls.withLock {
                guard .now >= $0.busyUntil else { throw CloudBusy(retryAfter: nil, answer: "busy") }
                $0.delivered += 1
                guard $0.delivered.isMultiple(of: 100) else { return }
                $0.busyUntil = .now + .milliseconds(50)
                $0.pauses += 1
                throw CloudBusy(retryAfter: .milliseconds(60), answer: "busy")
            }
            try body(Data("contents".utf8))
        }

        /// Videos, except for a few photos all over the library.
        private func item(_ number: Int) -> PhotoItem {
            let isPhoto = number.isMultiple(of: count / Self.photos)
            let file = PhotoFile(role: isPhoto ? .photo : .video, name: "IMG_\(number).\(isPhoto ? "HEIC" : "MOV")", size: 8)
            return PhotoItem(id: "\(number)", created: Date(timeIntervalSince1970: 1_400_000_000 + Double(number) * 3_000), files: [file])
        }
    }

    /// Copying 100,000 files takes too long here, so the preset leaves out most of them. The look at the library, the catalog
    /// and the lists have to cope with all.
    @Test(.timeLimit(.minutes(5))) func aLargeLibraryWithABusyICloud() async throws {
        let backup = try BackupFixture(.versioned), library = LargeLibrary(100_000)
        var settings = PhotoSettings()
        settings.exclusions.kinds = [.videos]
        backup.saved.sources = [.init(photos: settings)]
        let coordinator = backup.photoCoordinator(library, pauses: Array(repeating: .milliseconds(20), count: 6)) {
            if case .photosNamed = $0 { library.isCopying.withLock { $0 = true } }
        }
        let report = await coordinator.run()
        #expect(report.status == .complete, "\(report.omissions.prefix(5)) \(String(describing: report.failure))")
        #expect(report.copied.files >= LargeLibrary.photos)
        #expect(report.times[.waitingForICloud] != nil)
        let calls = library.calls.withLock(\.self)
        #expect(calls.pauses >= 4)
        // Nobody waits for them before the first copy, and nobody asks for too many at once.
        #expect(calls.identifiedBeforeCopying == 0)
        #expect(calls.identified.max() == 100 && calls.identified.reduce(0, +) == library.count)
        #expect(try await backup.catalog().photoRegistry().photos.allSatisfy { $0.cloudID == "cloud \($0.id)" })
    }

    @Test func aLibraryWithoutICloudIsNotAskedForLong() async throws {
        let library = LargeLibrary(2_000, hasIdentifiers: false)
        let session = PhotoSession(library, PhotoSettings(), patience: .seconds(20))
        var known: [KnownSource] = []
        try await session.prepare(&known, nil, .init(isRun: true, stallLimit: .seconds(60), progress: { _ in }))
        try await session.identify(Catalog(at: FileManager.default.temporaryDirectory.appending(path: "\(UUID()).sqlite")), stallLimit: .seconds(20))
        #expect(library.calls.withLock(\.identified) == Array(repeating: 100, count: 5))
    }
}
