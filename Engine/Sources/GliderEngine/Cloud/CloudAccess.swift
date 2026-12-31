import Foundation

/// What Glider asks macOS about files in iCloud.
///
/// All calls block and belong on an `IOThreadPool`. None of them reads contents. Whether a file is
/// offloaded is not asked here, because `lstat` says it at once and reliably: see `FileFacts`.
public protocol CloudAccess: Sendable {
    func state(of url: URL) throws -> CloudState
    /// Returns before the contents have arrived.
    func requestDownload(of url: URL) throws
    /// Gives up the local copy, never the file itself. Throws if macOS refuses, which it does for changes
    /// that are not in iCloud yet.
    func release(_ url: URL) throws
    /// What this user may still write on the volume, without space that macOS could free by itself.
    func freeSpace(at url: URL) throws -> Int64
    /// Nothing if the service needs no app, or if nobody knows which one.
    func isAppRunning(for service: CloudService) -> Bool?
    /// Returns before it runs. Otherwise than `visibly`, it stays in the background.
    func openApp(for service: CloudService, visibly: Bool)
}

public struct CloudState: Hashable, Sendable {
    /// Only a hint, because it can lag behind a change. The refusal by macOS is the real protection.
    public var isUploaded: Bool
    /// Someone has asked for the contents already.
    public var isDownloading: Bool
    public var hasConflict: Bool

    public init(isUploaded: Bool, isDownloading: Bool = false, hasConflict: Bool = false) {
        self.isUploaded = isUploaded
        self.isDownloading = isDownloading
        self.hasConflict = hasConflict
    }
}

/// The real thing, built on what `docs/decisions/0001-icloud.md` has measured.
public struct ICloudAccess: CloudAccess {
    public init() {}

    public func state(of url: URL) throws -> CloudState {
        // A URL remembers what it was told once.
        let values = try URL(filePath: url.path, directoryHint: .notDirectory).resourceValues(forKeys: [
            .ubiquitousItemIsUploadedKey, .ubiquitousItemIsDownloadingKey, .ubiquitousItemHasUnresolvedConflictsKey,
        ])
        return CloudState(
            isUploaded: values.ubiquitousItemIsUploaded ?? false, isDownloading: values.ubiquitousItemIsDownloading ?? false,
            hasConflict: values.ubiquitousItemHasUnresolvedConflicts ?? false)
    }

    public func requestDownload(of url: URL) throws { try FileManager.default.startDownloadingUbiquitousItem(at: url) }

    public func release(_ url: URL) throws { try FileManager.default.evictUbiquitousItem(at: url) }

    public func freeSpace(at url: URL) throws -> Int64 {
        var info = statfs()
        guard statfs(url.path, &info) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        // Some file systems report more blocks than fit.
        let (bytes, isTooLarge) = Int64(clamping: info.f_bavail).multipliedReportingOverflow(by: Int64(info.f_bsize))
        return isTooLarge ? .max : bytes
    }
}

/// Why a file did not come from iCloud.
enum CloudError: Error {
    /// It did not arrive in time.
    case stalled
    case failed(String)
    /// iCloud wants to be left alone for a while.
    case busy(CloudBusy)
    /// So many others failed right before that this one was not even requested.
    case unavailable
    /// The app of the service was closed and did not come back.
    case appClosed
    /// It does not fit on this Mac right now.
    case noSpace

    /// What macOS answers to a request.
    init(answer error: any Error) { self = CloudBusy(error).map(Self.busy) ?? .failed(CloudBusy.describe(error)) }
}

extension ConcurrencyLimits {
    /// Downloads at once. The maximum is for the automatic mode.
    static let cloud = (start: 4, maximum: 16)
}

extension Preset {
    /// Used if the preset has no numbers of its own.
    public static let defaultDownloadBudget: Int64 = 10_000_000_000
    public static let defaultFreeSpaceReserve: Int64 = 5_000_000_000
}
