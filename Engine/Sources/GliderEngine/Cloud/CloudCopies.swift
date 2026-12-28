import Foundation
import Synchronization

/// What the copy phase needs for files in iCloud, as long as the destination is there.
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
    /// Work whose contents were on this Mac during the scan and are not any more.
    let late = LateJobs()

    /// macOS does not say how far a download has come. So this assumes that a connection worth waiting for
    /// brings 500 KB per second.
    fileprivate func timeLimit(for size: Int64) -> Double { patience / .seconds(1) + Double(size) / 500_000 }

    /// So many files in a row, and iCloud does not answer at all.
    fileprivate var maximumFailures: Int { 3 * max(4, downloads.threads) }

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
        func add(_ work: CloudJob.Work) { jobs.withLock { $0.append(CloudJob(work: work, isLate: true)) } }
        func take() -> [CloudJob] { jobs.withLock { jobs in defer { jobs = [] }; return jobs } }
    }
}

/// Something that needs contents from iCloud, or was fetched before the destination was lost.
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
        case .package(let package): .init(source: package.source.scan.name, path: package.path.belowSource)
        case .release(let download, _, _): download.item
        }
    }

    fileprivate var folder: URL {
        switch work {
        case .file(let work): work.source.scan.url
        case .package(let package): package.source.scan.url
        case .release(_, let source, _): source.url
        }
    }

    /// Counts as much as the plan has counted for it. What comes late was counted before.
    fileprivate func portion(of meter: ProgressMeter) -> ProgressPortion {
        if !isLate {
            switch work {
            case .file(let work): return ProgressPortion(files: 1, bytes: work.item.contentSize, of: meter)
            case .package(let package): return ProgressPortion(files: package.files, bytes: package.bytes, of: meter)
            case .release: break
            }
        }
        return ProgressPortion(files: 0, bytes: 0, of: meter)
    }
}

/// Files in iCloud take the same way as all others once they have arrived. They only have to get here
/// first, within the budget, and make room for the next ones afterwards.
extension CopyPhase {
    /// Enough to fill the batches of the ledger. All of them wait there at some point.
    private static let maximumJobs = 1024

    func backUpOnline(_ jobs: [CloudJob]) async throws {
        guard !jobs.isEmpty else { return }
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { try await start(jobs) }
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

    /// If nobody knows how much is free, nothing is.
    private func freeSpace(for job: CloudJob) async throws -> Int64 {
        let access = cloud.session.access, folder = job.folder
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
        case .file(let work): try await backUp(work, share, job.portion(of: meter))
        case .package(let package): try await backUp(package, share, isLate: job.isLate)
        case .release(let download, let source, let version):
            // It never holds up a batch.
            if share.rest() { try await ledger.commitAll() }
            try await release(download.item, version, in: source)
        }
    }

    // MARK: Files

    private func backUp(_ work: Work, _ share: DownloadShare, _ portion: ProgressPortion) async throws {
        defer { portion.finish() }
        let copy: StagedCopy
        do {
            if failedFolders.contain(work.path) {
                return await ledger.omit([.init(item: work.reportItem, reason: .insideOmittedFolder)])
            }
            // The plan took it for the same file, so it did not count.
            if work.item.change == .verifyAtSource, !work.source.protection.allows(more: 1) {
                return await ledger.omit([.init(item: work.reportItem, reason: .awaitingConfirmation)])
            }
            copy = try await retrying {
                try await fetch(work, share)
                do { return try await stage(work, portion) } catch SourceError.offloaded {
                    // macOS has taken it back at once. Worth another try.
                    throw SourceError.changed(work.path)
                }
            }
        } catch {
            guard let reason = RunReport.Reason(error) else { throw error }
            return await ledger.omit([.init(item: work.reportItem, reason: reason)])
        }
        await ledger.note(copy.losses, of: work.reportItem)
        try await publishAndRelease([[Step(copy, for: work.item, of: work.source.scan.name, strategy)]], [work], share)
    }

    /// A file that was on this Mac during the scan. It comes last, so that it holds up nobody.
    func leaveForCloud(_ work: Work) async throws {
        if work.item.change == .verifyAtSource, let previous = work.item.previous?.version {
            // For an offloaded file, the same size and time are enough.
            let isSame = try await smallFiles.run(stallLimit: stallLimit) { _ in
                (try? SourceFile.facts(of: work.path, in: work.source.scan))?.hasSizeAndTime(of: previous) == true
            }
            if isSame { return }
        }
        if cloudMode == .localOnly {
            await ledger.omit([.init(item: work.reportItem, reason: .onlineOnly)])
        } else {
            cloud.late.add(.file(work))
        }
    }

