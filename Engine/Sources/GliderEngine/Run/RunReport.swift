import Foundation

/// What became of one run.
public struct RunReport: Sendable {
    /// Empty if the run ended before the catalog knew of it.
    public internal(set) var run: Catalog.Run.ID?
    public internal(set) var status = Catalog.Run.Status.running
    /// Why the run failed.
    public internal(set) var failure: (any Error)?

    /// What the scan found, before anything was copied.
    public internal(set) var planned = ChangePlan.Summary()
    /// New in `Current` and recorded in the catalog. Includes `replaced`.
    public internal(set) var copied = ChangePlan.Total()
    /// Items that took the place of an earlier copy.
    public internal(set) var replaced = ChangePlan.Total()
    /// Copies that only got another place in the backup.
    public internal(set) var moved = ChangePlan.Total()
    /// Gone at the source and treated as the strategy says.
    public internal(set) var deleted = ChangePlan.Total()
    /// Items whose contents are the same, while their time, permissions or identity are not. Only the
    /// catalog was updated.
    public internal(set) var catalogUpdates = 0

    /// Everything that belongs to the backup but is not backed up as it is now. Sorted by path.
    public internal(set) var omissions: [Omission] = []
    /// Left out by the scan, without items excluded by a rule. Does not make a run incomplete.
    public internal(set) var skipped: [Item: SkipReason] = [:]
    /// Still backed up, but no longer part of the backup.
    public internal(set) var outOfScope: [Item] = []
    /// Not found, but not proven to be gone either.
    public internal(set) var unconfirmed: [Item] = []
    /// Why nothing may be deleted, by source name.
    public internal(set) var deletionBlocks: [RelativePath: ChangePlan.DeletionBlock] = [:]
    /// Sources in which so much would be replaced or removed that the user has to confirm it first.
    public internal(set) var held: [RelativePath: ChangePlan.Extent] = [:]
    /// Copies that someone else has removed from the destination. Glider noticed because it was about to
    /// replace or move them.
    public internal(set) var missingCopies: [Item] = []
    /// Damaged copies that took a new one with the same contents. Those that were missing are in `missingCopies`.
    public internal(set) var repairedCopies: [Item] = []
    /// An interrupted run whose open steps were finished or undone before this one started.
    public internal(set) var recovered: Catalog.Run.ID?
    public internal(set) var metadataLosses: [MetadataLoss: Loss] = [:]
    /// The destination does not keep permissions. That concerns every file, so it is said only once.
    /// Restoring takes them from the catalog.
    public internal(set) var losesPermissions = false
    public internal(set) var suggestions: [FolderSuggestion] = []
    /// How long the parts of the run took, pauses included.
    public internal(set) var times: [RunProgress.Phase: Duration] = [:]
    /// Why the destination has no copy of the catalog with this run. The backup itself is not affected, and
    /// the next run tries again. Until then, another Mac could not show this run.
    public internal(set) var catalogExportFailure: (any Error)?

    /// Files that Glider has fetched from iCloud.
    public internal(set) var downloaded = ChangePlan.Total()
    /// Fetched files whose local copy is gone again.
    public internal(set) var released = ChangePlan.Total()
    /// Fetched files that stay on this Mac although the preset saves space. That is no omission: they may
    /// well be backed up.
    public internal(set) var keptDownloads: [Item: KeptReason] = [:]

    /// How much of the Photos library is in the backup now. Empty without photos, and if the library could not be read.
    public internal(set) var photos: PhotoProgress?
    /// Empty if the preset makes no folders for albums.
    public internal(set) var albums: AlbumReport?

    /// Names that the destination may treat as one. The omitted item comes first.
    public var nameCollisions: [(omitted: Item, kept: Item)] {
        omissions.compactMap { omission in
            guard case .sameName(let other) = omission.reason else { return nil }
            return (omission.item, Item(source: omission.item.source, path: other))
        }
    }

