import Foundation

public struct IntegrityReport: Sendable {
    public struct Problem: Hashable, Sendable {
        public let version: Catalog.Entry
        /// Starts with the name of the source, as in `Current`.
        public let path: RelativePath
        /// `missing`, `damaged` or `unreadable`.
        public let reason: RestoreProblem
    }

    /// Versions whose copies match the catalog.
    public internal(set) var intact = ChangePlan.Total()
    /// Versions that cannot be restored, by path.
    public internal(set) var problems: [Problem] = []
    /// Looked wrong while a backup was under way, or before the check was stopped. Another check tells.
    public internal(set) var uncertain: [Problem] = []
    public internal(set) var wasCanceled = false
    /// Why the check ended early.
    public internal(set) var failure: (any Error)?
}

/// Reads every copy of a backup set again and compares it with the catalog. Use a new one for each check.
///
/// It changes nothing at the destination and may run next to a backup, but not next to a cleanup. A backup
/// moves files while they are read, so whatever looks wrong is looked at again in the end. It only counts as
/// a problem if no backup was under way then. Canceling the task stops the check.
///
/// With a `Part`, it reads only what is due, and again whatever was wrong the last time.
public final class IntegrityCheck: Sendable {
    /// The phase is `checking`.
    public var progress: AsyncStream<RunProgress> { meter.stream }
    /// What has happened since the last call, step by step.
    public func takeActivity() -> [Activity] { meter.takeActivity() }

    public struct Part: Sendable {
        /// Every copy should be read once in this time.
        public var period: TimeInterval = 30 * 86_400
        /// Nothing new is started after this time, so that a slow server does not take all day. The next part
        /// is larger then.
        public var limit = Duration.seconds(600)

        public init() {}
    }

    private let location: BackupSetLocation
    private let part: Part?
    private let now: Date
    private let throttle: Throttle?
    private let stallLimit = RunCoordinator.stallLimit
    private let meter = ProgressMeter()
    private let gate = PauseGate()
    private let pool = IOThreadPool(name: "Glider check", threads: ConcurrencyLimits.small.start)

    public init(_ location: BackupSetLocation, part: Part? = nil, now: Date = .now, throttle: Throttle? = nil) {
        self.location = location
        self.part = part
        self.now = now
        self.throttle = throttle
    }

    // MARK: Pause

    public var isPaused: Bool { gate.isPaused }

    /// Also stops in the middle of a file.
    public func pause() {
        gate.isPaused = true
        meter.change { $0.isPaused = true }
    }

    public func resume() {
        meter.change { $0.isPaused = false }
        gate.isPaused = false
    }

    // MARK: Check

    public func run() async -> IntegrityReport {
        meter.start()
        defer { meter.stop() }
        var report = IntegrityReport()
        do {
            // Keeps a cleanup from deleting what is still to be read.
            let lock = try location.lockForReading()
            defer { lock.release() }
            try await check(location.openCatalog(), &report)
        } catch {
            report.wasCanceled = error is CancellationError || Task.isCancelled
            if !report.wasCanceled { report.failure = error }
        }
        report.problems.sort { ($0.path, $0.version.id) < ($1.path, $1.version.id) }
        report.uncertain.sort { ($0.path, $0.version.id) < ($1.path, $1.version.id) }
        return report
    }

    private func check(_ catalog: Catalog, _ report: inout IntegrityReport) async throws {
        let reader = try await CopyReader(location, catalog, pool, stallLimit: stallLimit, throttle: throttle)
        // It would miss everything the other Mac has moved.
        guard try await !reader.isCatalogOutdated() else { throw RunFailure.outdatedCatalog }
        var record = CheckRecord.read(location.checkRecord) ?? CheckRecord(now: now)
        // Something that is not good any more has to stay known, also if this check is stopped.
        let selection = try await select(from: catalog, &record), entries = selection.known + selection.next
        let began = ContinuousClock.now
        meter.change {
            $0.phase = .checking
            $0.filesTotal = entries.count
            $0.bytesTotal = entries.reduce(0) { $0 + ($1.version.kind == .file ? $1.version.size : 0) }
        }
        var suspects: [IntegrityReport.Problem] = [], skipped: Set<Catalog.Entry.ID> = []
        // In parts, so that a check that is stopped can still tell what it has found.
        for start in stride(from: 0, to: entries.count, by: 1_024) {
            let part = Array(entries[start..<min(start + 1_024, entries.count)])
            let results: [(Catalog.Entry, Finding)]
            do {
                results = try await concurrently(part) { entry in
                    // The first one is always read, or a part might never get anywhere.
                    if let limit = self.part?.limit, entry.id != selection.next.first?.id, ContinuousClock.now - began >= limit {
                        return (entry, .skipped)
                    }
                    return try await (entry, self.problem(with: entry, reader).map(Finding.problem) ?? .intact)
                }
            } catch {
                report.uncertain = suspects
                throw error
            }
            for (entry, finding) in results {
                switch finding {
                case .intact: report.intact.add(entry)
                case .problem(let problem): suspects.append(.init(version: entry, path: reader.places.fullPath(of: entry), reason: problem))
                case .skipped: skipped.insert(entry.id)
                }
            }
            let errors = suspects.count
            meter.change { $0.errors = errors }
        }
        if !suspects.isEmpty {
            do { try await lookAgain(at: suspects, catalog, &report) } catch {
                report.problems = []
                report.uncertain = suspects
                throw error
            }
        }
        // What was not read or is not certain comes again.
        let open = skipped.union(report.uncertain.map(\.version.id))
        let checked = Set(entries.map(\.id)).subtracting(open), seen = Set(record.findings.filter(\.isSeen).map(\.entry))
        record.findings.removeAll { checked.contains($0.entry) }
        record.findings += report.problems.map { .init(entry: $0.version.id, reason: $0.reason, isSeen: seen.contains($0.version.id)) }
        let done = selection.next.map(\.id).prefix { !open.contains($0) }
        if let last = done.last { record.advance(to: last, at: now) }
        if done.count == selection.next.count, try await catalog.checkEffort(after: record.position) == 0 { record.completeRound(at: now) }
        try record.write(to: location.checkRecord)
    }

