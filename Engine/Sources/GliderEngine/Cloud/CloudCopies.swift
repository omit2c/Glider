import Foundation
import Synchronization

/// What the copy phase needs for files in iCloud or another service, as long as the destination is there.
struct CloudLane: Sendable {
    let session: CloudSession
    /// One thread for each download at once.
    let downloads: LazyPool
    let releases: LazyPool
    let proof: CopyRelease.Proof
    let budget: Int64
    let reserve: Int64
    /// How long a small file may take to arrive.
    let patience: Duration
    /// How long macOS may take to release a file.
    let releaseTime: Duration
    /// How long a file has to be here before its release.
    let settling: Duration
    /// How often to look whether photos fit again, and how long to wait for that.
    let spaceChecks: Duration
    let spacePatience: Duration
    /// Work whose contents were on this Mac during the scan and are not any more.
    let late = LateJobs()
    /// Files that did not arrive.
    let failures = SecondChances<(work: CopyPhase.Work, reason: RunReport.Reason)>()
    /// Files that are backed up, but that macOS did not want to release yet.
    let refusals = SecondChances<Refusal>()
    /// Nothing is copied any more that is on this Mac already.
    let isAlone = Flag()

    /// macOS does not say how far a download has come. So this assumes that a connection worth waiting for
    /// brings 500 KB per second.
    fileprivate func timeLimit(for size: Int64) -> Double { patience / .seconds(1) + Double(size) / 500_000 }

    /// Nobody knows how large a new package is, so it gets ten times as long as a small file.
    fileprivate func timeLimit(forPackage known: Int64) -> Double {
        known > 0 ? timeLimit(for: known) : 10 * (patience / .seconds(1))
    }

    /// Starts its threads with the first job, because most runs have nothing to do with iCloud.
    final class LazyPool: Sendable {
        let threads: Int
        private let name: String
        private let started = Mutex<IOThreadPool?>(nil)

        init(_ name: String, threads: Int) {
            self.name = name
            self.threads = min(threads, 32)
        }

        func run<Value: Sendable>(
            stallLimit: Duration, _ work: @escaping @Sendable (IOJob) throws -> Value
        ) async throws -> Value {
            let pool = started.withLock { started in
                let pool = started ?? IOThreadPool(name: name, threads: threads, setup: OffloadedItems.neverDownload)
                started = pool
                return pool
            }
            return try await pool.run(stallLimit: stallLimit, work)
        }
    }

    final class LateJobs: Sendable {
        private let jobs = Mutex<[CloudJob]>([])
        func add(_ work: CloudJob.Work, isMissing: Bool = true) { jobs.withLock { $0.append(CloudJob(work: work, isLate: isMissing)) } }
        func take() -> [CloudJob] { jobs.withLock { jobs in defer { jobs = [] }; return jobs } }
    }
}

extension CloudLane {
    final class Flag: Sendable {
        private let value = Mutex(false)
        var isSet: Bool { value.withLock(\.self) }
        func set() { value.withLock { $0 = true } }
    }

    struct Refusal: Sendable {
        let item: RunReport.Item
        let version: Catalog.Version
        let source: ScanSource
    }

    /// What is tried once more in the end, because the service may only have been away for a while.
    final class SecondChances<Item: Sendable>: Sendable {
        private struct State {
            var isOpen = true
            var found: [Item] = []
        }

        private let state = Mutex(State())

        /// False if it had its second chance.
        func add(_ item: Item) -> Bool {
            state.withLock { state in
                guard state.isOpen else { return false }
                state.found.append(item)
                return true
            }
        }

        func close() -> [Item] {
            state.withLock { state in
                defer { state = State(isOpen: false) }
                return state.found
            }
        }
    }
}

/// Something that needs contents from a service, or was fetched before the destination was lost.
struct CloudJob: Sendable {
    enum Work: Sendable {
        case file(CopyPhase.Work)
        case package(CopyPhase.Package)
        /// Backed up already, but not released yet.
        case release(CloudSession.Download, ScanSource, Catalog.Version)
    }

    let work: Work
    var isLate = false