    public struct Item: Hashable, Sendable {
        /// The folder name of the source at the destination.
        public var source: RelativePath
        /// Relative to the source. Empty for the source itself.
        public var path: RelativePath?

        /// Starts with the name of the source, as in `Current`.
        public var fullPath: RelativePath { path.map(source.appending) ?? source }
    }

    /// The same loss usually affects every file of a destination, so only some of them are named.
    public struct Loss: Hashable, Sendable {
        static let maximumExamples = 20
        public internal(set) var count = 0
        public internal(set) var examples: [Item] = []

        mutating func add(_ item: Item) {
            count += 1
            if examples.count < Self.maximumExamples { examples.append(item) }
        }
    }

    public struct Omission: Hashable, Sendable {
        public var item: Item
        public var reason: Reason
        /// The user has decided that this item may be missing.
        public internal(set) var isAccepted = false
        /// The newest version that is still kept. The state of this run shows it instead.
        public internal(set) var olderVersion: Catalog.Entry?
    }

    /// Why the local copy of a downloaded file was not released.
    public enum KeptReason: Hashable, Sendable {
        /// macOS offloaded it only during the run, so it was on this Mac before.
        case wasLocal
        /// Changed since it was requested or backed up.
        case sourceChanged
        /// macOS was not done with the download.
        case stillDownloading
        /// iCloud does not have its latest state yet, or there is a conflict.
        case notUploaded
        /// Its copy could not be confirmed at the destination.
        case copyNotConfirmed
        /// Its copy at the destination has other contents. That is an omission, too.
        case copyDamaged
        /// Says how macOS refused, without any path.
        case refused(String)
        /// The same, and the app of the service was closed.
        case appClosed
        /// The run ended first, or the file could not be backed up.
        case unfinished
    }

    public enum Reason: Hashable, Sendable {
        /// The contents exist only in iCloud.
        case onlineOnly
        /// The download did not get anywhere.
        case downloadStalled
        /// Says what macOS answered, without any path.
        case downloadFailed(String)
        /// So many downloads in a row failed that this one was not tried.
        case iCloudNotAvailable
        /// The app of the service was closed and did not come back.
        case appClosed
        /// Larger than the download budget of the preset. For a file package, all its missing files count.
        case exceedsDownloadBudget(needed: Int64)
        /// The download would use up the reserve of free space on this Mac.
        case notEnoughLocalSpace(needed: Int64)
        /// The same for photos. Said about all that are left, because the next backup goes on there.
        case waitsForLocalSpace
        /// It changed during every attempt. For a file package, something in it did.
        case changedWhileCopying
        /// Gone since the scan.
        case vanished
        /// Photos lists the item, but not its original.
        case noOriginal
        case unreadable(errno: Int32)

        /// Another item of the source has a name the destination may treat as the same.
        case sameName(as: RelativePath)
        /// The destination has something else at this path that the catalog does not know.
        case nameTaken(by: String)
        case nameNotAllowed
        /// The name has more than 255 bytes, or the path as a whole is too long.
        case nameTooLong
        /// The destination would store it under another name, for example `CON` on an SMB share.
        case nameReserved
        case linksNotSupported
        /// Something that may not be deleted has to make room first.
        case inTheWay
        case insideOmittedFolder
        /// Someone changed the destination, for example by putting a link in the path.
        case destinationChanged
        case notWritten(errno: Int32)
        /// Read back from the destination, the copy had other contents.
        case copyDamaged

        /// Too much would be replaced or removed at once, or the source is another folder now.
        case awaitingConfirmation

        /// False for reasons that call for a decision about the backup and not about the item.
        public var canBeAccepted: Bool { ![.awaitingConfirmation, .destinationChanged, .copyDamaged, .waitsForLocalSpace].contains(self) }

        /// The item itself is fine, but its contents did not get here.
        var isMissingDownload: Bool {
            switch self {
            case .onlineOnly, .downloadStalled, .downloadFailed, .iCloudNotAvailable, .appClosed: true
            default: false
            }
        }
    }
}

