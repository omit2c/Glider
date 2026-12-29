import Synchronization

/// Adds up what the downloads of a run occupy on this Mac, from the request until the local copy is
/// released or meant to stay.
final class DownloadBudget: Sendable {
    /// Files are backed up from the smallest to the largest. So if one has to wait, all others do too.
    enum Answer {
        case granted(DownloadShare)
        case overBudget
        case notEnoughSpace
    }

    fileprivate struct State {
        var inUse: Int64 = 0
        /// Requested, but not on the disk yet. The free space does not know of it.
        var onTheWay: Int64 = 0
        /// Everything that has arrived so far. Never gets smaller.
        var arrived: Int64 = 0
        /// Jobs that still have something to do before the ledger can publish.
        var working = 0
    }

    let limit: Int64
    let reserve: Int64
    fileprivate let state = Mutex(State())

    init(limit: Int64, reserve: Int64) {
        self.limit = limit
        self.reserve = reserve
    }

    var arrived: Int64 { state.withLock { $0.arrived } }
    var isInUse: Bool { state.withLock { $0.inUse > 0 } }

    /// `missing` is the part of `bytes` that is not on this Mac yet, and `free` what its volume had left when
    /// `arrived` was read. What came in since is neither on its way any more nor part of that number.
    func take(_ bytes: Int64, missing: Int64, free: Int64, arrived: Int64) -> Answer {
        state.withLock { state in
            if missing > 0 {
                if state.inUse + bytes > limit { return .overBudget }
                if free - (state.arrived - arrived) - state.onTheWay - missing < reserve { return .notEnoughSpace }
            }
            state.inUse += bytes
            state.onTheWay += missing
            state.working += 1
            return .granted(DownloadShare(self, bytes: bytes, missing: missing))
        }
    }
}

/// The part of the budget that belongs to one file or package.
final class DownloadShare: Sendable {
    private struct State {
        var bytes: Int64
        var missing: Int64
        var isWorking = true
    }

    private let budget: DownloadBudget
    private let state: Mutex<State>

    fileprivate init(_ budget: DownloadBudget, bytes: Int64, missing: Int64) {
        self.budget = budget
        state = Mutex(State(bytes: bytes, missing: missing))
    }

    /// A package may need more by now than the scan had seen. That does not wait, because the package holds
    /// its share already. Returns false if it could never fit.
    func grow(to bytes: Int64) -> Bool {
        guard bytes <= budget.limit else { return false }
        state.withLock { state in
            let more = bytes - state.bytes
            guard more > 0 else { return }
            state.bytes += more
            state.missing += more
            budget.state.withLock {
                $0.inUse += more
                $0.onTheWay += more
            }
        }
        return true
    }

    /// All of it is here, and only now its size is known. Whatever was set aside beyond that is free again.
    func arrived(inFull bytes: Int64) {
        state.withLock { state in
            budget.state.withLock {
                $0.inUse += bytes - state.bytes
                $0.onTheWay -= state.missing
                $0.arrived += bytes
            }
            state.bytes = bytes
            state.missing = 0
        }
    }

    func arrived(_ bytes: Int64) {
        state.withLock { state in
            let bytes = min(bytes, state.missing)
            state.missing -= bytes
            budget.state.withLock {
                $0.onTheWay -= bytes
                $0.arrived += bytes
            }
        }
    }

    /// From here on, this job only waits for the ledger. Returns true if the others do too, so that nobody
    /// is left who could fill the next batch.
    func rest() -> Bool {
        state.withLock { state in
            guard state.isWorking else { return false }
            state.isWorking = false
            return budget.state.withLock {
                $0.working -= 1
                return $0.working == 0
            }
        }
    }

    func giveBack() {
        _ = rest()
        state.withLock { state in
            budget.state.withLock {
                $0.inUse -= state.bytes
                $0.onTheWay -= state.missing
            }
            state.bytes = 0
            state.missing = 0
        }
    }
}
