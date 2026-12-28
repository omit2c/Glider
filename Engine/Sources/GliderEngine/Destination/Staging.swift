import CryptoKit
import Foundation

/// A complete copy in `.glider/staging`, ready to be moved to its place.
public struct StagedCopy: Hashable, Sendable {
    public let place: DestinationPlace
    /// What was copied, as the source described it while it was read.
    public let facts: FileFacts
    /// Empty for links.
    public let sha256: [UInt8]?
    /// Empty for files.
    public let linkTarget: [UInt8]?
    public let destination: Catalog.Version.Destination
    public let losses: Set<MetadataLoss>

    public func version(at path: RelativePath) -> Catalog.Version {
        Catalog.Version(path: path, facts: facts, sha256: sha256, linkTarget: linkTarget, destination: destination)
    }
}

extension DestinationStore {
    /// Copies a file into the staging area. If anything goes wrong, the unfinished copy is removed.
    ///
    /// `checkpoint` is called before each block and may throw to stop.
    public func stage(
        _ source: SourceFile, run: String, step: String, checkpoint: () throws -> Void = {}
    ) throws -> StagedCopy {
        try requireClaim()
        let place = DestinationPlace.staging(run: run, step: step)
        let path = try place.path()
        let file = try inFolder(of: path, for: place) {
            do { return try root.createFile(path, for: place) } catch POSIXError.EEXIST {
                throw DestinationError.nameTaken(place, by: step)
            }
        }
        var isOpen = true
        do {
            let (sha256, count) = try copyContents(source, to: file, for: place, checkpoint)
            var losses = try copyMetadata(source, to: file)
            try source.requireUnchanged(bytesRead: count)
            // Network file systems may report a failed write only here.
            isOpen = false
            guard close(file) == 0 else { throw root.error(errno, place) }

            guard let found = try root.find(path, for: place), found.kind == .file, found.copy.size == count else {
                throw DestinationError.failed(place, errno: EIO)
            }
            if !Self.isClose(found, to: source.facts) { losses.insert(.modificationTime) }
            return StagedCopy(
                place: place, facts: source.facts, sha256: sha256, linkTarget: nil, destination: found.copy, losses: losses)
        } catch {
            if isOpen { close(file) }
            if error as? DestinationError != .connectionLost { try? root.remove(path) }
            throw error
        }
    }

    /// Stores a link itself, whatever it points to.
    public func stageLink(_ path: RelativePath, in source: ScanSource, run: String, step: String) throws -> StagedCopy {
        try requireClaim()
        let (target, facts) = try SourceFile.link(path, in: source)
        let place = DestinationPlace.staging(run: run, step: step)
        let staged = try place.path()
        try inFolder(of: staged, for: place) {
            // Neither call can refuse links on the way, so both start from the opened folder.
            let folder = try root.folder(staged.parent!, for: place)
            let name = Array(step.utf8CString)
            guard symlinkat(target.map(CChar.init(bitPattern:)) + [0], folder.descriptor, name) == 0 else {
                switch errno {
                case EEXIST: throw DestinationError.nameTaken(place, by: step)
                case ENOTSUP, EPERM: throw DestinationError.linksNotSupported(place)
                default: throw root.error(errno, place)
                }
            }
            _ = utimensat(folder.descriptor, name, Self.times(facts), AT_SYMLINK_NOFOLLOW)
        }
        guard let found = try root.find(staged, for: place), found.kind == .link else {
            throw DestinationError.linksNotSupported(place)
        }
        return StagedCopy(
            place: place, facts: facts, sha256: nil, linkTarget: target, destination: found.copy,
            losses: Self.isClose(found, to: facts) ? [] : [.modificationTime])
    }

    /// Removes a copy that is not needed. It may be gone already.
    public func discard(_ copy: StagedCopy) throws {
        try requireClaim()
        guard case .staging = copy.place else { preconditionFailure("Only staged copies can be discarded") }
        try root.remove(copy.place.path(), for: copy.place)
    }

    // MARK: Contents

