import Foundation
import Photos

/// Hands the contents of one file from the queue of Photos to the thread that wants them.
@available(macOS 27, *)
final class ResourceRequest: @unchecked Sendable {
    /// What Photos has answered instead of the contents.
    struct Failure: Error { let reason: any Error }

    /// Photos can be much faster than a server, and a video can be larger than the memory.
    private static let maximumBuffer = 32_000_000

    /// Guards everything below.
    private let condition = NSCondition()
    private var parts: [Data] = []
    private var buffered = 0
    private var result: Result<Void, any Error>?
    /// Nobody wants anything any more.
    private var isOver = false
    /// Photos has reported progress since somebody has looked.
    private var hasProgress = false
    private var id: PHAssetResourceDataRequestID?

    init(_ resource: PHAssetResource, downloading: Bool) {
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = downloading
        options.progressHandler = { [weak self] _ in self?.change { $0.hasProgress = true } }
        let id = PHAssetResourceManager.default().requestData(for: resource, options: options) { [weak self] in
            self?.add($0)
        } completionHandler: { [weak self] error in
            self?.change { $0.result = error.map { .failure($0) } ?? .success(()) }
        }
        change { $0.id = id }
    }

    private func change(_ body: (ResourceRequest) -> Void) {
        condition.withLock {
            body(self)
            condition.broadcast()
        }
    }

    /// Lets Photos wait if nobody takes what it has delivered.
    private func add(_ data: Data) {
        // Photos may use the memory again afterwards.
        let copy = data.withUnsafeBytes { Data($0) }
        condition.withLock {
            while buffered >= Self.maximumBuffer, !isOver { condition.wait() }
            guard !isOver else { return }
            parts.append(copy)
            buffered += copy.count
            condition.broadcast()
        }
    }

    /// Returns once everything was handed out. `waiting` gets how long nothing at all has happened.
    func read(waiting: (Duration) throws -> Void, _ body: (Data) throws -> Void) throws {
        var silence = Duration.zero
        while true {
            // Does not count the time that a Mac is asleep.
            let start = SuspendingClock.now
            let (found, result) = condition.withLock { () -> ([Data], Result<Void, any Error>?) in
                if parts.isEmpty, self.result == nil { _ = condition.wait(until: Date(timeIntervalSinceNow: 1)) }
                let found = parts
                (parts, buffered) = ([], 0)
                if hasProgress || !found.isEmpty { silence = .zero } else { silence += .now - start }
                hasProgress = false
                condition.broadcast()
                return (found, self.result)
            }
            for part in found { try body(part) }
            if let result {
                // Photos delivers nothing after its answer, and everything before that was in `found`.
                do { return try result.get() } catch { throw Failure(reason: error) }
            }
            if found.isEmpty { try waiting(silence) }
        }
    }

    /// Has to be called in the end, whatever has happened.
    func end() {
        let id = condition.withLock { () -> PHAssetResourceDataRequestID? in
            defer {
                isOver = true
                parts = []
                condition.broadcast()
            }
            return result == nil ? self.id : nil
        }
        if let id { PHAssetResourceManager.default().cancelDataRequest(id) }
    }
}
