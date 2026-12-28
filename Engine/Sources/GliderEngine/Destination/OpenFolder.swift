import Foundation

/// An open folder and the calls that start from it. No path may contain a link.
final class OpenFolder: Sendable {
    let descriptor: Int32
    private let isNetwork: Bool

    /// Takes over the descriptor and closes it at the end.
    init(descriptor: Int32) throws {
        self.descriptor = descriptor
        var info = statfs()
        isNetwork = fstatfs(descriptor, &info) == 0 && info.f_flags & UInt32(MNT_LOCAL) == 0
    }

    deinit { close(descriptor) }

    // MARK: Errors

    /// Once the volume is gone, macOS answers with misleading codes such as "not a directory". So the
    /// open folder is asked first whether it is still there.
    func error(_ code: Int32, _ place: DestinationPlace? = nil) -> DestinationError {
        var info = stat()
        if fstat(descriptor, &info) != 0 || Self.lostCodes.contains(code) || (isNetwork && code == EIO) {
            return .connectionLost
        }
        switch (code, place) {
        case (ENOSPC, _), (EDQUOT, _): return .full
        case (ELOOP, let place?): return .linkInPath(place)
        case (ENAMETOOLONG, let place?), (EILSEQ, let place?): return .nameNotAllowed(place)
        default: return .failed(place, errno: code)
        }
    }

    private static let lostCodes: Set<Int32> = [
        ENXIO, ENODEV, ENOTCONN, ETIMEDOUT, EHOSTDOWN, EHOSTUNREACH, ENETDOWN, ENETUNREACH, ENETRESET, ECONNRESET,
        ECONNABORTED, ECONNREFUSED, EPIPE, ESTALE,
    ]

    // MARK: Looking

    /// Returns nothing if there is no such item. A lost volume is an error, never a missing item.
    func find(_ path: RelativePath, for place: DestinationPlace? = nil) throws -> FoundItem? {
        var info = stat()
        if fstatat(descriptor, path.cString, &info, AT_SYMLINK_NOFOLLOW_ANY) != 0 {
            let error = error(errno, place)
            switch error {
            case .failed(_, errno: ENOENT), .failed(_, errno: ENOTDIR): return nil
            default: throw error
            }
        }
        let kind: FileKind? = switch info.st_mode & S_IFMT {
        case S_IFREG: .file
        case S_IFDIR: .folder
        case S_IFLNK: .link
        default: nil
        }
        let facts = FileFacts(info, kind: kind ?? .file)
        return FoundItem(kind: kind, copy: .init(size: facts.size, modifiedNanoseconds: facts.modifiedNanoseconds))
    }

