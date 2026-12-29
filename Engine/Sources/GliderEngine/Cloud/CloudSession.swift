import Foundation
import Synchronization

/// What one run has done with files in iCloud. Unlike the copy phase, it outlives a lost destination, so
/// a file that was downloaded before can still be released afterwards.
///
/// It lives only in memory. What is left at the end of a run goes into a `DownloadRecord` for the next one. After a
/// crash, nobody knows any more which files Glider has downloaded. They count as local from then on and are never
/// released, which costs space but no contents.
final class CloudSession: Sendable {
    /// A file that Glider has fetched and not released yet, or a whole package.
    struct Download: Sendable {
        let item: RunReport.Item
        /// From before the download.
        let facts: FileFacts
        /// For a package, unknown until it has arrived.
        var size: Int64
        /// When the contents were here.
        var arrived: ContinuousClock.Instant?
    }

    private struct State {
        /// Full paths of everything the first scan found offloaded. Later scans do not count, because
        /// macOS may have offloaded a file during the run that the user had on this Mac before.
        var offloadedBefore: Set<RelativePath>?
        var downloads: [RelativePath: Download] = [:]
        /// Not released for a reason that may be gone by the next run.
        var forLater: [RelativePath: Download] = [:]
        var downloaded = ChangePlan.Total()
        var released = ChangePlan.Total()
        var kept: [RunReport.Item: RunReport.KeptReason] = [:]
        /// Photos that were here all the time or were fetched already.
        var photos: Set<RelativePath> = []
        /// How many files in a row could not be fetched.
        var failures = 0
    }

    let access: any CloudAccess
    let mode: CloudMode
    private let state = Mutex(State())

    init(access: any CloudAccess, mode: CloudMode) {
        self.access = access
        self.mode = mode
    }

    /// Only the first plan of a run counts.
    func note(_ plan: ChangePlan) {
        state.withLock { state in
            guard state.offloadedBefore == nil else { return }
            state.offloadedBefore = Set(plan.sources.flatMap { source in
                source.items.lazy.filter(\.needsDownload).map { source.name.appending($0.path) }
                    + source.offloadedPackages.map { source.name.appending($0.path) }
            })
        }
    }

    // MARK: Between two runs

    /// False until the first scan is complete. Nothing is known about earlier downloads before that.
    var hasPlan: Bool { state.withLock { $0.offloadedBefore != nil } }

    /// Takes over what an earlier run has downloaded.
    func resume(_ downloads: [Download]) {
        guard mode == .saveSpace else { return }
        state.withLock { for download in downloads { $0.downloads[download.item.fullPath] = download } }
    }

    /// What the next run may still release.
    var left: [Download] { state.withLock { Array($0.downloads.values) + $0.forLater.values } }

    // MARK: Downloads

    /// Called right after Glider has requested a download that nobody had asked for before.
    func requested(_ item: RunReport.Item, _ facts: FileFacts) {
        guard mode == .saveSpace else { return }
        state.withLock { state in
            state.forLater[item.fullPath] = nil
            // An earlier run may have fetched it, and macOS has offloaded it since the scan.
            if state.offloadedBefore?.contains(item.fullPath) == true || state.downloads[item.fullPath] != nil {
                state.downloads[item.fullPath] = Download(item: item, facts: facts, size: facts.size)
            } else {
                state.kept[item] = .wasLocal
            }
        }
    }

    func arrived(_ path: RelativePath, size: Int64) {
        state.withLock {
            $0.downloads[path]?.arrived = .now
            $0.downloads[path]?.size = size
            $0.downloaded.add(.file, size: size)
            $0.failures = 0
        }
    }

    func photoIsHere(_ path: RelativePath) { state.withLock { _ = $0.photos.insert(path) } }

    /// False if it was here before, and only the copy at the destination had to be made again.
    func photoArrived(_ path: RelativePath, size: Int64) -> Bool {
        state.withLock {
            $0.failures = 0
            guard $0.photos.insert(path).inserted else { return false }
            $0.downloaded.add(.file, size: size)
            return true
        }
    }

    func failed(_ item: RunReport.Item) {
        state.withLock {
            $0.downloads[item.fullPath] = nil
            $0.kept[item] = nil
            $0.failures += 1
        }
    }

    var failuresInARow: Int { state.withLock { $0.failures } }

    /// Present only if Glider may release the file: the preset says so, the file was offloaded before the
    /// run, and Glider started the download itself.
    func download(_ path: RelativePath) -> Download? { state.withLock { $0.downloads[path] } }

    var unreleased: [RelativePath: Download] { state.withLock { $0.downloads } }

    // MARK: Results

    func released(_ path: RelativePath) {
        state.withLock { state in
            guard let download = state.downloads.removeValue(forKey: path) else { return }
            state.released.add(.file, size: download.size)
        }
    }

    func keep(_ path: RelativePath, _ reason: RunReport.KeptReason) {
        state.withLock { state in
            guard let download = state.downloads.removeValue(forKey: path) else { return }
            state.kept[download.item] = reason
            if reason.mayBeGoneLater { state.forLater[path] = download }
        }
    }

    func describe(in report: inout RunReport) {
        state.withLock { state in
            report.downloaded = state.downloaded
            report.released = state.released
            report.keptDownloads = state.kept
            for download in state.downloads.values { report.keptDownloads[download.item] = .unfinished }
        }
    }
}

extension RunReport.KeptReason {
    /// What macOS refuses stays for good, and so does whatever may belong to the user.
    fileprivate var mayBeGoneLater: Bool {
        switch self {
        case .stillDownloading, .notUploaded, .copyNotConfirmed, .copyDamaged: true
        case .wasLocal, .sourceChanged, .refused, .unfinished: false
        }
    }
}
