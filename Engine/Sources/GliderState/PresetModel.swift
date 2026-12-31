import Foundation
import GliderEngine
import Observation

/// One preset with everything the window shows about it.
@MainActor @Observable public final class PresetModel: Identifiable {
    public nonisolated let id: Preset.ID
    public internal(set) var preset: Preset {
        didSet { if preset.speedLimit != oldValue.speedLimit { throttle.set(preset.speedLimit) } }
    }
    /// Shared by everything that runs for this preset, so that a new limit counts right away.
    @ObservationIgnored let throttle: Throttle
    public internal(set) var job: Job? {
        didSet { if let job { log = job.log } }
    }
    /// Of the running job, or of the last one since the app was started.
    public private(set) var log: ActivityLog?
    /// Another backup has to finish first.
    public internal(set) var isQueued = false
    /// Why a backup that is due by itself has not started.
    public internal(set) var waiting: Autopilot.Waiting?
    /// When the schedule asks for the next one.
    public internal(set) var nextStart: Date?

    public internal(set) var attempt: Attempt?
    /// Only for backups since the app was started.
    public internal(set) var report: RunReport?
    /// What went wrong the last time, with enough detail to offer a way out.
    public internal(set) var failure: (any Error)?
    public internal(set) var cleanupReport: CleanupReport?
    public internal(set) var integrityReport: IntegrityReport?
    /// Folders the last scan found conspicuous.
    var found: [FolderSuggestion] = []

    /// Newest first, from the catalog. Includes runs that failed or were stopped.
    public internal(set) var runs: [Catalog.Run] = []
    public internal(set) var lastComplete: Catalog.Run?
    /// Of the newest run that counts as a state.
    public internal(set) var omissions: [OmittedItem] = []
    /// How much of the Photos library the last backup has left in the backup. Empty for folders.
    public internal(set) var photos: PhotoProgress?
    /// Files of photos that are not in the library any more, although Photos has not said that they were deleted.
    public internal(set) var missingPhotos: [RelativePath] = []
    /// What the last backup says about the Hidden album. Empty for folders, and if the preset leaves hidden photos out.
    public var hiddenPhotos: HiddenPhotos? { preset.photos?.hidden == .excluded ? nil : foundHiddenPhotos }
    var foundHiddenPhotos: HiddenPhotos?
    /// Of the copies, as far as they were read again.
    public internal(set) var health = BackupHealth()

    /// Of the volume with the backup, the last time it was there.
    public internal(set) var space: SpaceHistory.Sample?
    var spaceHistory = SpaceHistory()
    /// What the backup takes up there. Only known once somebody wanted to see it.
    public internal(set) var storage: StorageUse.Totals?
    /// What the catalog tells about the files. Only known once somebody wanted to see it.
    public internal(set) var statistics: BackupStatistics?
    /// Something has changed the catalog since.
    @ObservationIgnored var hasOldStatistics = true

    init(_ preset: Preset) {
        id = preset.id
        self.preset = preset
        throttle = Throttle(preset.speedLimit)
    }

    public var isBusy: Bool { job != nil || isQueued }
    /// Also for a preset that was connected to a backup of photos and can only restore.
    public var isPhotos: Bool { preset.photos != nil || photos != nil }
    public var hasBackup: Bool { preset.backupSetID != nil }

    /// Without what the user has ignored or excluded since.
    public var suggestions: [FolderSuggestion] {
        // Photos are in folders by month, and nobody wants to leave out one of them.
        guard preset.photos == nil else { return [] }
        let excluded = preset.rules.compactMap { rule -> RelativePath? in
            if rule.isEnabled, case .path(let path) = rule.kind { path } else { nil }
        }
        return found.filter { suggestion in
            !preset.ignoredSuggestions.contains(suggestion.path) && !excluded.contains { suggestion.path.isInside($0) }
        }
    }

    public var spaceWarning: SpaceHistory.Warning? { space.flatMap(spaceHistory.warning) }

    public var openOmissions: [OmittedItem] { omissions.filter { !$0.isAccepted } }

    /// Without photos that only wait for space on this Mac. Those can be thousands, and nothing is wrong with them.
    public var problems: [OmittedItem] { openOmissions.filter { !$0.waitsForSpace } }

