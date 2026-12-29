import Foundation
import Synchronization

/// Tells whether a call is waiting for the source right now. If it never returns, the source is to blame
/// and not the destination.
final class SourceWatch: Sendable {
    private let state = Atomic(false)
    var isWaiting: Bool { state.load(ordering: .relaxed) }

    func waiting<Value>(_ work: () throws -> Value) rethrows -> Value {
        // One wait can contain another.
        let before = state.exchange(true, ordering: .relaxed)
        defer { state.store(before, ordering: .relaxed) }
        return try work()
    }
}

/// A source file that is open for reading. Links are never followed, neither at the end of the path
/// nor on the way there.
public final class SourceFile: Sendable {
    public let path: RelativePath
    /// Taken from the open file, not from the scan, so they belong to the contents that are read.
    public let facts: FileFacts
    let descriptor: Int32
    /// Empty for a file that only this process can see.
    private let folder: SourceFolder?
    private let watch: SourceWatch

    public convenience init(_ path: RelativePath, in source: ScanSource) throws {
        try self.init(path, in: source, watch: SourceWatch())
    }

    init(_ path: RelativePath, in source: ScanSource, watch: SourceWatch) throws {
        let folder = try watch.waiting { try SourceFolder(source, for: path) }
        self.folder = folder
        self.path = path
        self.watch = watch
        // Without O_NONBLOCK, a pipe that took the file's place would block forever.
        descriptor = watch.waiting {
            openat(folder.descriptor, folder.relative, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        }
        guard descriptor >= 0 else { throw SourceError(errno, path) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(descriptor)
            throw SourceError.changed(path)
        }
        facts = FileFacts(info, kind: .file)
        // Reading would download the file unless the process has turned that off.
        // From here on, everything has a value, so `deinit` closes the file even if this throws. Closing it here as well
        // could hit a file that another thread has just opened.
        guard !facts.isOffloaded else { throw SourceError.offloaded(path) }
    }

    /// Takes over an open file with contents that come from somewhere else, and `facts` that describe them there. It is
    /// closed together with this object, and also if this fails. See `temporaryFile`.
    init(_ path: RelativePath, takingOver file: Int32, facts: FileFacts, watch: SourceWatch) throws {
        folder = nil
        self.path = path
        self.facts = facts
        self.watch = watch
        descriptor = file
        var info = stat()
        // `deinit` closes the file in this case, too.
        guard fstat(file, &info) == 0, info.st_size == facts.size, lseek(file, 0, SEEK_SET) == 0 else { throw SourceError.changed(path) }
    }

    /// A new file without a name. So its space comes back whatever happens to this process.
    static func temporaryFile() throws(POSIXError) -> Int32 {
        let place = FileManager.default.temporaryDirectory.appending(path: "Glider-\(UUID().uuidString)").path
        let descriptor = open(place, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        unlink(place)
        return descriptor
    }

    deinit { close(descriptor) }

    /// Returns 0 at the end of the file.
    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        while true {
            let count = watch.waiting { Darwin.read(descriptor, buffer.baseAddress, buffer.count) }
            if count >= 0 { return count }
            if errno != EINTR { throw SourceError(errno, path) }
        }
    }

    /// Reads the whole file without copying it. `checkpoint` is called before each block.
    public func checksum(checkpoint: () throws -> Void = {}, progress: (Int) -> Void = { _ in }) throws -> [UInt8] {
        var total: Int64 = 0
        let sha256 = try Checksum.sha256(checkpoint: checkpoint) { buffer in
            let count = try read(into: buffer)
            total += Int64(count)
            guard total <= facts.size else { throw SourceError.changed(path) }
            progress(count)
            return count
        }
        try requireUnchanged(bytesRead: total)
        return sha256
    }

    /// Throws unless the open file is unchanged and still the one at its path. The status change time
    /// counts too, because it also reveals new extended attributes.
    func requireUnchanged(bytesRead: Int64) throws {
        guard let folder else {
            guard bytesRead == facts.size else { throw SourceError.changed(path) }
            return
        }
        var open = stat(), atPath = stat()
        guard bytesRead == facts.size, fstat(descriptor, &open) == 0, FileFacts(open, kind: .file).isUnchanged(since: facts),
              fstatat(folder.descriptor, folder.relative, &atPath, AT_SYMLINK_NOFOLLOW_ANY) == 0,
              atPath.st_dev == open.st_dev, FileFacts(atPath, kind: .file).isUnchanged(since: facts)
        else { throw SourceError.changed(path) }
    }

    private var attributes: ExtendedAttributes { ExtendedAttributes(descriptor: descriptor) }
    var attributeNames: [String]? { attributes.names }
    func attribute(_ name: String) -> [UInt8]? { attributes.value(of: name) }
    func attributesChecksum() -> [UInt8]? { attributes.checksum() }

    var hasAccessControlList: Bool { AccessControlList.exists(on: descriptor) }

    /// What a backup does not keep of a link or folder.
    private static func losses(_ descriptor: Int32) -> Set<MetadataLoss> {
        var losses = Set((ExtendedAttributes(descriptor: descriptor).names ?? []).map(MetadataLoss.extendedAttribute))
        if AccessControlList.exists(on: descriptor) { losses.insert(.accessControlList) }
        return losses
    }

    /// Says nothing about a folder that cannot be opened. Its contents will be reported.
    static func lossesOfFolder(_ path: RelativePath, in source: ScanSource) -> Set<MetadataLoss> {
        guard let folder = try? SourceFolder(source, for: path) else { return [] }
        let descriptor = openat(folder.descriptor, folder.relative, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard descriptor >= 0 else { return [] }
        defer { close(descriptor) }
        return losses(descriptor)
    }

    /// What the source says about a file or folder, without opening it.
    static func facts(of path: RelativePath, in source: ScanSource, kind: FileKind = .file) throws -> FileFacts {
        let folder = try SourceFolder(source, for: path)
        var info = stat()
        guard fstatat(folder.descriptor, folder.relative, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0 else { throw SourceError(errno, path) }
        guard info.st_mode & S_IFMT == (kind == .folder ? S_IFDIR : S_IFREG) else { throw SourceError.changed(path) }
        return FileFacts(info, kind: kind)
    }

    /// True only if the source can be opened and has nothing at this path.
    static func isMissing(_ path: RelativePath, in source: ScanSource) -> Bool {
        guard let folder = try? SourceFolder(source, for: path) else { return false }
        var info = stat()
        guard fstatat(folder.descriptor, folder.relative, &info, AT_SYMLINK_NOFOLLOW_ANY) != 0 else { return false }
        return errno == ENOENT || errno == ENOTDIR
    }

    /// Reads where a link points without following it.
    static func link(_ path: RelativePath, in source: ScanSource) throws -> (target: [UInt8], facts: FileFacts, losses: Set<MetadataLoss>) {
        let folder = try SourceFolder(source, for: path)
        let descriptor = openat(folder.descriptor, folder.relative, O_RDONLY | O_SYMLINK | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw SourceError(errno, path) }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFLNK else { throw SourceError.changed(path) }
        var target = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let count = freadlink(descriptor, &target, target.count)
        guard count >= 0 else { throw SourceError(errno, path) }
        return (target.prefix(count).map(UInt8.init(bitPattern:)), FileFacts(info, kind: .link), losses(descriptor))
    }
}

private final class SourceFolder: Sendable {
    let descriptor: Int32
    /// The path below the source, without the source's own name.
    let relative: [CChar]

    init(_ source: ScanSource, for path: RelativePath) throws {
        guard path.isInside(source.name), path != source.name else { throw SourceError.missing(path) }
        relative = path.bytes.dropFirst(source.name.bytes.count + 1).map(CChar.init(bitPattern:)) + [0]
        descriptor = open(source.url.path.inSystemForm, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw SourceError(errno, path) }
    }

    deinit { close(descriptor) }
}