    /// What it takes from the budget.
    fileprivate var bytes: Int64 {
        switch work {
        case .file(let work): work.item.contentSize
        case .package(let package): isLate ? package.bytes : package.downloadBytes
        case .release(let download, _, _): download.facts.size
        }
    }

    /// Belongs to `backUpPhotos`. Photos fetches contents while they are read, and nobody can release them.
    var isPhoto: Bool { if case .file(let work) = work { work.source.access.folder == nil } else { false } }

    var downloads: Int {
        switch work {
        case .file(let work): isLate || work.item.needsDownload ? 1 : 0
        case .package(let package): isLate ? 1 : package.downloads
        case .release: 0
        }
    }

    var downloadBytes: Int64 { downloads > 0 ? bytes : 0 }

    fileprivate var item: RunReport.Item {
        switch work {
        case .file(let work): work.reportItem
        case .package(let package): .init(source: package.source.name, path: package.path.belowSource)
        case .release(let download, _, _): download.item
        }
    }

    fileprivate var place: URL {
        switch work {
        case .file(let work): work.source.access.downloadPlace
        case .package(let package): package.source.access.downloadPlace
        case .release(_, let source, _): source.url
        }
    }

    /// Counts as much as the plan has counted for it.
    fileprivate func portion(of meter: ProgressMeter) -> ProgressPortion {
        switch work {
        case .file(let work): ProgressPortion(files: 1, bytes: work.item.contentSize, of: meter)
        case .package(let package): ProgressPortion(files: package.files, bytes: package.bytes, of: meter)
        case .release: ProgressPortion(files: 0, bytes: 0, of: meter)
        }
    }
}

/// Files in iCloud take the same way as all others once they have arrived. They only have to get here
/// first, within the budget, and make room for the next ones afterwards.
extension CopyPhase {
    /// Enough to fill the batches of the ledger. All of them wait there at some point.
    private static let maximumJobs = 1024

    func backUpOnline(_ jobs: [CloudJob]) async throws {
        guard !jobs.isEmpty else { return }
        try await committingMeanwhile { try await start(jobs) }
    }

