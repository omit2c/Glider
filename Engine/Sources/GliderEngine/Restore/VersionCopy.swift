import Foundation

/// Gets a single version of a file from the backup, to look at it without restoring it. Nobody can edit the
/// copy in the backup by accident that way, and what is shown has been compared with the catalog.
public final class VersionCopy: Sendable {
    /// `copying`, with one file.
    public var progress: AsyncStream<RunProgress> { meter.stream }

    private let location: BackupSetLocation
    private let meter = ProgressMeter()
    private let pool = IOThreadPool(name: "Glider quick look", threads: 1)

    public init(_ location: BackupSetLocation) { self.location = location }

    /// The new file has the name of the original and is read-only. `folder` has to exist. If this fails or is
    /// canceled, nothing is left in it.
    public func write(_ entry: Catalog.Entry, into folder: URL) async throws -> URL {
        meter.start()
        defer { meter.stop() }
        guard entry.version.kind == .file else { throw RestoreProblem.missing }
        let lock = try location.lockForReading()
        defer { lock.release() }
        let free = try folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage ?? .max
        guard entry.version.size < free else { throw CocoaError(.fileWriteOutOfSpace) }
        meter.change {
            $0.phase = .copying
            $0.filesTotal = 1
            $0.bytesTotal = entry.version.size
        }
        let reader = try await CopyReader(location, location.openCatalog(), pool, stallLimit: RunCoordinator.stallLimit)
        let target = folder.appending(path: String(decoding: entry.path.name, as: UTF8.self))
        do {
            try await reader.find(entry) { [meter] place, job in
                let portion = ProgressPortion(files: 1, bytes: entry.version.size, of: meter)
                defer { portion.giveUp() }
                guard FileManager.default.createFile(atPath: target.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                    throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: target.path])
                }
                let file = try FileHandle(forWritingTo: target)
                defer { try? file.close() }
                try reader.read(entry, at: place, checkpoint: job.checkpoint) {
                    try file.write(contentsOf: $0)
                    portion.read($0.count)
                }
                portion.finish()
            }
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o400, .modificationDate: entry.version.modified], ofItemAtPath: target.path)
        } catch {
            try? FileManager.default.removeItem(at: target)
            throw error
        }
        return target
    }
}