extension RunReport.Reason {
    /// Returns nothing for errors that do not concern this item alone.
    init?(_ error: any Error) {
        switch error {
        case SourceError.missing: self = .vanished
        case SourceError.changed: self = .changedWhileCopying
        case SourceError.offloaded: self = .onlineOnly
        case CloudError.stalled: self = .downloadStalled
        case CloudError.failed(let answer): self = .downloadFailed(answer)
        case CloudError.busy(let busy): self = .downloadFailed(busy.answer)
        case CloudError.unavailable: self = .iCloudNotAvailable
        case CloudError.appClosed: self = .appClosed
        case CloudError.noSpace: self = .waitsForLocalSpace
        case SourceError.failed(_, let errno): self = .unreadable(errno: errno)
        case DestinationError.nameTaken(_, let name): self = .nameTaken(by: name)
        case DestinationError.nameNotAllowed: self = .nameNotAllowed
        case DestinationError.nameTooLong: self = .nameTooLong
        case DestinationError.nameReserved: self = .nameReserved
        case DestinationError.linksNotSupported: self = .linksNotSupported
        case DestinationError.linkInPath, DestinationError.changedOutside: self = .destinationChanged
        case DestinationError.failed(.some, let errno): self = .notWritten(errno: errno)
        default: return nil
        }
    }

    /// Stored in the catalog, so existing texts must not change.
    public var code: String {
        switch self {
        case .onlineOnly: "onlineOnly"
        case .downloadStalled: "downloadStalled"
        case .downloadFailed(let answer): "downloadFailed:\(answer)"
        case .iCloudNotAvailable: "iCloudNotAvailable"
        case .appClosed: "appClosed"
        case .exceedsDownloadBudget(let needed): "exceedsDownloadBudget:\(needed)"
        case .notEnoughLocalSpace(let needed): "notEnoughLocalSpace:\(needed)"
        case .waitsForLocalSpace: "waitsForLocalSpace"
        case .changedWhileCopying: "changedWhileCopying"
        case .vanished: "vanished"
        case .noOriginal: "noOriginal"
        case .unreadable(let errno): "unreadable:\(errno)"
        case .sameName(let other): "sameName:\(other)"
        case .nameTaken(let name): "nameTaken:\(name)"
        case .nameNotAllowed: "nameNotAllowed"
        case .nameTooLong: "nameTooLong"
        case .nameReserved: "nameReserved"
        case .linksNotSupported: "linksNotSupported"
        case .inTheWay: "inTheWay"
        case .insideOmittedFolder: "insideOmittedFolder"
        case .destinationChanged: "destinationChanged"
        case .notWritten(let errno): "notWritten:\(errno)"
        case .copyDamaged: "copyDamaged"
        case .awaitingConfirmation: "awaitingConfirmation"
        }
    }
}

/// Reasons for a failed run besides `DestinationError`, `CatalogError` and `IOThreadPoolError`.
public enum RunFailure: Error, Hashable {
    case invalidPreset([Preset.Problem])
    /// The preset has a backup set, but this Mac has no catalog for it.
    case missingCatalog
    case notEnoughSpace(needed: Int64, free: Int64)
    /// New files were backed up, but the state is not complete enough for time travel.
    case incompleteScan
    /// Another run of this backup set is under way on this Mac.
    case alreadyRunning
    /// The preset backs up photos, which needs macOS 27.
    case photosNotAvailable
    /// The set has complete earlier states, and another strategy would destroy them.
    case strategyNeedsNewBackupSet
    /// An earlier run was interrupted, and these files do not tell what it had done. Nothing is changed
    /// until the user has looked at them.
    case unclearAfterInterruption([RelativePath])
    /// The destination has a journal or an exported catalog that this catalog does not know. `CatalogImport`
    /// brings this Mac up to date.
    case outdatedCatalog
}
