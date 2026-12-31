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
    public let attributesSHA256: [UInt8]?
    public let destination: Catalog.Version.Destination
    public let losses: Set<MetadataLoss>

    public func version(at path: RelativePath) -> Catalog.Version {
        Catalog.Version(
            path: path, facts: facts, sha256: sha256, linkTarget: linkTarget, attributesSHA256: attributesSHA256,
            destination: destination)
    }

    /// True if this is what the catalog has already, whatever has happened to the earlier copy of it.
    func hasSameContents(as old: Catalog.Version) -> Bool {
        guard facts.kind == old.kind, facts.hasSizeAndTime(of: old) else { return false }
        if facts.kind == .link { return linkTarget == old.linkTarget }
        return sha256 == old.sha256 && attributesSHA256 == old.attributesSHA256
    }
}

extension DestinationStore {
    /// Copies a file into the staging area. If anything goes wrong, the unfinished copy is removed.
    ///
    /// `checkpoint` is called before each block and may throw to stop. `progress` gets the size of each
    /// block once it is written.
    public func stage(
        _ source: SourceFile, run: String, worker: String, step: String, checkpoint: () throws -> Void = {},
        progress: (Int) -> Void = { _ in }
    ) throws -> StagedCopy {
        try requireClaim()
        let place = DestinationPlace.staging(run: run, worker: worker, step: step)
        let path = try path(place)
        let file = try inFolder(of: path, for: place) {
            do { return try root.createFile(path, for: place) } catch POSIXError.EEXIST {
                throw DestinationError.nameTaken(place, by: step)
            }
        }
        var isOpen = true
        do {
            // With cached writes, or with a time set before closing, an SMB server replaces the time about
            // two seconds later. Local volumes do not, and there it would only slow down large files.
            if root.isNetwork { root.uncache(file, at: path) }
            let (sha256, count) = try copyContents(source, to: file, for: place, checkpoint, progress)
            // A share has no call that flushes all files at once, see `flush`. Next to creating a file, this is cheap.
            if root.flushesEachFile { try root.flush(file, at: path, for: place) }
            isOpen = false
            try root.close(file, at: path, for: place)
            var losses = try copyExtendedAttributes(source, to: path, for: place)
            let attributes = source.attributesChecksum()
            try source.requireUnchanged(bytesRead: count)

            guard let info = try finish(path, like: source.facts, for: place) else { throw DestinationError.failed(place, errno: EIO) }
            let found = FoundItem(info)
            guard found.kind == .file, found.copy.size == count else { throw DestinationError.failed(place, errno: EIO) }
            losses.formUnion(Self.lostDates(of: source.facts, info))
            if source.hasAccessControlList { losses.insert(.accessControlList) }
            return StagedCopy(
                place: place, facts: source.facts, sha256: sha256, linkTarget: nil, attributesSHA256: attributes,
                destination: found.copy, losses: losses)
        } catch {
            if isOpen { close(file) }
            if error as? DestinationError != .connectionLost { try? root.remove(path) }
            throw error
        }
    }

    /// Stores a link itself, whatever it points to.
    public func stageLink(
        _ path: RelativePath, in source: ScanSource, run: String, worker: String, step: String
    ) throws -> StagedCopy {
        try requireClaim()
        let (target, facts, losses) = try SourceFile.link(path, in: source)
        let place = DestinationPlace.staging(run: run, worker: worker, step: step)
        let staged = try self.path(place)
        try inFolder(of: staged, for: place) {
            // The call cannot refuse links on the way, so it starts from the opened folder.
            let folder = try root.folder(staged.parent!, for: place)
            let name = Array(step.utf8CString)
            guard symlinkat(target.map(CChar.init(bitPattern:)) + [0], folder.descriptor, name) == 0 else {
                switch errno {
                case EEXIST: throw DestinationError.nameTaken(place, by: step)
                case ENOTSUP, EPERM: throw DestinationError.linksNotSupported(place)
                default: throw root.error(errno, place)
                }
            }
        }
        guard let info = try finish(staged, like: facts, for: place), FoundItem(info).kind == .link else {
            throw DestinationError.linksNotSupported(place)
        }
        return StagedCopy(
            place: place, facts: facts, sha256: nil, linkTarget: target, attributesSHA256: nil, destination: FoundItem(info).copy,
            losses: losses.union(Self.lostDates(of: facts, info)))
    }

    /// Removes a copy that is not needed. It may be gone already.
    public func discard(_ copy: StagedCopy) throws { try discard(copy.place) }

