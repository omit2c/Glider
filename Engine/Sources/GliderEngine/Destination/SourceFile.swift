import CryptoKit
import Foundation
import Synchronization

/// Tells whether a call is waiting for the source right now. If it never returns, the source is to blame
/// and not the destination.
final class SourceWatch: Sendable {
    private let state = Atomic(false)
    var isWaiting: Bool { state.load(ordering: .relaxed) }

    func waiting<Value>(_ work: () throws -> Value) rethrows -> Value {
        state.store(true, ordering: .relaxed)
        defer { state.store(false, ordering: .relaxed) }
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
    private let folder: SourceFolder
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
        guard !facts.isOffloaded else {
            close(descriptor)
            throw SourceError.offloaded(path)
        }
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
        var open = stat(), atPath = stat()
        guard bytesRead == facts.size, fstat(descriptor, &open) == 0, FileFacts(open, kind: .file).isUnchanged(since: facts),
              fstatat(folder.descriptor, folder.relative, &atPath, AT_SYMLINK_NOFOLLOW_ANY) == 0,
              atPath.st_dev == open.st_dev, FileFacts(atPath, kind: .file).isUnchanged(since: facts)
        else { throw SourceError.changed(path) }
    }

    /// The extended attributes that belong to the file itself, without those macOS manages.
    var attributeNames: [String]? {
        let length = flistxattr(descriptor, nil, 0, 0)
        if length == 0 { return [] }
        var list = [CChar](repeating: 0, count: max(length, 0))
        guard length > 0, flistxattr(descriptor, &list, list.count, 0) == length else { return nil }
        return list.split(separator: 0).map { String(decoding: $0.map(UInt8.init(bitPattern:)), as: UTF8.self) }
            .filter { !DestinationStore.isManagedBySystem($0) }
    }

    /// Returns nothing if the value cannot be read. Only an unusually large resource fork gets near the limit.
    func attribute(_ name: String) -> [UInt8]? {
        let size = fgetxattr(descriptor, name, nil, 0, 0, 0)
        guard size >= 0, size <= 64 << 20 else { return nil }
        var value = [UInt8](repeating: 0, count: size)
        return fgetxattr(descriptor, name, &value, size, 0, 0) == size ? value : nil
    }

    /// Changes with every name and value, because new Finder tags change neither the size nor the time of
    /// a file. Empty if there are no attributes.
    func attributesChecksum() -> [UInt8]? {
        guard let names = attributeNames, !names.isEmpty else { return nil }
        var hash = SHA256()
        for name in names.sorted() {
            hash.update(data: SHA256.hash(data: Data(name.utf8)).withUnsafeBytes { Data($0) })
            hash.update(data: SHA256.hash(data: attribute(name) ?? []).withUnsafeBytes { Data($0) })
        }
        return Array(hash.finalize())
    }

    /// What the source says about a file, without opening it.
    static func facts(of path: RelativePath, in source: ScanSource) throws -> FileFacts {
        let folder = try SourceFolder(source, for: path)
        var info = stat()
        guard fstatat(folder.descriptor, folder.relative, &info, AT_SYMLINK_NOFOLLOW_ANY) == 0 else { throw SourceError(errno, path) }
        guard info.st_mode & S_IFMT == S_IFREG else { throw SourceError.changed(path) }
        return FileFacts(info, kind: .file)
    }

    /// True only if the source can be opened and has nothing at this path.
    static func isMissing(_ path: RelativePath, in source: ScanSource) -> Bool {
        guard let folder = try? SourceFolder(source, for: path) else { return false }
        var info = stat()
        guard fstatat(folder.descriptor, folder.relative, &info, AT_SYMLINK_NOFOLLOW_ANY) != 0 else { return false }
        return errno == ENOENT || errno == ENOTDIR
    }

    /// Reads where a link points without following it.
    static func link(_ path: RelativePath, in source: ScanSource) throws -> (target: [UInt8], facts: FileFacts) {
        let folder = try SourceFolder(source, for: path)
        let descriptor = openat(folder.descriptor, folder.relative, O_RDONLY | O_SYMLINK | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw SourceError(errno, path) }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFLNK else { throw SourceError.changed(path) }
        var target = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let count = freadlink(descriptor, &target, target.count)
        guard count >= 0 else { throw SourceError(errno, path) }
        return (target.prefix(count).map(UInt8.init(bitPattern:)), FileFacts(info, kind: .link))
    }
}

private final class SourceFolder: Sendable {
    let descriptor: Int32
    /// The path below the source, without the source's own name.
    let relative: [CChar]

    init(_ source: ScanSource, for path: RelativePath) throws {
        guard path.isInside(source.name), path != source.name else { throw SourceError.missing(path) }
        relative = path.bytes.dropFirst(source.name.bytes.count + 1).map(CChar.init(bitPattern:)) + [0]
        descriptor = open(source.url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw SourceError(errno, path) }
    }

    deinit { close(descriptor) }
}
