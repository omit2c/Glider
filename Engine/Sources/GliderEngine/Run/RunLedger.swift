import Foundation

/// Collects what the workers have prepared, has it published in batches and records the results in the
/// catalog. A batch is in the catalog only after the destination has confirmed it, so the catalog never
/// names a copy that could be lost.
actor RunLedger {
    private static let batchTime = Duration.seconds(10)

    nonisolated let run: Catalog.Run
    nonisolated let catalog: Catalog
    private let meter: ProgressMeter
    private let batchSize: Int
    private let accepted: Set<RelativePath>
    private let hook: @Sendable (RunPoint) throws -> Void

    private var publisher: StepPublisher?
    private var pending: [StepSequence] = []
    private var pendingSteps = 0
    /// Get the results of their steps as soon as the catalog has them.
    private var watchers: [AsyncStream<StepResults>.Continuation] = []
    /// What releasing local copies has changed at the source. Goes into the catalog with the next batch.
    private var released: [(source: Catalog.Source.ID, change: Catalog.Change)] = []
    private var lastCommit = ContinuousClock.now
    private var isCommitting = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var failure: (any Error)?
    /// Number of the last batch that is in the catalog.
    private(set) var recordedBatch = 0
    /// True while the journal has a batch whose results are not in the catalog, or a server may have lost
    /// recorded ones. If the run ends like this, the next one has to recover it.
    private(set) var isUnresolved = false

    private var sourceIDs: [RelativePath: Catalog.Source.ID] = [:]
    private var omissions: [RunReport.Item: RunReport.Reason] = [:]
    private var isScanComplete = false
    /// What this run did about copies that were damaged or missing, by the entry they belong to.
    private(set) var repairs: [Catalog.Entry.ID: CheckRecord.Repair] = [:]
    private var report = RunReport()

    /// Fails if an earlier run was never finished, or another one is under way. `accepted` are the full
    /// paths of items that may be missing.
    init(
        catalog: Catalog, strategy: Strategy, meter: ProgressMeter, batchSize: Int, accepted: [RelativePath],
        recovered: Catalog.Run.ID?, hook: @escaping @Sendable (RunPoint) throws -> Void
    ) async throws {
        run = try await catalog.beginRun(strategy: strategy)
        self.catalog = catalog
        self.meter = meter
        self.batchSize = batchSize
        self.accepted = Set(accepted)
        self.hook = hook
        report.run = run.id
        report.recovered = recovered
    }

    /// Publishes nothing more until `connect`. A server that was gone may have lost moves it had confirmed,
    /// so with `isServer`, everything that was recorded has to be checked, by this run or by the next one.
    func disconnect(isServer: Bool) async {
        while isCommitting { await withCheckedContinuation { waiting.append($0) } }
        publisher = nil
        forgetWatchers()
        if isServer, recordedBatch > 0 { isUnresolved = true }
    }

    /// Starts over after the destination was gone. Everything in the catalog stays, everything else is
    /// scanned again.
    func connect(_ publisher: StepPublisher) async throws {
        self.publisher = publisher
        pending = []
        pendingSteps = 0
        forgetWatchers()
        released = []
        failure = nil
        recordedBatch = try await catalog.run(run.id)?.journalBatch ?? 0
        isUnresolved = false
        omissions = [:]
        report.outOfScope = []
        report.unconfirmed = []
        report.skipped = [:]
        report.deletionBlocks = [:]
        report.held = [:]
    }

    func register(_ source: RunPlaces.Source, approval: Approval) async throws -> KnownSource {
        var registered = try await catalog.registerSource(
            folderName: source.name.description, volumeID: source.identity?.volumeID, rootID: source.identity?.rootID)
        if approval.allowsNewFolder, let identity = source.identity {
            try await catalog.updateIdentity(of: registered.id, volumeID: identity.volumeID, rootID: identity.rootID)
            registered = .init(
                id: registered.id, folderName: registered.folderName, volumeID: identity.volumeID, rootID: identity.rootID)
        }
        sourceIDs[source.name] = registered.id
        var known = try await KnownSource(
            name: source.name, volumeID: source.identity?.volumeID, rootID: source.identity?.rootID,
            registered: registered, open: catalog.openEntries(of: registered.id),
            retained: catalog.retainedEntries(of: registered.id))
        known.mayBeEmpty = approval.allowsEmptySource
        return known
    }

    // MARK: Collecting

    func note(_ plan: ChangePlan, held: [RelativePath: ChangePlan.Extent]) {
        isScanComplete = plan.isComplete
        report.planned = plan.summary
        meter.log(.planned(plan.summary))
        report.suggestions = plan.suggestions
        report.held = held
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
        for omission in omissions where self.omissions.updateValue(omission.reason, forKey: omission.item) != omission.reason {
            meter.log(.omitted(omission.reason), omission.item.fullPath)
        }
        let count = self.omissions.count
        meter.change { $0.errors = count }
    }

    /// Someone has changed the damaged copy, so it is not up to Glider to replace it.
    func refuseRepair(of entry: Catalog.Entry.ID) { repairs[entry] = .refused }

    func hasOmitted(_ item: RunReport.Item) -> Bool { omissions[item] != nil }

    func add(_ sequence: StepSequence) {
        pending.append(sequence)
        pendingSteps += sequence.reduce(0) { $0 + $1.count }
    }

    typealias StepResults = [(step: Step, outcome: StepOutcome)]

    /// Like `add`. The stream gives the results of the whole batch once they are in the catalog. It ends
    /// without them if that fails.
    func addAndWatch(_ sequence: StepSequence) -> AsyncStream<StepResults> {
        add(sequence)
        let (stream, watcher) = AsyncStream.makeStream(of: StepResults.self)
        watchers.append(watcher)
        return stream
    }

    private func forgetWatchers() {
        for watcher in watchers { watcher.finish() }
        watchers = []
    }

    /// A released file has another status change time. With it in the catalog, a later run does not take the
    /// file for a touched one.
    func noteRelease(of item: RunReport.Item, _ facts: FileFacts) {
        guard let path = item.path, let source = sourceIDs[item.source] else { return }
        released.append((source, .sourceTouched(path, facts)))
    }

    func note(_ losses: Set<MetadataLoss>, of item: RunReport.Item) {
        for loss in losses { report.metadataLosses[loss, default: .init()].add(item) }
    }

    // MARK: Publishing

    /// Returns at once if a batch is on its way. What came in since goes with the next one.
    func commitIfDue() async throws {
        if let failure { throw failure }
        guard !isCommitting, pendingSteps >= batchSize || ContinuousClock.now - lastCommit > Self.batchTime else { return }
        try await commit()
    }

    /// Publishes everything collected so far.
    func commitAll() async throws {
        while isCommitting { await withCheckedContinuation { waiting.append($0) } }
        try await commit()
    }

    private func commit() async throws {
        if let failure { throw failure }
        guard !isCommitting, !pending.isEmpty, let publisher else { return }
        isCommitting = true
        defer {
            isCommitting = false
            lastCommit = .now
            for continuation in waiting { continuation.resume() }
            waiting = []
        }
        let batch = pending, number = recordedBatch + 1, watchers = watchers, touched = released
        pending = []
        pendingSteps = 0
        self.watchers = []
        released = []
        defer { for watcher in watchers { watcher.finish() } }
        isUnresolved = true
        do {
            // On its own, because a cancellation must not cut a batch short.
            let results = try await Task { try await publisher.publish(batch, number: number) }.value
            // First what was released before this batch, because the batch may replace the entry.
            try await catalog.record(touched + results.flatMap { step, outcome in
                outcome.changes.map { (sourceIDs[step.source]!, $0) }
            }, run: run.id, batch: number)
            recordedBatch = number
            isUnresolved = false
            for (step, outcome) in results { count(step, outcome) }
            if !results.isEmpty { meter.log(.recorded(number)) }
            try hook(.recorded(number))
            for watcher in watchers { watcher.yield(results) }
        } catch {
            failure = error
            throw error
        }
    }

    private func count(_ step: Step, _ outcome: StepOutcome) {
        func item(_ path: RelativePath) -> RunReport.Item { .init(source: step.source, path: path) }
        omit(outcome.problems.map { .init(item: item($0.path), reason: $0.reason) })
        report.missingCopies += outcome.missing.map(item)
        if case .catalogOnly = step.content { report.catalogUpdates += outcome.changes.count }
        if case .copy(let copy) = step.content, copy.movedFrom != nil {
            if !outcome.changes.isEmpty { report.moved.add(copy.version.kind, size: copy.version.size) }
            return
        }
        for change in outcome.changes {
            switch change {
            case .added(let version): report.copied.add(version.kind, size: version.size)
            case .replaced(let version, _):
                if case .catalogOnly = step.content { break }
                report.copied.add(version.kind, size: version.size)
                if version.kind != .folder { report.replaced.add(version.kind, size: version.size) }
            case .repaired(let version):
                report.copied.add(version.kind, size: version.size)
                if outcome.missing.isEmpty { report.repairedCopies.append(item(version.path)) }
                if case .copy(let copy) = step.content, let previous = copy.previous { repairs[previous.entry] = .done }
            case .deleted(let path, _):
                if let gone = step.clears.first(where: { $0.path == path }) {
                    report.deleted.add(gone.kind, size: gone.copy?.size ?? 0)
                }
            case .moved, .sourceTouched: break
            }
        }
    }

    // MARK: End

    /// Must not run in a canceled task.
    func finish(after error: (any Error)?) async -> RunReport {
        var error = error
        if error.map(Self.isDestinationLost) != true, failure == nil {
            do { try await commitAll() } catch let failure {
                // Whoever stops a run whose destination is silent knows why it ends.
                if error == nil || error is CancellationError && !Self.isDestinationLost(failure) { error = failure }
            }
        }
        if error == nil, !isScanComplete { error = RunFailure.incompleteScan }
        report.omissions = await describeOmissions()
        // The next run has to finish or undo the last batch before this one can be closed.
        if !isUnresolved {
            do {
                try await catalog.record(report.omissions.compactMap { omission in
                    omission.item.path.map {
                        .init(
                            sourceID: sourceIDs[omission.item.source]!, path: $0, reason: omission.reason.code,
                            isAccepted: omission.isAccepted, fallback: omission.olderVersion?.id)
                    }
                }, run: run.id)
                // Nothing depends on this. Without it, a later run may compare the contents once more.
                try? await catalog.record(released, run: run.id, batch: recordedBatch)
                try await catalog.finishRun(run.id, status: status(after: error))
                try hook(.finished)
            } catch let failure {
                error = failure
            }
        }
        publisher = nil
        report.status = status(after: error)
        report.failure = report.status == .failed ? error : nil
        return report
    }

    private func describeOmissions() async -> [RunReport.Omission] {
        var described: [RunReport.Omission] = []
        for (item, reason) in omissions.sorted(by: { $0.key.fullPath < $1.key.fullPath }) {
            var omission = RunReport.Omission(item: item, reason: reason)
            omission.isAccepted = reason.canBeAccepted && item.fullPath.andParents.contains(where: accepted.contains)
            if let path = item.path, let source = sourceIDs[item.source] {
                omission.olderVersion = try? await catalog.newestVersion(of: path, source: source)
            }
            described.append(omission)
        }
        return described
    }

    private func status(after error: (any Error)?) -> Catalog.Run.Status {
        switch error {
        case nil:
            // An empty or exchanged source needs a decision, even if no single file is missing.
            report.omissions.allSatisfy(\.isAccepted) && report.deletionBlocks.isEmpty ? .complete : .omissions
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