    // MARK: Downloads

    /// Returns once the contents are on this Mac. Whatever hangs here is iCloud and not the destination.
    func fetch(_ work: Work, _ share: DownloadShare) async throws {
        try await gate.wait()
        do {
            try await cloud.downloads.run(stallLimit: stallLimit) { try download(work, share, $0) }
        } catch is IOThreadPoolError where !Task.isCancelled {
            cloud.session.failed(work.reportItem)
            throw CloudError.stalled
        } catch let error as CloudError {
            cloud.session.failed(work.reportItem)
            throw error
        }
    }

    private func download(_ work: Work, _ share: DownloadShare, _ job: IOJob) throws {
        let session = cloud.session, source = work.source.scan
        try gate.checkpoint(job)
        let facts = try SourceFile.facts(of: work.path, in: source)
        guard facts.isOffloaded else { return share.arrived(facts.size) }
        guard session.failuresInARow < cloud.maximumFailures else { throw CloudError.unavailable }
        guard let url = source.url(of: work.path) else { throw CloudError.failed("name") }
        meter.change { $0.downloadsRunning += 1 }
        defer { meter.change { $0.downloadsRunning -= 1 } }
        do {
            let isWanted = try session.access.state(of: url).isDownloading
            try session.access.requestDownload(of: url)
            // If someone else wants the file on this Mac, it is not up to Glider to release it.
            if !isWanted { session.requested(work.reportItem, facts) }
        } catch {
            throw CloudError.failed(CloudError.describe(error))
        }

        // Counts only its own naps. So neither a pause nor a sleeping Mac uses up the time.
        let limit = cloud.timeLimit(for: facts.size)
        var waited = 0.0, nap = 0.02
        while try SourceFile.facts(of: work.path, in: source).isOffloaded {
            guard waited < limit else { throw CloudError.stalled }
            usleep(useconds_t(nap * 1_000_000))
            waited += nap
            nap = min(nap * 1.5, 0.25)
            try hook(.downloading(work.path))
            try gate.checkpoint(job)
        }
        share.arrived(facts.size)
        session.arrived(work.path, size: facts.size)
        meter.change {
            $0.downloadsDone += 1
            $0.downloadedBytes += facts.size
        }
    }

    // MARK: Releases

    /// Publishes copies with the next batch and then releases what Glider may release. Any error concerns
    /// the whole run.
    func publishAndRelease(_ sequence: StepSequence, _ copies: [Work], _ share: DownloadShare) async throws {
        let copies = copies.filter { cloud.session.download($0.path) != nil }
        guard !copies.isEmpty else {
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
        for (step, outcome) in batch {
            if let version = outcome.published { recorded[step.source.appending(step.path)] = version }
        }
        _ = try await concurrently(copies) { [recorded] work in
            // Otherwise it was not published, and the report says why.
            if let version = recorded[work.path] { try await release(work.reportItem, version, in: work.source.scan) }
        }
    }

    private func release(_ item: RunReport.Item, _ version: Catalog.Version, in source: ScanSource) async throws {
        let session = cloud.session, path = item.fullPath
        let release = CopyRelease(
            session: session, store: store, proof: cloud.proof, source: source, path: path, version: version,
            patience: cloud.releaseTime)
        try await gate.wait()
        guard try await cloud.releases.run(stallLimit: stallLimit, { try release.isConfirmed($0) }) else {
            return session.keep(path, .copyNotConfirmed)
        }
        // Released right after its arrival, macOS fetches a file once more, by the same request.
        if let arrived = session.download(path)?.arrived {
            try await Task.sleep(until: arrived + cloud.settling, clock: .continuous)
        }
        var reason = RunReport.KeptReason.unfinished
        for delay in [nil] + retryDelays {
            if let delay { try await Task.sleep(for: delay) }
            try await gate.wait()
            let watch = SourceWatch()
            do {
                let outcome = try await cloud.releases.run(stallLimit: stallLimit) { try release.attempt($0, watch, hook) }
                switch outcome {
                case .released(let facts):
                    session.released(path)
                    return await ledger.noteRelease(of: item, facts)
                case .kept(let why): reason = why
                }
            } catch IOThreadPoolError.stalled where watch.isWaiting && !Task.isCancelled {
                return session.keep(path, .refused("no answer"))
            }
            guard reason.mayPass else { break }
        }
        session.keep(path, reason)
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
        return sources.flatMap { source in
            source.known.open.compactMap { entry in
                left[source.scan.name.appending(entry.path)].map { CloudJob(work: .release($0, source.scan, entry.version)) }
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
            case .added(let version), .replaced(let version, _): return version
            default: continue
            }
        }
        return nil
    }
}
