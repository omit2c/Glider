import Foundation
import Synchronization

/// What one run has done with files in iCloud. Unlike the copy phase, it outlives a lost destination, so
/// a file that was downloaded before can still be released afterwards.
///
/// It lives only in memory. After a crash, nobody knows any more which files Glider has downloaded. They
/// count as local from then on and are never released, which costs space but no contents.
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
        var downloaded = ChangePlan.Total()
        var released = ChangePlan.Total()
        var kept: [RunReport.Item: RunReport.KeptReason] = [:]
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

    // MARK: Downloads

    /// Called right after Glider has requested a download that nobody had asked for before.
    func requested(_ item: RunReport.Item, _ facts: FileFacts) {
        guard mode == .saveSpace else { return }
        state.withLock { state in
            if state.offloadedBefore?.contains(item.fullPath) == true {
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