    private enum Finding { case intact, problem(RestoreProblem), skipped }

    /// Known problems and what is next in this round, by number.
    private func select(
        from catalog: Catalog, _ record: inout CheckRecord
    ) async throws -> (known: [Catalog.Entry], next: [Catalog.Entry]) {
        guard let part else {
            record.startOver()
            return ([], try await catalog.copies(after: 0, effort: .max))
        }
        let share = record.share(at: now, period: part.period), left = try await catalog.checkEffort(after: record.position)
        let next = try await catalog.copies(after: record.position, effort: share < 1 ? Int64(Double(left) * share) : left)
        let chosen = Set(next.map(\.id))
        var known: [Catalog.Entry] = []
        for finding in record.findings where !chosen.contains(finding.entry) {
            guard let entry = try await catalog.entry(finding.entry), entry.location != .removed else { continue }
            known.append(entry)
        }
        // Whatever is not known any more was removed since.
        let ids = chosen.union(known.map(\.id))
        record.findings.removeAll { !ids.contains($0.entry) }
        return (known, next)
    }

    private func lookAgain(
        at suspects: [IntegrityReport.Problem], _ catalog: Catalog, _ report: inout IntegrityReport
    ) async throws {
        let run = try await catalog.latestRun()
        let reader = try await CopyReader(location, catalog, pool, stallLimit: stallLimit, throttle: throttle)
        let wasQuiet = try await isQuiet(reader)
        var found: [IntegrityReport.Problem] = []
        for suspect in suspects {
            // A mirror does not keep what it replaces.
            guard let entry = try await catalog.entry(suspect.version.id), entry.location != .removed else { continue }
            if let problem = try await problem(with: entry, reader, isRepeated: true) {
                found.append(.init(version: entry, path: suspect.path, reason: problem))
            } else { report.intact.add(entry) }
        }
        // A backup that has started since then has a run of its own, even if it has ended already.
        let isQuiet = try await isQuiet(reader), last = try await catalog.latestRun()
        if wasQuiet, isQuiet, last == run { report.problems = found } else { report.uncertain = found }
    }

    /// True if no Mac is changing the set, and no interrupted run waits to be sorted out.
    private func isQuiet(_ reader: CopyReader) async throws -> Bool {
        if try await reader.catalog.latestRun()?.status == .running { return false }
        let writer = try await pool.run(stallLimit: stallLimit) { _ in try reader.store.currentWriter() }
        guard writer == nil else { return false }
        return try await !reader.isCatalogOutdated()
    }

    /// Returns nothing if the copy is as it should be.
    private func problem(
        with entry: Catalog.Entry, _ reader: CopyReader, isRepeated: Bool = false
    ) async throws -> RestoreProblem? {
        let isFile = entry.version.kind == .file
        // The second look is not part of the total.
        let portion = isRepeated ? nil : ProgressPortion(files: 1, bytes: isFile ? entry.version.size : 0, of: meter)
        defer { portion?.giveUp() }
        do {
            try await reader.find(entry) { [gate] place, job in
                try gate.checkpoint(job)
                guard isFile else { return try reader.readLink(entry, at: place) }
                try reader.read(entry, at: place, checkpoint: { try gate.checkpoint(job) }, use: { portion?.read($0.count) })
            }
            meter.log(.checked(isFile ? entry.version.size : 0), reader.places.fullPath(of: entry))
            portion?.finish()
            return nil
        } catch let problem as RestoreProblem {
            meter.log(.damaged(problem), reader.places.fullPath(of: entry))
            portion?.finish()
            return problem
        }
    }
}