    /// The library is not in the backup completely, and the only reason is that the Mac has too little space.
    public var isWaitingForSpace: Bool { photos.map { $0.left > 0 } == true && !openOmissions.isEmpty && problems.isEmpty }

    public enum Status: Hashable, Sendable {
        case working, queued, neverRun, complete
        /// Files are missing or something waits for a decision.
        case needsAttention
        case failed, stopped
    }

    public var status: Status {
        if job != nil { return .working }
        if isQueued { return .queued }
        switch attempt?.outcome {
        case nil: return .neverRun
        case .failed: return .failed
        case .canceled: return .stopped
        case .omissions:
            let isSettled = !omissions.isEmpty && openOmissions.isEmpty && report?.deletionBlocks.isEmpty ?? true
            return isSettled && holds.isEmpty && !health.hasNews ? .complete : .needsAttention
        case .complete: return holds.isEmpty && !health.hasNews ? .complete : .needsAttention
        }
    }

    /// Something in one source that only the user can decide.
    public struct Hold: Hashable, Sendable, Identifiable {
        public enum Reason: Hashable, Sendable {
            /// So many copies would be replaced or removed.
            case manyChanges(ChangePlan.Extent)
            /// The source has no files any more.
            case emptySource
            /// Another folder is where the source was.
            case newFolder
        }

        public var source: RelativePath
        public var reason: Reason
        public var id: RelativePath { source }

        /// Allows only what is shown. If an empty source or a new folder means that many copies would go, that is
        /// held in turn, with its extent.
        public var approval: Approval {
            switch reason {
            case .manyChanges(let extent): Approval(affected: extent.affected)
            case .emptySource: Approval(allowsEmptySource: true)
            case .newFolder: Approval(allowsNewFolder: true)
            }
        }
    }

    public var holds: [Hold] {
        guard let report else { return [] }
        return Self.holds(report.held, report.deletionBlocks, isPhotos: preset.photos != nil)
    }

    nonisolated static func holds(
        _ held: [RelativePath: ChangePlan.Extent], _ blocks: [RelativePath: ChangePlan.DeletionBlock], isPhotos: Bool
    ) -> [Hold] {
        var blocks = blocks
        // One library fills several folders, but is only one question.
        if isPhotos, blocks[Preset.Source.photosFolder] != nil { blocks = blocks.filter { $0.key == Preset.Source.photosFolder } }
        var holds = held.mapValues { Hold.Reason.manyChanges($0) }
        for (source, block) in blocks {
            switch block {
            case .sourceEmpty: holds[source] = .emptySource
            case .sourceReplaced: holds[source] = .newFolder
            case .sourceMissing, .incompleteScan: break
            }
        }
        return holds.map { Hold(source: $0.key, reason: $0.value) }.sorted { $0.source < $1.source }
    }
}

/// A file that belongs to the backup and is not in it as it is now. From the last report or the catalog.
public struct OmittedItem: Hashable, Sendable, Identifiable {
    /// Starts with the name of the source.
    public var path: RelativePath
    /// See `RunReport.Reason.code`.
    public var code: String
    public var isAccepted: Bool
    /// The state shows this older version instead.
    public var hasOlderVersion: Bool

    public var id: RelativePath { path }

    /// A photo that comes with one of the next backups.
    public var waitsForSpace: Bool { code == "waitsForLocalSpace" }

    /// Some reasons call for a decision about the whole backup.
    public var canBeAccepted: Bool { !["awaitingConfirmation", "destinationChanged", "copyDamaged", "waitsForLocalSpace"].contains(code) }

    init(_ omission: RunReport.Omission) {
        path = omission.item.fullPath
        code = omission.reason.code
        isAccepted = omission.isAccepted
        hasOlderVersion = omission.olderVersion != nil
    }

    init?(_ omission: Catalog.Omission, sources: [Catalog.Source.ID: String]) {
        guard let name = sources[omission.sourceID], let source = try? RelativePath(name) else { return nil }
        path = source.appending(omission.path)
        code = omission.reason
        isAccepted = omission.isAccepted
        hasOlderVersion = omission.fallback != nil
    }
}
