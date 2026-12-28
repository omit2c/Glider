import Foundation

/// The events of one scan, for one reader. The scan waits while the reader is slow, and stops when the
/// reading task is canceled or the sequence is dropped.
public struct ScanEvents: AsyncSequence, Sendable {
    public typealias Element = ScanEvent
    public typealias Failure = Never

    fileprivate let reader: Reader

    init(_ channel: ScanChannel) { reader = Reader(channel) }

    public func makeAsyncIterator() -> Iterator { Iterator(reader: reader) }

    public struct Iterator: AsyncIteratorProtocol, Sendable {
        fileprivate let reader: Reader
        private var batch: ArraySlice<ScanEvent> = []

        fileprivate init(reader: Reader) { self.reader = reader }

        public mutating func next() async -> ScanEvent? {
            if batch.isEmpty || Task.isCancelled { batch = await reader.channel.receive()[...] }
            return batch.popFirst()
        }
    }

    /// The scan thread holds only the channel, so this goes away together with the last reader.
    fileprivate final class Reader: Sendable {
        let channel: ScanChannel
        init(_ channel: ScanChannel) { self.channel = channel }
        deinit { channel.cancel() }
    }
}

/// Connects the blocking scan thread with an async reader through a buffer of limited size.
final class ScanChannel: @unchecked Sendable {
    private let condition = NSCondition()
    private let capacity: Int
    private var buffer: [ScanEvent] = []
    private var waitingReader: CheckedContinuation<[ScanEvent], Never>?
    private var isFinished = false
    private var isCanceled = false

    init(capacity: Int) { self.capacity = max(1, capacity) }

    /// Blocks the thread while the buffer is full. Returns false once nobody reads any more.
    func send(_ event: ScanEvent) -> Bool {
        condition.lock()
        defer { condition.unlock() }
        while buffer.count >= capacity, !isCanceled { condition.wait() }
        guard !isCanceled else { return false }
        if let reader = waitingReader {
            waitingReader = nil
            reader.resume(returning: [event])
        } else {
            buffer.append(event)
        }
        return true
    }

    func finish() { end { isFinished = true } }

    func cancel() {
        end {
            isCanceled = true
            buffer = []
        }
    }

    private func end(_ change: () -> Void) {
        condition.lock()
        defer { condition.unlock() }
        change()
        waitingReader?.resume(returning: [])
        waitingReader = nil
        condition.broadcast()
    }

    /// Everything buffered, or nothing once the scan has ended.
    func receive() async -> [ScanEvent] {
        await withTaskCancellationHandler {
            await withCheckedContinuation { reader in
                condition.lock()
                defer { condition.unlock() }
                precondition(waitingReader == nil, "A scan has only one reader")
                if isCanceled || isFinished || !buffer.isEmpty {
                    reader.resume(returning: buffer)
                    buffer = []
                    condition.signal()
                } else {
                    waitingReader = reader
                }
            }
        } onCancel: {
            cancel()
        }
    }
}