    func committingMeanwhile(_ work: @escaping @Sendable () async throws -> Void) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask(operation: work)
            // While a large file is on its way, nobody else may be left who looks at the clock.
            group.addTask {
                while true {
                    try await Task.sleep(for: .seconds(1))
                    try await gate.wait()
                    try await ledger.commitIfDue()
                }
            }
            try await group.next()
            group.cancelAll()
        }
    }

    /// Starts jobs as long as budget and space allow it.
    private func start(_ jobs: [CloudJob]) async throws {
        let budget = DownloadBudget(limit: cloud.budget, reserve: cloud.reserve)
        // The smallest first. Then most files are safe early, and nothing that would fit waits behind
        // something that does not.
        let jobs = jobs.sorted { ($0.downloadBytes, $0.item.fullPath) < ($1.downloadBytes, $1.item.fullPath) }
        try await withThrowingTaskGroup(of: Void.self) { group in
            var running = 0
            func waitForOne() async throws {
                try await group.next()
                running -= 1
            }
            // The system may take a moment to give back the space of released files.
            var delays = retryDelays[...]
            for job in jobs {
                if running == Self.maximumJobs { try await waitForOne() }
                admission: while true {
                    try await gate.wait()
                    let needed = min(job.bytes, job.isLate ? cloud.budget : .max)
                    let missing = job.downloads > 0 ? needed : 0
                    // Before looking at the disk. So whatever arrives in between counts, at worst twice.
                    let arrived = budget.arrived
                    let free = missing > 0 ? try await freeSpace(for: job) : 0
                    switch budget.take(needed, missing: missing, free: free, arrived: arrived) {
                    case .granted(let share):
                        running += 1
                        group.addTask {
                            defer { share.giveBack() }
                            try await carryOut(job, share)
                            if share.rest() { try await ledger.commitAll() }
                        }
                        break admission
                    case .overBudget where running > 0, .notEnoughSpace where running > 0: try await waitForOne()
                    case .overBudget:
                        await setAside(job, .exceedsDownloadBudget(needed: needed))
                        break admission
                    case .notEnoughSpace:
                        guard let delay = delays.popFirst() else {
                            await setAside(job, .notEnoughLocalSpace(needed: needed))
                            break admission
                        }
                        try await Task.sleep(for: delay)
                    }
                }
            }
            while try await group.next() != nil {}
        }
    }

    private func freeSpace(for job: CloudJob) async throws -> Int64 { try await freeSpace(at: job.place) }

    /// If nobody knows how much is free, nothing is.
    func freeSpace(at folder: URL) async throws -> Int64 {
        let access = cloud.session.access
        do {
            return try await cloud.releases.run(stallLimit: stallLimit) { _ in (try? access.freeSpace(at: folder)) ?? 0 }
        } catch let error as IOThreadPoolError {
            if Task.isCancelled { throw error }
            return 0
        }
    }

    private func setAside(_ job: CloudJob, _ reason: RunReport.Reason) async {
        job.portion(of: meter).finish()
        await ledger.omit([.init(item: job.item, reason: reason)])
    }

    private func carryOut(_ job: CloudJob, _ share: DownloadShare) async throws {
        try await gate.wait()
        switch job.work {
        case .file(let work):
            let portion = job.portion(of: meter)
            try await backUp(work, share, portion) {
                try await fetch(work, share)
                do { return try await stage(work, portion) } catch SourceError.offloaded {
                    // macOS has taken it back at once. Worth another try.
                    throw SourceError.changed(work.path)
                }
            }
        case .package(let package): try await backUp(package, share)
        case .release(let download, let source, let version):
            // It never holds up a batch.
            if share.rest() { try await ledger.commitAll() }
            try await release(download.item, version, in: source)
        }
    }

    // MARK: Files

    /// `stage` gets the contents from iCloud first. It is called again if that fails.
    func backUp(
        _ work: Work, _ share: DownloadShare, _ portion: ProgressPortion, _ stage: () async throws -> StagedCopy
    ) async throws {
        defer { portion.giveUp() }
        let copy: StagedCopy
        do {
            if failedFolders.contain(work.path) {
                portion.finish()
                return await ledger.omit([.init(item: work.reportItem, reason: .insideOmittedFolder)])
            }
            // The plan took it for the same file, so it did not count.
            if work.item.change == .verifyAtSource, !work.source.protection.allows(more: 1) {
                portion.finish()
                return await ledger.omit([.init(item: work.reportItem, reason: .awaitingConfirmation)])
            }
            guard try await mayReplaceCopy(of: work) else { return portion.finish() }
            copy = try await retrying(work.path, stage)
        } catch {
            guard let reason = RunReport.Reason(error) else { throw error }
            switch error {
            case CloudError.stalled, CloudError.failed, CloudError.busy, CloudError.appClosed: if cloud.failures.add((work, reason)) { return }
            default: break
            }
            portion.finish()
            return await ledger.omit([.init(item: work.reportItem, reason: reason)])
        }
        // Not only after the release, which waits for the whole batch.
        portion.finish()
        guard try await isAllowed(copy, work) else { return }
        await ledger.note(copy.losses, of: work.reportItem)
        try await publishAndRelease([[Step(copy, for: work.item, of: work.source.name, strategy)]], [work], nil, share)
    }

    /// A file that was on this Mac during the scan. It comes last, so that it holds up nobody.
    /// Returns false if there is nothing left to do for it.
    func isLeftForCloud(_ work: Work) async throws -> Bool {
        if work.item.change == .verifyAtSource, let previous = work.item.previous?.version {
            // For an offloaded file, the same size and time are enough.
            let isSame = try await smallFiles.run(stallLimit: stallLimit) { _ in
                (try? work.source.access.facts(of: work.path, kind: .file))?.hasSizeAndTime(of: previous) == true
            }
            if isSame { return false }
        }
        if cloudMode == .localOnly {
            if !work.item.isRepair { await ledger.omit([.init(item: work.reportItem, reason: .onlineOnly)]) }
            return false
        }
        cloud.late.add(.file(work))
        return true
    }

    // MARK: Downloads

    func fetch(_ work: Work, _ share: DownloadShare) async throws {
        try await fetch(work.reportItem, .file, in: work.source, share)
    }

    /// Returns once the contents are on this Mac. Whatever hangs here is the service and not the destination.
    /// A folder has to be a package, which macOS fetches as a whole.
    /// `size` is what the catalog knows of a package, or nothing.
    func fetch(
        _ item: RunReport.Item, _ kind: FileKind, size: Int64 = 0, in source: Source, _ share: DownloadShare
    ) async throws {
        let service = cloud.session.service(of: item.fullPath)
        while true {
            let round = try await ask(service)
            defer { if let round { cloud.session.finished(service, round: round) } }
            func failed(_ error: CloudError, isFinal: Bool) -> CloudError {
                cloud.session.failed(item, error, round: round, isFinal: isFinal)
                return error
            }
            do {
                return try await cloud.downloads.run(stallLimit: stallLimit) { try download(item, kind, size, in: source, share, round, $0) }
            } catch is PauseBegan {
                continue
            } catch is IOThreadPoolError where !Task.isCancelled {
                throw failed(.stalled, isFinal: true)
            } catch let error as CloudError {
                // Maybe that is why.
                lookAtApps()
                if case .stalled = error { throw failed(error, isFinal: true) }
                throw failed(error, isFinal: false)
            }
        }
    }

    /// While the file was waiting for a thread.
    private struct PauseBegan: Error {}

    /// Waits as long as the service needs a pause. Returns the number of the round, which has to be finished in the end, or
    /// nothing if the service does not answer any more.
    func ask(_ service: CloudService) async throws -> Int? {
        var wasPaused = false
        while true {
            guard try await waitForApp(of: service) else { return nil }
            switch cloud.session.ask(service) {
            case .go(let round):
                stopWaiting(wasPaused)
                return round
            case .unavailable:
                stopWaiting(wasPaused)
                return nil
            case .pause(let left):
                showWaiting()
                wasPaused = true
                try await Task.sleep(for: min(left, .seconds(1)))
            case .wait(let time): try await Task.sleep(for: time)
            }
        }
    }

    private func showWaiting() {
        // Whatever is copied meanwhile is worth more to know. Another service may still deliver.
        guard cloud.isAlone.isSet else { return }
        let hasOthers = cloud.session.hasSeveralServices
        meter.change { if !hasOthers || $0.downloadsRunning == 0 { $0.phase = .waitingForICloud } }
    }

    private func stopWaiting(_ wasWaiting: Bool) {
        // Another service may be the one that somebody waits for.
        guard wasWaiting || cloud.session.hasSeveralServices else { return }
        meter.change { if $0.phase == .waitingForICloud { $0.phase = .copying } }
    }

    // MARK: The apps of the services

    /// Looks again and again whether an app that somebody needs is running. Ends with its task.
    func watchApps() async {
        while (try? await Task.sleep(for: cloud.session.appLimits.check)) != nil, (try? await gate.wait()) != nil { lookAtApps() }
    }

    func lookAtApps() {
        for (service, change) in cloud.session.lookAtApps() {
            if change.isGone { meter.log(.appClosed(service)) }
            if change.opens { meter.log(.openingApp(service)) }
            if change.isBack { meter.log(.appIsBack(service)) }
        }
        let closed = cloud.session.closedApp
        meter.change { $0.closedApp = closed }
    }

    /// Returns at once if the app is running or none is needed. False if it did not come back.
    private func waitForApp(of service: CloudService) async throws -> Bool {
        if cloud.session.need(service) { lookAtApps() }
        var wasClosed = false
        while true {
            try await gate.wait()
            let state = cloud.session.appState(of: service)
            guard state == .closed else {
                stopWaiting(wasClosed)
                return state == .here
            }
            showWaiting()
            wasClosed = true
            try await Task.sleep(for: min(cloud.session.appLimits.check, .seconds(1)))
        }
    }

    /// What did not arrive before a pause is asked for once more.
    func retryFailedDownloads() async throws {
        var failures = cloud.failures.close()
        let isBack = { [session = cloud.session] in session.isBack(session.service(of: $0)) }
        let lost = failures.filter { !isBack($0.work.path) }
        for work in lost.map(\.work) { ProgressPortion(files: 1, bytes: work.item.contentSize, of: meter).finish() }
        await ledger.omit(lost.map { .init(item: $0.work.reportItem, reason: $0.reason) })
        failures.removeAll { !isBack($0.work.path) }
        guard !failures.isEmpty else { return }
        // If they fail again, it is about them and not about the service.
        cloud.session.noteFailures(failures.map(\.work.path))
        let jobs = failures.map { CloudJob(work: .file($0.work), isLate: true) }
        try await backUpOnline(jobs.filter { !$0.isPhoto })
        try await backUpPhotos(jobs.filter(\.isPhoto))
    }

    private func download(
        _ item: RunReport.Item, _ kind: FileKind, _ known: Int64, in source: Source, _ share: DownloadShare, _ round: Int?, _ job: IOJob
    ) throws {
        let session = cloud.session, path = item.fullPath, service = session.service(of: path)
        try gate.checkpoint(job)
        let facts = try source.access.facts(of: path, kind: kind)
        guard facts.isOffloaded else { return share.arrived(facts.size) }
        guard let round else { throw session.appState(of: service) == .here ? CloudError.unavailable : .appClosed }
        guard session.isCurrent(service, round: round) else { throw PauseBegan() }
        guard let url = source.access.folder?.url(of: path) else { throw CloudError.failed("name") }
        meter.log(.downloading(kind == .folder ? known : facts.size), path)
        let start = ContinuousClock.now
        meter.change { $0.downloadsRunning += 1 }
        defer { meter.change { $0.downloadsRunning -= 1 } }
        var returns = session.returns(of: service)
        do {
            let isWanted = try session.access.state(of: url).isDownloading
            try session.access.requestDownload(of: url)
            // If someone else wants the file on this Mac, it is not up to Glider to release it.
            if !isWanted { session.requested(item, facts) }
        } catch {
            throw CloudError(answer: error)
        }

        // Counts only its own naps while the app is there. So neither a pause nor a sleeping Mac uses up the time.
        let limit = kind == .folder ? cloud.timeLimit(forPackage: known) : cloud.timeLimit(for: facts.size)
        var waited = 0.0, nextLook = Self.lookAfter, nap = 0.02
        while try source.access.facts(of: path, kind: kind).isOffloaded {
            switch session.appState(of: service) {
            case .givenUp: throw CloudError.appClosed
            case .closed: break
            case .here:
                do {
                    let isForgotten = session.returns(of: service) != returns
                    if isForgotten { (returns, waited, nextLook) = (session.returns(of: service), 0, Self.lookAfter) }
                    // The app may also have been away for too short a time to notice.
                    if try isForgotten || waited >= nextLook && !session.access.state(of: url).isDownloading {
                        meter.log(.downloading(kind == .folder ? known : facts.size), path)
                        try session.access.requestDownload(of: url)
                    }
                } catch {
                    throw CloudError(answer: error)
                }
                if waited >= nextLook { nextLook += Self.lookAfter }
                guard waited < limit else { throw CloudError.stalled }
                waited += nap
            }
            usleep(useconds_t(nap * 1_000_000))
            nap = min(nap * 1.5, 0.25)
            try hook(.downloading(path))
            try gate.checkpoint(job)
        }
        let size = kind == .folder ? Self.size(of: url) : facts.size
        if kind == .folder { share.arrived(inFull: size) } else { share.arrived(size) }
        session.arrived(path, size: size)
        meter.log(.downloaded(size, .now - start), path)
        meter.change {
            $0.downloadsDone += 1
            $0.downloadedBytes += size
        }
    }

    /// How many seconds a download may take before Glider looks whether macOS is still busy with it.
    private static let lookAfter = 30.0

    /// Of all files in a package.
    private static func size(of package: URL) -> Int64 {
        let names = (try? FileManager.default.subpathsOfDirectory(atPath: package.path)) ?? []
        return names.reduce(0) { total, name in
            var info = stat()
            guard lstat(package.path + "/" + name, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return total }
            return total + info.st_size
        }
    }

    // MARK: Packages that exist only in iCloud

    /// What the catalog knows tells about how large the package is. Otherwise it may take half of the space
    /// that is left, so that it is neither turned down nor fetched next to many others.
    func offloadedPackage(_ entry: ScannedEntry, in source: Source, _ folder: ScanSource, mayDelete: Bool) async throws -> Package {
        var package = knownPackage(at: source.name.appending(entry.path), in: source, folder, mayDelete: mayDelete)
        package.downloads = 1
        package.downloadBytes = package.bytes
        if package.files == 0 {
            let free = try await freeSpace(at: folder.url)
            package.downloadBytes = max(1, min(cloud.budget, (free - cloud.reserve) / 2))
        }
        return package
    }

    /// Works from the catalog alone.
    private func knownPackage(at path: RelativePath, in source: Source, _ folder: ScanSource, mayDelete: Bool) -> Package {
        let root = SearchText.fold(path.bytes), below = root + [RelativePath.slash], name = source.name
        func isPart(_ entry: Catalog.Entry) -> Bool {
            let place = SearchText.fold(name.appending(entry.path).bytes)
            return place == root || place.starts(with: below)
        }
        var known = source.known
        known.open = known.open.filter(isPart)
        known.retained = known.retained.filter(isPart)
        known.mayBeEmpty = true
        let files = known.open.filter { $0.version.kind == .file }
        return Package(
            source: source, folder: folder, path: path, files: files.count, bytes: files.reduce(0) { $0 + $1.version.size }, downloads: 0,
            downloadBytes: 0, affected: 0, known: known, mayDelete: mayDelete)
    }

    func isOffloaded(_ package: Package) async throws -> Bool {
        // The source itself is never treated as a package here.
        guard package.path != package.source.name else { return false }
        do {
            return try await smallFiles.run(stallLimit: stallLimit) { _ in
                (try? package.source.access.facts(of: package.path, kind: .folder))?.isOffloaded == true
            }
        } catch IOThreadPoolError.stalled where !Task.isCancelled {
            // The source hangs, not the destination. The next look will find out.
            return false
        }
    }

    /// A package as it was when it was published, with every item in it.
    struct WholePackage: Sendable {
        let package: Package
        let facts: [RelativePath: FileFacts]
        /// False if something in it could not be backed up.
        let isComplete: Bool
    }

    /// Every file in it needs a confirmed copy, also those that this run did not have to copy.
    private func release(_ whole: WholePackage, _ recorded: [RelativePath: Catalog.Version]) async throws {
        let package = whole.package, source = package.folder
        func copyRelease(_ path: RelativePath, _ version: Catalog.Version, folder: FileFacts? = nil) -> CopyRelease {
            CopyRelease(
                session: cloud.session, store: store, proof: cloud.proof, source: source, path: path, version: version,
                patience: cloud.releaseTime, folder: folder)
        }
        var versions: [RelativePath: Catalog.Version] = [:]
        for entry in package.known.open { versions[source.name.appending(entry.path)] = entry.version }
        versions.merge(recorded) { $1 }
        var copies: [RelativePath: CopyRelease] = [:]
        for (path, facts) in whole.facts {
            guard whole.isComplete, let version = versions[path], version.kind == facts.kind,
                  facts.kind != .file || facts.hasSizeAndTime(of: version)
            else { return keep(package.path, .copyNotConfirmed) }
            if facts.kind == .file { copies[path] = copyRelease(path, version) }
        }
        guard let folder = whole.facts[package.path], let version = versions[package.path] else {
            return keep(package.path, .copyNotConfirmed)
        }
        let doubts = try await concurrently(Array(copies.values)) { try await doubt($0) }.compactMap(\.self)
        guard doubts.isEmpty else { return keep(package.path, doubts.contains(.copyDamaged) ? .copyDamaged : .copyNotConfirmed) }
        _ = try await release(copyRelease(package.path, version, folder: folder)) { [copies] in
            // Then macOS was faster, and looking into it would fetch it again.
            if try await isOffloaded(package) { return true }
            return try await isUnchanged(whole, copies)
        }
    }

    /// Reads the files whose status alone has changed.
    private func isUnchanged(_ whole: WholePackage, _ copies: [RelativePath: CopyRelease]) async throws -> Bool {
        let now = await look(at: whole.package).facts
        try Task.checkCancellation()
        guard now.count == whole.facts.count else { return false }
        var unclear: [CopyRelease] = []
        for (path, facts) in now {
            guard let before = whole.facts[path], facts.isUnchangedExceptStatus(since: before) else { return false }
            if let copy = copies[path], !facts.isUnchanged(since: before) { unclear.append(copy) }
        }
        return try await concurrently(unclear) { copy in
            let watch = SourceWatch()
            do {
                return try await cloud.releases.run(stallLimit: stallLimit) { try copy.contentsIfUnchanged($0, watch) != nil }
            } catch is SourceError { return false } catch IOThreadPoolError.stalled where watch.isWaiting && !Task.isCancelled {
                return false
            }
        }.allSatisfy(\.self)
    }

    // MARK: Releases

    private func keep(_ path: RelativePath, _ reason: RunReport.KeptReason) {
        cloud.session.keep(path, reason)
        meter.log(.kept(reason), path)
    }

    /// Publishes copies with the next batch and then releases what Glider may release. Any error concerns
    /// the whole run.
    func publishAndRelease(
        _ sequence: StepSequence, _ copies: [Work], _ package: WholePackage? = nil, _ share: DownloadShare
    ) async throws {
        let copies = copies.filter { cloud.session.download($0.path) != nil }
        let package = package.flatMap { cloud.session.download($0.package.path) == nil ? nil : $0 }
        if let package, sequence.allSatisfy(\.isEmpty) {
            if share.rest() { try await ledger.commitAll() }
            return try await release(package, [:])
        }
        guard !copies.isEmpty || package != nil else {
            await ledger.add(sequence)
            return try await ledger.commitIfDue()
        }
        let results = await ledger.addAndWatch(sequence)
        // Without this, a full budget would wait for a batch that nobody can fill.
        if share.rest() { try await ledger.commitAll() } else { try await ledger.commitIfDue() }
        guard let batch = await results.first(where: { _ in true }) else {
            try Task.checkCancellation()
            return try await ledger.commitIfDue()   // throws what went wrong
        }
        var recorded: [RelativePath: Catalog.Version] = [:]
        var isComplete = true
        for (step, outcome) in batch {
            if !outcome.problems.isEmpty { isComplete = false }
            if let version = outcome.published { recorded[step.source.appending(step.path)] = version }
        }
        _ = try await concurrently(copies) { [recorded] work in
            // Otherwise it was not published, and the report says why.
            if let version = recorded[work.path], let folder = work.source.access.folder {
                try await release(work.reportItem, version, in: folder)
            }
        }
        if let package {
            let isComplete = package.isComplete && isComplete
            try await release(.init(package: package.package, facts: package.facts, isComplete: isComplete), recorded)
        }
    }

    private func release(
        _ item: RunReport.Item, _ version: Catalog.Version, in source: ScanSource, delays: [Duration]? = nil
    ) async throws {
        let path = item.fullPath
        let release = CopyRelease(
            session: cloud.session, store: store, proof: cloud.proof, source: source, path: path, version: version,
            patience: cloud.releaseTime)
        if let doubt = try await doubt(release) { return keep(path, doubt) }
        if let facts = try await self.release(release, orLater: .init(item: item, version: version, source: source), delays: delays) {
            await ledger.noteRelease(of: item, facts)
        }
    }

    /// The app of a service may have been closed and be back by now. If it still refuses the first file after a while, the
    /// others get only one attempt.
    func retryRefusedReleases() async throws {
        let refusals = cloud.refusals.close()
        guard let first = refusals.first else { return }
        // Those of an earlier batch may still wait for their entry in the catalog.
        try await ledger.commitAll()
        try await release(first.item, first.version, in: first.source, delays: retryDelays)
        let delays = cloud.session.isKept(first.item) ? [] : retryDelays
        _ = try await concurrently(Array(refusals.dropFirst())) { try await release($0.item, $0.version, in: $0.source, delays: delays) }
    }

    /// A damaged copy is more than a reason to keep the local file: the backup does not have the contents.
    private func doubt(_ release: CopyRelease) async throws -> RunReport.KeptReason? {
        try await gate.wait()
        if cloud.proof == .readBack { meter.log(.readingBack(release.version.size), release.path) }
        let doubt = try await cloud.releases.run(stallLimit: stallLimit) { try release.doubt($0) }
        if doubt == .copyDamaged {
            await ledger.omit([.init(item: .init(source: release.source.name, path: release.path.belowSource), reason: .copyDamaged)])
        }
        return doubt
    }

    /// Once the copy is confirmed. Returns what the source says afterwards, or nothing if the contents stay.
    /// `isUnchanged` comes before each attempt. `later` is for the end of the run, if macOS may only refuse for now.
    private func release(
        _ release: CopyRelease, orLater later: CloudLane.Refusal? = nil, delays: [Duration]? = nil,
        isUnchanged: () async throws -> Bool = { true }
    ) async throws -> FileFacts? {
        let session = cloud.session, path = release.path, service = session.service(of: path)
        // Released right after its arrival, macOS fetches a file once more, by the same request.
        if let arrived = session.download(path)?.arrived {
            try await Task.sleep(until: arrived + cloud.settling, clock: .continuous)
        }
        var reason = RunReport.KeptReason.unfinished
        for delay in [nil] + (delays ?? retryDelays) {
            if let delay { try await Task.sleep(for: delay) }
            _ = try await waitForApp(of: service)
            guard try await isUnchanged() else {
                reason = .sourceChanged
                break
            }
            let watch = SourceWatch()
            do {
                let outcome = try await cloud.releases.run(stallLimit: stallLimit) { try release.attempt($0, watch, hook) }
                switch outcome {
                case .released(let facts):
                    session.released(path)
                    meter.log(.released, path)
                    return facts
                case .kept(let why): reason = why
                }
            } catch IOThreadPoolError.stalled where watch.isWaiting && !Task.isCancelled {
                keep(path, .refused("no answer"))
                return nil
            }
            guard reason.mayPass else { break }
        }
        // It still counts as unfinished then.
        if let later, reason.isRefusal, service.mayRefuseForNow, cloud.refusals.add(later) { return nil }
        if reason.isRefusal, session.appState(of: service) != .here { reason = .appClosed }
        keep(path, reason)
        return nil
    }

    /// Files that were backed up before the destination was lost. This plan has no other work for them.
    func releasesOnly(_ sources: [Source], besides jobs: [CloudJob]) -> [CloudJob] {
        var left = cloud.session.unreleased
        for job in jobs {
            switch job.work {
            case .file(let work): left[work.path] = nil
            case .package(let package): left = left.filter { !$0.key.isInside(package.path) }
            case .release: break
            }
        }
        guard !left.isEmpty else { return [] }
        return sources.flatMap { source -> [CloudJob] in
            guard let folder = source.access.folder else { return [] }
            return source.known.open.compactMap { entry in
                let path = source.name.appending(entry.path)
                guard let download = left[path] else { return nil }
                if entry.version.kind == .folder {
                    // Everything in it was counted before.
                    let known = knownPackage(at: path, in: source, folder, mayDelete: false).known
                    return CloudJob(work: .package(Package(
                        source: source, folder: folder, path: path, files: 0, bytes: 0, downloads: 0, downloadBytes: download.size, affected: 0,
                        known: known, mayDelete: false)))
                }
                return CloudJob(work: .release(download, folder, entry.version))
            }
        }
    }
}

extension RunReport.KeptReason {
    /// A new state needs a few seconds to get to iCloud.
    fileprivate var mayPass: Bool {
        switch self {
        case .stillDownloading, .notUploaded, .refused: true
        default: false
        }
    }
}

extension StepOutcome {
    /// The copy that is in `Current` now because of this step.
    fileprivate var published: Catalog.Version? {
        for change in changes {
            switch change {
            case .added(let version), .replaced(let version, _), .repaired(let version): return version
            default: continue
            }
        }
        return nil
    }
}
