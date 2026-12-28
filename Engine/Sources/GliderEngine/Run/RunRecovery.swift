import Foundation

/// Brings destination and catalog together again after a run was interrupted, by a crash, a power failure
/// or a lost connection. Repeating it changes nothing, so it may be interrupted itself.
struct RunRecovery: Sendable {
    let store: DestinationStore
    let catalog: Catalog
    let control: IOThreadPool
    let stallLimit: Duration
    /// Leaves files alone whose state cannot be explained, and records them as lost. Only after the user
    /// has seen them.
    let acceptingUnclear: Bool
    /// Also checks batches that were completed. A server may lose moves it had confirmed.
    let checksCompleted: Bool
    let hook: @Sendable (RunPoint) throws -> Void

    /// Finishes or undoes every step the run had planned. The run stays open in the catalog.
    func recover(_ run: Catalog.Run) async throws {
        let batches = try await onControl {
            try Journal.batches(of: run, in: store, skippingDamage: acceptingUnclear)
        }
        let sources = try await Dictionary(uniqueKeysWithValues: catalog.sources().map { (Array($0.folderName.utf8), $0.id) })
        let runner = StepRunner(store: store, run: run, hook: hook)
        // Read again, because an interrupted recovery may have come further.
        let recorded = try await catalog.run(run.id)?.journalBatch ?? 0
        var unclear: [RelativePath] = []

        for batch in batches where checksCompleted || batch.number > recorded {
            let isRecorded = batch.number <= recorded
            var changes: [(source: Catalog.Source.ID, change: Catalog.Change)] = []
            for step in batch.steps {
                guard let source = sources[step.source.bytes] else { throw RunFailure.outdatedCatalog }
                let outcome = try await onControl {
                    try isRecorded
                        ? runner.confirm(step, acceptingUnclear: acceptingUnclear)
                        : runner.recover(step, acceptingUnclear: acceptingUnclear)
                }
                if let outcome { changes += outcome.changes.map { (source, $0) } } else { unclear.append(step.source.appending(step.path)) }
            }
            // Later batches depend on this one.
            guard unclear.isEmpty else { break }
            try await onControl {
                try store.flush()
                try hook(.recovered(batch.number))
            }
            if !isRecorded || !changes.isEmpty {
                try await catalog.record(changes, run: run.id, batch: max(recorded, batch.number))
            }
        }
        guard unclear.isEmpty else { throw RunFailure.unclearAfterInterruption(unclear.sorted()) }
    }

    /// Deletes journals whose runs are finished, and whatever is left in the staging area. Fails if there
    /// is a journal the catalog does not know, because then it is older than the destination.
    func cleanUp() async throws {
        let runs = try await catalog.runsByFolder()
        try await onControl {
            let left = try Journal.runs(in: store)
            guard left.allSatisfy({ runs[$0] != nil }) else { throw RunFailure.outdatedCatalog }
            for name in left where runs[name]?.status != .running { try Journal.remove(name, in: store) }
            try store.clearStaging()
        }
    }

    private func onControl<Value: Sendable>(_ work: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await control.run(stallLimit: stallLimit) { _ in try work() }
    }
}
