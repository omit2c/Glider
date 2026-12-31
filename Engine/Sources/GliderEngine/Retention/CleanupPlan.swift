import Foundation

/// What a cleanup is for.
public enum CleanupAction: Sendable {
    /// Versions and deleted files that are older than the preset keeps them. Incremental presets keep
    /// everything, so nothing happens for them.
    case retention(Retention)
    /// Everything the rules of the preset exclude now, with all versions. Earlier states list it as removed.
    case excludedFiles(RuleMatcher)
    /// The same for a preset with photos. Copies of photos that are not in the library any more stay.
    case excludedPhotos(PhotoExclusions)
    /// Everything that was deleted at the source, for incremental presets and mirrors. What an offered state
    /// or the last complete one needs stays.
    case deletedFiles
}

/// What a cleanup would delete. Nothing has been changed yet.
public struct CleanupPlan: Sendable {
    /// Why old states are not cleaned up at the moment.
    public enum Pause: Hashable, Sendable {
        /// There is no complete state that would survive.
        case nothingComplete
        /// The last backup was not complete. The next complete one ends the pause.
        case lastRun(Catalog.Run)
    }

    public let action: CleanupAction
    /// Only for `retention`. The plan is empty then.
    public internal(set) var pause: Pause?
    /// Versions whose copies would be deleted, by source and path.
    public internal(set) var versions: [Catalog.Entry] = []
    /// Files and bytes of `versions`.
    public internal(set) var total = ChangePlan.Total()
    /// States that would not be offered any more, newest first.
    public internal(set) var droppedRuns: [Catalog.Run] = []
    /// Copies that an interrupted cleanup has left behind. They are deleted in any case.
    public internal(set) var leftOver = 0

    public var isEmpty: Bool { versions.isEmpty && droppedRuns.isEmpty }
}

public struct CleanupReport: Sendable {
    /// Copies that are gone now, with those an earlier cleanup had left behind.
    public internal(set) var removed = ChangePlan.Total()
    public internal(set) var droppedRuns: [Catalog.Run] = []
    /// Someone has changed these files at the destination, so they were left there. Glider does not know them
    /// any more.
    public internal(set) var leftAlone: [Catalog.Entry] = []
    /// Copies that are not offered any more but may still take up space. The next cleanup deletes them.
    public internal(set) var leftOver = 0
    public internal(set) var wasCanceled = false
    public internal(set) var failure: (any Error)?

    public init(failure: (any Error)? = nil) { self.failure = failure }
}

extension CleanupPlan {
    /// - `confirmed` is what the user has seen. Nothing beyond it is chosen, even if more could go by now.
    init(_ action: CleanupAction, _ catalog: Catalog, now: Date = .now, confirmed: CleanupPlan? = nil) async throws {
        self.action = action
        leftOver = try await catalog.removals().count
        var found: [Catalog.Entry] = []
        switch action {
        case .retention(let retention):
            pause = try await Self.pause(catalog)
            // Without a limit, or with one that makes no sense, everything stays.
            guard pause == nil, let days = retention.days, days > 0,
                  try await catalog.lastCompleteRun()?.strategy != .incremental else { break }
            let dates = try await Self.dates(catalog), limit = now - Double(days) * 86_400
            let offered = try await catalog.offeredRuns()
            // The newest state before the limit is what the files looked like at that time, so it stays.
            let old = offered.filter { dates[$0.id]! < limit }.dropFirst()
            let lastComplete = try await catalog.lastCompleteRun()?.id
            droppedRuns = old.filter { run in
                run.id != lastComplete && confirmed?.droppedRuns.contains { $0.id == run.id } ?? true
            }
            let dropped = Set(droppedRuns.map(\.id))
            found = try await catalog.unneededVersions(protecting: Set(offered.map(\.id)).subtracting(dropped))
                .filter { dates[$0.endRun!]! < limit }
        case .excludedFiles(let matcher):
            let places = try await CopyPlaces(catalog)
            found = try await catalog.copies(withFolders: true).filter {
                matcher.decision(for: places.fullPath(of: $0), isFolder: $0.version.kind == .folder) == .exclude
            }
        case .excludedPhotos(let exclusions):
            let places = try await CopyPlaces(catalog), paths = try await catalog.files(leftOutBy: exclusions)
            found = paths.isEmpty ? [] : try await catalog.copies().filter { paths.contains(places.fullPath(of: $0)) }
        case .deletedFiles:
            found = try await catalog.unneededVersions(
                protecting: Set(catalog.offeredRuns().map(\.id)), includingRetained: true)
        }
        let allowed = confirmed.map { Set($0.versions.map(\.id)) }
        versions = found.filter { allowed?.contains($0.id) ?? true }
            .sorted { ($0.sourceID, $0.path, $0.id) < ($1.sourceID, $1.path, $1.id) }
        for version in versions { total.add(version) }
    }

    private static func pause(_ catalog: Catalog) async throws -> Pause? {
        guard try await catalog.lastCompleteRun() != nil else { return .nothingComplete }
        let last = try await catalog.runsByFolder().values.filter(\.isBackup).max { $0.id < $1.id }!
        return last.status == .complete ? nil : .lastRun(last)
    }

    /// When each run ended. Never earlier than for the run before, so a clock that was wrong for a while
    /// makes nothing look older.
    private static func dates(_ catalog: Catalog) async throws -> [Catalog.Run.ID: Date] {
        var latest = Date.distantPast, dates: [Catalog.Run.ID: Date] = [:]
        for run in try await catalog.runsByFolder().values.sorted(by: { $0.id < $1.id }) {
            latest = max(latest, run.finishedAt ?? run.startedAt)
            dates[run.id] = latest
        }
        return dates
    }
}
