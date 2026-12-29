import Foundation
import Synchronization

/// How fast a preset may write to its destination and read from it.
public struct SpeedLimit: Codable, Hashable, Sendable {
    /// A part of each day, in minutes after midnight. An end before the start is on the next day.
    public struct Hours: Codable, Hashable, Sendable {
        public var start: Int
        public var end: Int

        public init(start: Int, end: Int) { (self.start, self.end) = (start, end) }

        func contains(_ minute: Int) -> Bool {
            if start == end { return true }
            return start < end ? (start..<end).contains(minute) : minute >= start || minute < end
        }
    }

    public var bytesPerSecond: Int64
    /// Empty for the whole day.
    public var hours: Hours?

    public init(bytesPerSecond: Int64, hours: Hours? = nil) { (self.bytesPerSecond, self.hours) = (bytesPerSecond, hours) }

    public var isValid: Bool {
        bytesPerSecond > 0 && (hours.map { (0..<1_440).contains($0.start) && (0..<1_440).contains($0.end) } ?? true)
    }

    /// Nothing if there is no limit at this time.
    public func rate(at date: Date, calendar: Calendar = .current) -> Int64? {
        guard let hours else { return bytesPerSecond }
        let time = calendar.dateComponents([.hour, .minute], from: date)
        return hours.contains((time.hour ?? 0) * 60 + (time.minute ?? 0)) ? bytesPerSecond : nil
    }
}

/// Keeps all threads of a job together below a speed limit. The limit can change at any time, also while they wait.
///
/// Every byte that was moved is a debt, which shrinks as fast as the limit allows. A thread waits until the debt
/// from its own block and those before it is gone. Time without work saves nothing up, so there are no bursts.
public final class Throttle: Sendable {
    private struct State {
        var limit: SpeedLimit?
        /// All bytes so far, and how many of them the limit has allowed by now.
        var moved = 0.0, allowed = 0.0
        var lastLook = SuspendingClock.now
        var hasWaited = false
    }

    private let state: Mutex<State>
    private let now: @Sendable () -> Date

    public convenience init(_ limit: SpeedLimit? = nil) { self.init(limit, now: { .now }) }

    init(_ limit: SpeedLimit?, now: @escaping @Sendable () -> Date) {
        state = Mutex(State(limit: limit))
        self.now = now
    }

    public func set(_ limit: SpeedLimit?) { state.withLock { $0.limit = limit } }

    /// Call this after each block. `checkpoint` shows that the thread is still alive and may throw to stop it.
    func pass(_ count: Int, checkpoint: () throws -> Void) throws {
        guard count > 0, state.withLock({ $0.limit != nil }) else { return }
        let date = now()
        let turn = state.withLock { state in
            Self.pay(&state, date)
            state.moved += Double(count)
            return state.moved
        }
        while true {
            let date = now()
            let left = state.withLock { state -> Double in
                guard let rate = Self.pay(&state, date) else { return 0 }
                let seconds = (turn - state.allowed) / rate
                if seconds > 0 { state.hasWaited = true }
                return seconds
            }
            // Less than this is not worth a system call.
            guard left > 0.000_1 else { return }
            usleep(UInt32(min(left, 0.1) * 1_000_000))
            try checkpoint()
        }
    }

    /// Smaller blocks for a low limit, so that the network does not get everything at once.
    func blockSize(atMost size: Int64) -> Int64 {
        let date = now()
        guard let rate = state.withLock({ $0.limit?.rate(at: date) }) else { return size }
        return min(size, max(rate / 4, 64 << 10))
    }

    /// Whether a thread had to wait since the last call. The speed then says nothing about the destination.
    func takeHasWaited() -> Bool {
        state.withLock { state in
            defer { state.hasWaited = false }
            return state.hasWaited
        }
    }

    @discardableResult
    private static func pay(_ state: inout State, _ date: Date) -> Double? {
        let time = SuspendingClock.now
        defer { state.lastLook = time }
        guard let rate = state.limit?.rate(at: date).map(Double.init) else {
            state.allowed = state.moved
            return nil
        }
        state.allowed = min(state.moved, state.allowed + (time - state.lastLook) / .seconds(1) * rate)
        return rate
    }
}
