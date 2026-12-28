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
        let results = try await concurrently(sequences) { sequence in
            var results: [(step: Step, outcome: StepOutcome)] = []
            for group in sequence {
                results += try await concurrently(group) { step in
                    (step, try await moves.run(stallLimit: stallLimit) { try runner.carryOut(step, checkpoint: $0.checkpoint) })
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