    private func copyContents(
        _ source: SourceFile, to file: Int32, for place: DestinationPlace, _ checkpoint: () throws -> Void
    ) throws -> (sha256: [UInt8], count: Int64) {
        // Most files are small. One byte more than expected shows at once if the file has grown.
        let size = Int(clamping: min(max(source.facts.size, 0) + 1, Self.blockSize))
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: size, alignment: 16)
        defer { buffer.deallocate() }
        var hash = SHA256()
        var total: Int64 = 0
        while true {
            try checkpoint()
            let count = try source.read(into: buffer)
            if count == 0 { return (Array(hash.finalize()), total) }
            total += Int64(count)
            // Otherwise a file that grows as fast as it is read would never end.
            guard total <= source.facts.size else { throw SourceError.changed(source.path) }
            let block = UnsafeRawBufferPointer(rebasing: buffer[..<count])
            hash.update(bufferPointer: block)
            var written = 0
            while written < count {
                let result = write(file, block.baseAddress! + written, count - written)
                if result >= 0 { written += result } else if errno != EINTR { throw root.error(errno, place) }
            }
        }
    }

    private static let blockSize: Int64 = 1 << 20

    // MARK: Metadata

    /// The time comes last, because the other changes may touch it.
    private func copyMetadata(_ source: SourceFile, to file: Int32) throws -> Set<MetadataLoss> {
        var losses = try copyExtendedAttributes(source, to: file)
        // The owner can always read the copy, or it could not be checked later. Set-user-ID and similar
        // bits stay out of a folder others may see. The catalog has the original permissions.
        let mode = source.facts.mode & 0o777 | S_IRUSR
        var info = stat()
        if fchmod(file, mode) != 0 || fstat(file, &info) != 0 || info.st_mode & 0o777 != mode { losses.insert(.permissions) }
        if futimens(file, Self.times(source.facts)) != 0 { losses.insert(.modificationTime) }
        return losses
    }

    private func copyExtendedAttributes(_ source: SourceFile, to file: Int32) throws -> Set<MetadataLoss> {
        let length = flistxattr(source.descriptor, nil, 0, 0)
        if length == 0 { return [] }
        var list = [CChar](repeating: 0, count: max(length, 0))
        guard length > 0, flistxattr(source.descriptor, &list, list.count, 0) == length else { return [.allExtendedAttributes] }

        var losses: Set<MetadataLoss> = []
        for raw in list.split(separator: 0) {
            let name = String(decoding: raw.map(UInt8.init(bitPattern:)), as: UTF8.self)
            if Self.isManagedBySystem(name) { continue }
            let size = fgetxattr(source.descriptor, name, nil, 0, 0, 0)
            // Read in one piece. Only an unusually large resource fork gets near this limit.
            guard size >= 0, size <= 64 << 20 else {
                losses.insert(.extendedAttribute(name))
                continue
            }
            var value = [UInt8](repeating: 0, count: size)
            if fgetxattr(source.descriptor, name, &value, size, 0, 0) == size,
               fsetxattr(file, name, value, size, 0, 0) == 0 { continue }
            losses.insert(.extendedAttribute(name))
        }
        return losses
    }

    /// Attributes that describe this Mac's dealings with the file and not the file itself.
    static func isManagedBySystem(_ name: String) -> Bool {
        let names: Set = [
            "com.apple.provenance",        // which app wrote the file, set again by macOS
            "com.apple.macl",              // which apps may open it on this Mac
            "com.apple.quarantine",        // would make the copy warn when opened from the backup
            "com.apple.lastuseddate#PS",   // changes with every opening
            "com.apple.rootless",
        ]
        let prefixes = ["com.apple.system.", "com.apple.fileprovider.", "com.apple.icloud.", "com.apple.clouddocs."]
        return names.contains(name) || prefixes.contains { name.hasPrefix($0) }
    }

    /// Rounded down to what SMB can store. Otherwise the time would seem to change once the share
    /// stops answering from its cache.
    private static func times(_ facts: FileFacts) -> [timespec] {
        var (seconds, part) = facts.modifiedNanoseconds.quotientAndRemainder(dividingBy: 1_000_000_000)
        if part < 0 { (seconds, part) = (seconds - 1, part + 1_000_000_000) }   // before 1970
        return [
            timespec(tv_sec: 0, tv_nsec: Int(UTIME_OMIT)),
            timespec(tv_sec: Int(seconds), tv_nsec: Int(part - part % 100)),
        ]
    }

    private static func isClose(_ found: FoundItem, to facts: FileFacts) -> Bool {
        let (difference, overflow) = found.copy.modifiedNanoseconds.subtractingReportingOverflow(facts.modifiedNanoseconds)
        return !overflow && difference.magnitude < 2_000_000_000   // the coarsest file system, FAT
    }
}
