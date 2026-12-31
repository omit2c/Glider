import Foundation
import Synchronization

/// What one run has done with files in iCloud or another service. Unlike the copy phase, it outlives a lost destination, so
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
        /// Each service has its own, so that one that is away does not hold up the others.
        var pauses: [CloudService: CloudPauses] = [:]
        var apps: [CloudService: CloudAppWatch] = [:]
        /// Services that somebody needs right now. Nobody else's app has to run.
        var needed: Set<CloudService> = []
        /// Full paths of what iCloud did not deliver to the last backup, and of what gets its second chance in this one.
        var failedBefore: Set<RelativePath> = []
    }

    let access: any CloudAccess
    let mode: CloudMode
    /// So many files in a row, and iCloud does not answer at all.
    let maximumFailures: Int
    private let preset: Preset
    private let pauses: CloudPauses
    let appLimits: CloudAppWatch.Limits
    private let state = Mutex(State())

    /// The preset only says which service has a file.
    init(access: any CloudAccess, mode: CloudMode, preset: Preset, pauses: [Duration], maximumFailures: Int, apps: CloudAppWatch.Limits) {
        self.access = access
        self.mode = mode
        self.preset = preset
        self.maximumFailures = maximumFailures
        self.pauses = CloudPauses(pauses)
        appLimits = apps
    }

    /// `path` is a full one, like all paths here.
    func service(of path: RelativePath) -> CloudService { preset.cloudService(of: path) }

    private func change<Value>(_ service: CloudService, _ body: (inout CloudPauses) -> Value) -> Value where Value: Sendable {
        state.withLock { body(&$0.pauses[service, default: pauses]) }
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
        }
        let service = service(of: path)
        change(service) { $0.arrived(limit: maximumFailures) }
        state.withLock { $0.apps[service]?.arrived() }
    }

    func photoIsHere(_ path: RelativePath) { state.withLock { _ = $0.photos.insert(path) } }

    /// False if it was here before, and only the copy at the destination had to be made again.
    func photoArrived(_ path: RelativePath, size: Int64) -> Bool {
        change(.iCloud) { $0.arrived(limit: maximumFailures) }
        return state.withLock {
            guard $0.photos.insert(path).inserted else { return false }
            $0.downloaded.add(.file, size: size)
            return true
        }
    }

    /// `isFinal` if the file was tried several times or for a long time. Without a round, nobody has asked for it.
    func failed(_ item: RunReport.Item, _ error: CloudError, round: Int?, isFinal: Bool) {
        let isKnown = state.withLock {
            $0.downloads[item.fullPath] = nil
            $0.kept[item] = nil
            return $0.failedBefore.contains(item.fullPath)
        }
        // Without its app, a failure says nothing about the service.
        guard let round, appState(of: service(of: item.fullPath)) == .here else { return }
        var failure = CloudPauses.Failure(isFinal: isFinal, isKnown: isKnown)
        if case .busy(let busy) = error { failure.busy = busy }
        change(service(of: item.fullPath)) { [failure] in $0.failed(failure, round: round, limit: maximumFailures) }
    }

    // MARK: Pauses

    func ask(_ service: CloudService) -> CloudPauses.Answer { change(service) { $0.ask() } }
    func finished(_ service: CloudService, round: Int) { change(service) { $0.finished(round: round) } }
    /// False once a pause has begun since then, or once nobody asks any more.
    func isCurrent(_ service: CloudService, round: Int) -> Bool { change(service) { $0.round == round && !$0.isGivenUp } }
    /// The service was away for a while, and it is worth asking again for what did not arrive.
    func isBack(_ service: CloudService) -> Bool { appState(of: service) == .here && change(service) { $0.round > 0 && !$0.isGivenUp } }
    /// Whether this run has asked more than one.
    var hasSeveralServices: Bool { state.withLock { $0.pauses.count > 1 } }

    // MARK: The apps of the services

    /// True if nobody needed it before, so that it is time for a look.
    func need(_ service: CloudService) -> Bool { state.withLock { $0.needed.insert(service).inserted } }
    func needNothing() { state.withLock { $0.needed = [] } }

    func appState(of service: CloudService) -> CloudAppWatch.State {
        state.withLock { $0.needed.contains(service) ? $0.apps[service]?.state ?? .here : .here }
    }
    /// Another number means that the service has forgotten what was asked for.
    func returns(of service: CloudService) -> Int { state.withLock { $0.apps[service]?.returns ?? 0 } }

    /// Opens an app if it is time for that, and tells what is new.
    func lookAtApps() -> [(service: CloudService, change: CloudAppWatch.Change)] {
        state.withLock { $0.needed }.compactMap { service in
            guard let isRunning = access.isAppRunning(for: service) else { return nil }
            let change = state.withLock { state in
                let change = state.apps[service, default: CloudAppWatch(appLimits)].look(isRunning: isRunning)
                if change.isBack { state.pauses[service, default: pauses].reset() }
                return change
            }
            if change.opens { access.openApp(for: service, visibly: false) }
            return change == .init() ? nil : (service, change)
        }
    }

    var closedApp: ClosedApp? {
        state.withLock { state in
            state.needed.compactMap { service in state.apps[service]?.noticed.map { ClosedApp(service: service, since: $0) } }.min { $0.since < $1.since }
        }
    }

    var failedBefore: Set<RelativePath> { state.withLock { $0.failedBefore } }
    func noteFailures(_ paths: some Sequence<RelativePath> & Sendable) { state.withLock { $0.failedBefore.formUnion(paths) } }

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
        let mayRefuseForNow = service(of: path).mayRefuseForNow
        state.withLock { state in
            guard let download = state.downloads.removeValue(forKey: path) else { return }
            state.kept[download.item] = reason
            if reason.mayBeGoneLater || reason.isRefusal && mayRefuseForNow { state.forLater[path] = download }
        }
    }

    func isKept(_ item: RunReport.Item) -> Bool { state.withLock { $0.kept[item] != nil } }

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
    var isRefusal: Bool { if case .refused = self { true } else { false } }

    /// What macOS refuses stays for good in iCloud, and so does whatever may belong to the user.
    fileprivate var mayBeGoneLater: Bool {
        switch self {
        case .stillDownloading, .notUploaded, .copyNotConfirmed, .copyDamaged, .appClosed: true
        case .wasLocal, .sourceChanged, .refused, .unfinished: false
        }
    }
}