    /// The spelling on disk of an item that may have been found by another one.
    func nameOnDisk(_ path: RelativePath) -> [UInt8]? {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_NAME)
        var answer = [UInt8](repeating: 0, count: 2048)
        let options = UInt(FSOPT_NOFOLLOW_ANY)
        guard getattrlistat(descriptor, path.cString, &request, &answer, answer.count, options) == 0 else { return nil }
        // Four bytes with the total length, then a reference: offset from itself and length.
        return answer.withUnsafeBytes { bytes in
            let offset = 4 + Int(bytes.loadUnaligned(fromByteOffset: 4, as: Int32.self))
            let length = Int(bytes.loadUnaligned(fromByteOffset: 8, as: UInt32.self))
            guard length > 0, offset >= 12, offset + length <= bytes.count else { return nil }
            return Array(bytes[offset..<offset + length - 1])   // without the final zero
        }
    }

    func names(in path: RelativePath?) throws -> [String]? {
        let copy = openat(descriptor, path?.cString ?? [46, 0], O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        if copy < 0, errno == ENOENT { return nil }
        guard copy >= 0, let listing = fdopendir(copy) else { throw error(errno) }
        defer { closedir(listing) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(listing) else {
                if errno != 0 { throw error(errno) }
                return names.filter { $0 != "." && $0 != ".." }
            }
            names.append(withUnsafeBytes(of: entry.pointee.d_name) {
                String(decoding: $0.prefix(Int(entry.pointee.d_namlen)), as: UTF8.self)
            })
        }
    }

    // MARK: Opening

    func folder(_ path: RelativePath, for place: DestinationPlace? = nil) throws -> OpenFolder {
        let folder = openat(descriptor, path.cString, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard folder >= 0 else { throw error(errno, place) }
        return try OpenFolder(descriptor: folder)
    }

    func openFile(_ path: RelativePath, for place: DestinationPlace? = nil) throws -> Int32 {
        let file = openat(descriptor, path.cString, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { throw error(errno, place) }
        return file
    }

    func readLink(_ path: RelativePath, for place: DestinationPlace? = nil) throws -> [UInt8] {
        let link = openat(descriptor, path.cString, O_RDONLY | O_SYMLINK | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard link >= 0 else { throw error(errno, place) }
        defer { close(link) }
        var target = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let count = freadlink(link, &target, target.count)
        guard count >= 0 else { throw error(errno, place) }
        return target.prefix(count).map(UInt8.init(bitPattern:))
    }

    /// Fails with `POSIXError.EEXIST` if the name is taken.
    func createFile(_ path: RelativePath, for place: DestinationPlace? = nil) throws -> Int32 {
        let file = openat(descriptor, path.cString, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW_ANY | O_CLOEXEC, 0o644)
        if file < 0 { throw errno == EEXIST ? POSIXError(.EEXIST) : error(errno, place) }
        return file
    }

    // MARK: Small files

    func read(_ path: RelativePath) throws -> Data? {
        let file = openat(descriptor, path.cString, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        if file < 0, errno == ENOENT { return nil }
        guard file >= 0 else { throw error(errno) }
        defer { close(file) }
        var data = [UInt8](repeating: 0, count: 65_536)
        let count = Darwin.read(file, &data, data.count)
        guard count >= 0 else { throw error(errno) }
        return Data(data.prefix(count))
    }

    /// Creates a small file and flushes it.
    func write(_ data: Data, to path: RelativePath) throws {
        let file = try createFile(path)
        let isWritten = data.withUnsafeBytes { Darwin.write(file, $0.baseAddress, $0.count) } == data.count
        let code = isWritten && fcntl(file, F_FULLFSYNC) == 0 ? 0 : errno
        guard close(file) == 0, code == 0 else {
            try? remove(path)
            throw error(code == 0 ? errno : code)
        }
    }

    /// Does nothing if the item is gone already.
    func remove(_ path: RelativePath, isFolder: Bool = false, for place: DestinationPlace? = nil) throws {
        let options = AT_SYMLINK_NOFOLLOW_ANY | (isFolder ? AT_REMOVEDIR : 0)
        guard unlinkat(descriptor, path.cString, options) != 0 else { return }
        let error = error(errno, place)
        if case .failed(_, errno: ENOENT) = error { return }
        throw error
    }

    // MARK: Renaming

    /// Fails with `POSIXError.EEXIST` if the name is taken, also by another spelling of it.
    func renameToFreeName(_ from: RelativePath, _ to: RelativePath, for place: DestinationPlace? = nil) throws {
        if try rename(from, to, RENAME_EXCL, for: place) { return }
        // FAT and exFAT cannot do this in one step. The name could be taken between these two calls,
        // but such a drive is only ever connected to one Mac.
        guard try find(to, for: place) == nil else { throw POSIXError(.EEXIST) }
        _ = try rename(from, to, 0, for: place)
    }

    func renameOver(_ from: RelativePath, _ to: RelativePath, for place: DestinationPlace? = nil) throws {
        _ = try rename(from, to, 0, for: place)
    }

    /// Returns false if the file system does not know the option.
    private func rename(_ from: RelativePath, _ to: RelativePath, _ option: Int32, for place: DestinationPlace?) throws -> Bool {
        if renameatx_np(descriptor, from.cString, descriptor, to.cString, UInt32(option | RENAME_NOFOLLOW_ANY)) == 0 { return true }
        switch errno {
        case ENOTSUP where option != 0, EINVAL where option != 0: return false
        case EEXIST: throw POSIXError(.EEXIST)
        case let code: throw error(code, place)
        }
    }
}

extension RelativePath {
    var cString: [CChar] { bytes.map(CChar.init(bitPattern:)) + [0] }

    /// The path itself, then its parent and so on.
    var andParents: [RelativePath] { Array(sequence(first: self, next: \.parent)) }
}
