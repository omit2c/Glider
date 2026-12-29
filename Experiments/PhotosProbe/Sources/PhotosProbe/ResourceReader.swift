import CryptoKit
import Foundation
import Photos
import Synchronization

/// Ends downloads before they use more than the user has agreed to.
final class DownloadLimit: Sendable {
    static let bytes: Int64 = 500_000_000
    static let freeSpace: Int64 = 5_000_000_000
    private let used = Mutex<Int64>(0)

    var received: Int64 { used.withLock { $0 } }
    var isReached: Bool { received >= Self.bytes || freeSpaceNow() < Self.freeSpace }
    func add(_ count: Int) { used.withLock { $0 += Int64(count) } }
}

func freeSpaceNow() -> Int64 {
    var info = statfs()
    guard statfs(NSHomeDirectory(), &info) == 0 else { return 0 }
    return Int64(info.f_bavail) * Int64(info.f_bsize)
}

struct ReadResult: Sendable {
    enum End: Hashable, Sendable { case complete, stoppedAtFirstData, stalled, limit, failed(String, Int) }
    var end: End
    var bytes: Int64 = 0
    var firstData: Double?
    var seconds: Double = 0
    var digest: Data?
}

/// Reads one resource and forgets its contents. Never writes them anywhere.
///
/// Photos calls the handlers on queues of its own, so all state sits behind a lock.
private final class Reading: Sendable {
    private struct State {
        var continuation: CheckedContinuation<ReadResult, Never>?
        var request: PHAssetResourceDataRequestID?
        var result = ReadResult(end: .complete)
        var hash = SHA256()
        var lastSign = ContinuousClock.now
        var isOver = false
    }

    private let state = Mutex(State())
    private let start = ContinuousClock.now
    private let limit: DownloadLimit?
    private let stopsAtFirstData: Bool

    init(limit: DownloadLimit?, stopsAtFirstData: Bool) {
        self.limit = limit
        self.stopsAtFirstData = stopsAtFirstData
    }

    var silence: Duration { state.withLock { .now - $0.lastSign } }
    var isOver: Bool { state.withLock { $0.isOver } }

    func begin(_ continuation: CheckedContinuation<ReadResult, Never>) { state.withLock { $0.continuation = continuation } }

    func started(_ request: PHAssetResourceDataRequestID) {
        let isOver = state.withLock { state in
            state.request = request
            return state.isOver
        }
        if isOver { PHAssetResourceManager.default().cancelDataRequest(request) }
    }

    func progressed() { state.withLock { $0.lastSign = .now } }

    func received(_ data: Data) {
        limit?.add(data.count)
        let seconds = (.now - start) / .seconds(1)
        state.withLock { state in
            guard !state.isOver else { return }
            state.lastSign = .now
            state.result.bytes += Int64(data.count)
            state.result.firstData = state.result.firstData ?? seconds
            state.hash.update(data: data)
        }
        if stopsAtFirstData { finish(.stoppedAtFirstData) } else if limit?.isReached == true { finish(.limit) }
    }

    func finish(_ end: ReadResult.End) {
        let found = state.withLock { state -> (CheckedContinuation<ReadResult, Never>, ReadResult, PHAssetResourceDataRequestID?)? in
            guard !state.isOver, let continuation = state.continuation else { return nil }
            state.isOver = true
            state.continuation = nil
            state.result.end = end
            state.result.seconds = (.now - start) / .seconds(1)
            if end == .complete { state.result.digest = Data(state.hash.finalize()) }
            return (continuation, state.result, state.request)
        }
        guard let (continuation, result, request) = found else { return }
        if end != .complete, let request { PHAssetResourceManager.default().cancelDataRequest(request) }
        continuation.resume(returning: result)
    }
}

/// Without `network`, a resource that is only in iCloud fails at once. That is the only official way to tell.
func read(_ resource: PHAssetResource, network: DownloadLimit?, stopsAtFirstData: Bool = false) async -> ReadResult {
    if network?.isReached == true { return ReadResult(end: .limit) }
    let reading = Reading(limit: network, stopsAtFirstData: stopsAtFirstData)
    // Requests are known to go silent for good.
    let watchdog = Task {
        while !Task.isCancelled, !reading.isOver {
            try? await Task.sleep(for: .seconds(1))
            if reading.silence > .seconds(60) { reading.finish(.stalled) }
        }
    }
    defer { watchdog.cancel() }
    let options = PHAssetResourceRequestOptions()
    options.isNetworkAccessAllowed = network != nil
    options.progressHandler = { _ in reading.progressed() }
    return await withCheckedContinuation { continuation in
        reading.begin(continuation)
        let request = PHAssetResourceManager.default().requestData(for: resource, options: options) {
            reading.received($0)
        } completionHandler: { error in
            if let error = error as NSError? { reading.finish(.failed(error.domain, error.code)) } else { reading.finish(.complete) }
        }
        reading.started(request)
    }
}