    func discard(_ place: DestinationPlace) throws {
        try requireClaim()
        guard case .staging = place else { preconditionFailure("Only staged copies can be discarded") }
        try root.remove(place.path(), for: place)
    }

    /// Removes what runs left in the staging area that were interrupted. Nothing may be copied meanwhile.
    public func clearStaging() throws {
        for run in try root.names(in: RelativePath(".glider/staging")) ?? [] where run != ".DS_Store" { try clearStaging(of: run) }
    }

    /// Removes everything a run left in the staging area.
    public func clearStaging(of run: String) throws {
        try requireClaim()
        let folder = try RelativePath(".glider/staging").appending(Array(run.utf8))
        for name in try root.names(in: folder) ?? [] {
            let item = try folder.appending(Array(name.utf8))
            let isFolder = try root.find(item)?.kind == .folder
            if isFolder {
                for name in try root.names(in: item) ?? [] { try root.remove(item.appending(Array(name.utf8))) }
            }
            try root.remove(item, isFolder: isFolder)
        }
        state.withLock { known in known.folders = known.folders.filter { !$0.isInside(folder) } }
        try root.remove(folder, isFolder: true)
    }

    /// Reads the item at a place back and tells whether it is the same as a staged copy.
    ///
    /// This is how a file is recognized that was moved but never recorded, because the connection broke
    /// off in between. Size and time have to match as well, and the exact name.
    public func holds(_ copy: StagedCopy, at place: DestinationPlace, checkpoint: () throws -> Void = {}) throws -> Bool {
        guard case .current(let path) = place else { return false }
        return try holds(copy.version(at: path), at: place, checkpoint: checkpoint)
    }

    package func holds(_ copy: Catalog.Version, at place: DestinationPlace, checkpoint: () throws -> Void = {}) throws -> Bool {
        try readBack(copy, at: place, checkpoint: checkpoint) == .intact
    }

    enum ReadBack: Sendable {
        case intact
        /// The file is there, but with other contents.
        case damaged
        /// Missing, or something else is in its place, or it was touched. Its contents may be right.
        case different
    }

    func readBack(_ copy: Catalog.Version, at place: DestinationPlace, checkpoint: () throws -> Void = {}) throws -> ReadBack {
        let path = try path(place)
        guard let found = try root.find(path, for: place) else { return .different }
        if let name = root.nameOnDisk(path), String(decoding: name, as: UTF8.self) != String(decoding: path.name, as: UTF8.self) {
            return .different
        }
        if let target = copy.linkTarget {
            return try found.kind == .link && root.readLink(path, for: place) == target ? .intact : .different
        }
        guard found.kind == .file, let known = copy.destination else { return .different }
        guard found.copy.size == known.size else { return .damaged }
        guard found.matches(known) else { return .different }
        return try self.checksum(at: place, checkpoint: checkpoint) == copy.sha256 ? .intact : .damaged
    }

    /// Reads a file completely.
    func checksum(at place: DestinationPlace, checkpoint: () throws -> Void) throws -> [UInt8] {
        let path = try path(place)
        let file = try root.openFile(path, for: place)
        defer { close(file) }
        // What this Mac remembers of its own writes says nothing about the server.
        if root.isNetwork { root.uncache(file, at: path) }
        let throttle = throttle
        return try Checksum.sha256(checkpoint: checkpoint) { buffer in
            while true {
                let count = Darwin.read(file, buffer.baseAddress, buffer.count)
                if count >= 0 {
                    try throttle?.pass(count, checkpoint: checkpoint)
                    return count
                }
                if errno != EINTR { throw root.error(errno, place) }
            }
        }
    }

    // MARK: Second copies

    /// Makes another copy of one in `Current`. Returns nothing if that one is not what the catalog knows.
    func stageAgain(
        _ path: RelativePath, _ version: Catalog.Version, run: String, worker: String, step: String, checkpoint: () throws -> Void,
        progress: (Int) -> Void
    ) throws -> StagedCopy? {
        let place = DestinationPlace.current(path)
        guard let known = version.destination, try look(at: place)?.matches(known) == true else { return nil }
        let descriptor = try root.openFile(self.path(place), for: place)
        do {
            let file = try SourceFile(path, takingOver: descriptor, facts: FileFacts(version), watch: SourceWatch())
            let copy = try stage(file, run: run, worker: worker, step: step, checkpoint: checkpoint, progress: progress)
            if copy.sha256 == version.sha256 { return copy }
            try discard(copy)
            return nil
        } catch SourceError.failed(_, let code) {
            // Here, the source is the destination.
            throw root.error(code, place)
        }
    }

