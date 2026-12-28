import Foundation

/// Collects what the workers have done and writes it to the catalog in batches. Nothing is recorded
/// before the destination has flushed it, so the catalog never names a copy that could be lost.
actor RunLedger {
    private struct Entry {
        let source: Catalog.Source.ID
        let change: Catalog.Change
        /// Empty if only the catalog changes.
        let copied: FileFacts?
    }

    private static let batchSize = 256
    private static let batchTime = Duration.seconds(5)

    nonisolated let run: Catalog.Run
    private let catalog: Catalog
    private let meter: ProgressMeter
    private var flush: (@Sendable () async throws -> Void)?
    private var pending: [Entry] = []
    private var lastCommit = ContinuousClock.now
    private var isCommitting = false
    private var sourceIDs: [RelativePath: Catalog.Source.ID] = [:]
    private var omissions: [RunReport.Item: RunReport.Reason] = [:]
    private var isScanComplete = false
    private var report = RunReport()

    /// Fails if an earlier run was never finished, or another one is under way.
    init(catalog: Catalog, meter: ProgressMeter) async throws {
        run = try await catalog.beginRun()
        self.catalog = catalog
        self.meter = meter
        report.run = run.id
    }

    /// `flush` has to make everything written so far permanent.
    func connect(flush: @escaping @Sendable () async throws -> Void) { self.flush = flush }

    func register(_ source: RunPlaces.Source) async throws -> KnownSource {
        let registered = try await catalog.registerSource(
            folderName: source.scan.name.description, volumeID: source.identity?.volumeID, rootID: source.identity?.rootID)
        sourceIDs[source.scan.name] = registered.id
        return try await KnownSource(
            name: source.scan.name, volumeID: source.identity?.volumeID, rootID: source.identity?.rootID,
            registered: registered, open: catalog.openEntries(of: registered.id),
            retained: catalog.retainedEntries(of: registered.id))
    }

    // MARK: Collecting

    func note(_ plan: ChangePlan) {
        isScanComplete = plan.isComplete
        report.planned = plan.summary
        report.suggestions = plan.suggestions
        for source in plan.sources {
            func item(_ path: RelativePath) -> RunReport.Item { .init(source: source.name, path: path) }
            report.deletionBlocks[source.name] = source.deletionBlock
            report.outOfScope += source.outOfScope.map { item($0.entry.path) }
            report.unconfirmed += source.unconfirmed.map { item($0.path) }
            for skipped in source.skipped where skipped.reason != .excluded {
                report.skipped[item(skipped.path)] = skipped.reason
            }
        }
    }

    func omit(_ omissions: [RunReport.Omission]) {
        for omission in omissions { self.omissions[omission.item] = omission.reason }
        let count = self.omissions.count
        meter.change { $0.errors = count }
    }

    func add(_ change: Catalog.Change, to source: RelativePath, copied: FileFacts? = nil) {
        pending.append(Entry(source: sourceIDs[source]!, change: change, copied: copied))
    }

    func add(_ copy: StagedCopy, as item: RunReport.Item) {
        add(.added(copy.version(at: item.path!)), to: item.source, copied: copy.facts)
        for loss in copy.losses { report.metadataLosses[loss, default: .init()].add(item) }
    }

    // MARK: Writing

    func commitIfDue() async throws {
        guard pending.count >= Self.batchSize || ContinuousClock.now - lastCommit > Self.batchTime else { return }
        try await commit()
    }

    /// Returns at once if a batch is being written. What came in since goes with the next one.
    private func commit() async throws {
        guard !isCommitting, !pending.isEmpty, let flush else { return }
        isCommitting = true
        let batch = pending
        pending = []
        defer {
            isCommitting = false
            lastCommit = .now
        }
        do {
            // On its own, because a cancellation must not cut the flush short.
            try await Task { try await flush() }.value
        } catch {
            pending = batch + pending
            throw error
        }
        for (source, entries) in Dictionary(grouping: batch, by: \.source) {
            try await catalog.record(entries.map(\.change), source: source, run: run.id)
            for entry in entries {
                if let facts = entry.copied { report.copied.add(facts.kind, size: facts.size) } else { report.catalogUpdates += 1 }
            }
        }
    }

    // MARK: End

    /// Must not run in a canceled task.
    func finish(after error: (any Error)?) async -> RunReport {
        var error = error
        if error.map(Self.isDestinationLost) != true {
            do { try await commit() } catch let failure {
                if error == nil || error is CancellationError { error = failure }
            }
        }
        if error == nil, !isScanComplete { error = RunFailure.incompleteScan }
        do {
            try await catalog.record(omissions.compactMap { item, reason in
                item.path.map { .init(sourceID: sourceIDs[item.source]!, path: $0, reason: reason.code, isAccepted: false) }
            }, run: run.id)
            try await catalog.finishRun(run.id, status: status(after: error))
        } catch let failure {
            error = failure
        }
        report.status = status(after: error)
        report.failure = report.status == .failed ? error : nil
        report.omissions = omissions.map { .init(item: $0, reason: $1) }.sorted { $0.item.fullPath < $1.item.fullPath }
        return report
    }

    private func status(after error: (any Error)?) -> Catalog.Run.Status {
        switch error {
        case nil: omissions.isEmpty ? .complete : .omissions
        case is CancellationError: .canceled
        default: .failed
        }
    }

    /// True if nothing at the destination answers any more, or may be changed by this Mac.
    static func isDestinationLost(_ error: any Error) -> Bool {
        switch error {
        case is IOThreadPoolError, DestinationError.connectionLost, DestinationError.notTheWriter: true
        default: false
        }
    }
}
