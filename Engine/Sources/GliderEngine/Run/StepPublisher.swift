/// Steps that depend on each other. Each group waits for the one before it, and the steps within a group
/// can be carried out at the same time.
typealias StepSequence = [[Step]]

/// Brings batches of steps to the destination: first into the journal, then for real.
struct StepPublisher: Sendable {
    let store: DestinationStore
    let journal: Journal
    let runner: StepRunner
    /// Apart from the threads that copy, because those stand still during a pause.
    let moves: IOThreadPool
    let control: IOThreadPool
    let stallLimit: Duration
    let meter: ProgressMeter
    let hook: @Sendable (RunPoint) throws -> Void

    /// Once this has returned, the results may go into the catalog. If it throws, some steps may have been
    /// carried out, and only the journal can tell which.
    func publish(_ sequences: [StepSequence], number: Int) async throws -> [(step: Step, outcome: StepOutcome)] {
        let batch = Journal.Batch(number: number, steps: sequences.flatMap { $0.flatMap(\.self) })
        try await control.run(stallLimit: stallLimit) { _ in
            try hook(.journaling(number))
            try store.confirmClaim()
            try journal.begin(batch)
            try hook(.journaled(number))
        }
        if !batch.steps.isEmpty { meter.log(.placing(batch.steps.count)) }
        let results = try await concurrently(sequences) { sequence in
            var results: [(step: Step, outcome: StepOutcome)] = []
            for group in sequence {
                results += try await concurrently(group) { step in
                    let outcome = try await moves.run(stallLimit: stallLimit) { try runner.carryOut(step, checkpoint: $0.checkpoint) }
                    log(step, outcome)
                    return (step, outcome)
                }
            }
            return results
        }
        try await control.run(stallLimit: stallLimit) { _ in
            try hook(.moved(number))
            try journal.finish(number)
            try hook(.settled(number))
        }
        return results.flatMap(\.self)
    }

    private func log(_ step: Step, _ outcome: StepOutcome) {
        if case .copy(let copy) = step.content, copy.movedFrom != nil {
            if outcome.problems.isEmpty { meter.log(.placed(previous: nil), step.source.appending(step.path)) }
            return
        }
        let isNewFolder = if case .folder = step.content { true } else { false }
        for change in outcome.changes {
            switch change {
            case .added(let version): meter.log(isNewFolder ? .folderCreated : .placed(previous: nil), step.source.appending(version.path))
            case .replaced(let version, let previous):
                // Only the time or the permissions of a folder have changed.
                if version.kind == .folder { break }
                meter.log(.placed(previous: previous), step.source.appending(version.path))
            case .repaired(let version): meter.log(.repaired, step.source.appending(version.path))
            case .deleted(let path, let location): meter.log(.deleted(location), step.source.appending(path))
            case .moved, .sourceTouched: break
            }
        }
    }
}

/// Keeps enough tasks waiting to occupy all threads, but not one for each of a million files. The
/// results are in no particular order.
func concurrently<Item: Sendable, Result: Sendable>(
    _ items: [Item], _ body: @escaping @Sendable (Item) async throws -> Result
) async throws -> [Result] {
    try await withThrowingTaskGroup(of: Result.self) { group in
        var results: [Result] = []
        for (index, item) in items.enumerated() {
            if index >= 64, let result = try await group.next() { results.append(result) }
            try Task.checkCancellation()
            group.addTask { try await body(item) }
        }
        while let result = try await group.next() { results.append(result) }
        return results
    }
}