    /// Whether a second copy of a file takes neither time nor space.
    var canClone: Bool {
        var info = statfs()
        guard !root.isNetwork, fstatfs(root.descriptor, &info) == 0 else { return false }
        return withUnsafeBytes(of: info.f_fstypename) { $0.starts(with: Array("apfs".utf8CString).map(UInt8.init(bitPattern:))) }
    }

    /// Makes a second copy that shares its contents with the first. Returns false if the volume cannot do that.
    func clone(_ from: DestinationPlace, _ version: Catalog.Version, to place: DestinationPlace) throws -> Bool {
        try requireClaim()
        guard canClone, let known = version.destination else { return false }
        let source = try path(from), target = try path(place)
        guard let found = try root.find(source, for: from), found.matches(known) else { throw DestinationError.changedOutside(from, found: nil) }
        return try inFolder(of: target, for: place) {
            if clonefileat(root.descriptor, root.cString(source), root.descriptor, root.cString(target), UInt32(CLONE_NOFOLLOW_ANY)) == 0 { return true }
            if [ENOTSUP, EXDEV, EINVAL].contains(errno) { return false }
            throw root.error(errno, place)
        }
    }

    // MARK: Contents

    private func copyContents(
        _ source: SourceFile, to file: Int32, for place: DestinationPlace, _ checkpoint: () throws -> Void,
        _ progress: (Int) -> Void
    ) throws -> (sha256: [UInt8], count: Int64) {
        let throttle = throttle
        // Most files are small. One byte more than expected shows at once if the file has grown.
        let size = Int(clamping: min(max(source.facts.size, 0) + 1, throttle?.blockSize(atMost: Self.blockSize) ?? Self.blockSize))
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: size, alignment: Int(getpagesize()))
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
            progress(count)
            try throttle?.pass(count, checkpoint: checkpoint)
        }
    }

    /// Each uncached write waits for the server, so larger blocks lose less time on a slow connection.
    private static let blockSize: Int64 = 4 << 20

    // MARK: Metadata

    /// Sets dates and permissions, which has to come last, and returns what the destination made of them.
    private func finish(_ path: RelativePath, like facts: FileFacts, for place: DestinationPlace) throws -> stat? {
        // The owner can always read the copy, or it could not be checked later. Set-user-ID and similar
        // bits stay out of a folder others may see. The catalog has the original permissions.
        let mode = facts.kind == .link || losesPermissions ? nil : facts.mode & 0o777 | S_IRUSR
        let time = FoundItem.inSteps(facts.modifiedNanoseconds)
        let created = facts.createdNanoseconds.map(FoundItem.inSteps)
        if !root.setAttributes(of: path, modifiedNanoseconds: time, createdNanoseconds: created, mode: mode), mode != nil {
            _ = root.setAttributes(of: path, modifiedNanoseconds: time, createdNanoseconds: created, mode: nil)
        }
        guard let info = try root.status(of: path, for: place) else { return nil }
        if let mode, info.st_mode & 0o777 != mode { state.withLock { $0.losesPermissions = true } }
        return info
    }

    private static func lostDates(of facts: FileFacts, _ info: stat) -> Set<MetadataLoss> {
        let found = FileFacts(info, kind: facts.kind)
        var losses: Set<MetadataLoss> = []
        if !FoundItem.isSameTime(found.modifiedNanoseconds, as: facts.modifiedNanoseconds) { losses.insert(.modificationTime) }
        if let created = facts.createdNanoseconds, !(found.createdNanoseconds.map { FoundItem.isSameTime($0, as: created) } ?? false) {
            losses.insert(.creationTime)
        }
        return losses
    }

    /// Opens the copy again, but only if there is something to set. Most files have no attributes.
    private func copyExtendedAttributes(
        _ source: SourceFile, to path: RelativePath, for place: DestinationPlace
    ) throws -> Set<MetadataLoss> {
        guard let names = source.attributeNames else { return [.allExtendedAttributes] }
        if names.isEmpty { return [] }
        let file = try root.openFile(path, for: place)
        defer { close(file) }
        var losses: Set<MetadataLoss> = []
        for name in names {
            if let value = source.attribute(name), fsetxattr(file, name, value, value.count, 0, 0) == 0 { continue }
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
}
