import Foundation
import Synchronization

/// An open folder and the calls that start from it. No path may contain a link.
final class OpenFolder: Sendable {
    let descriptor: Int32
    let isNetwork: Bool
    /// Whether each file has to be flushed on its own, because nothing flushes them all at once.
    var flushesEachFile: Bool { isNetwork || Sandbox.isActive }
    private let canRenameExclusively = Atomic(true)
    private let simulation: Simulation?

    /// Lets tests imitate a server. `answer` is called before each of these requests, and an error code
    /// takes the place of the request.
    struct Simulation: Sendable {
        enum Request: Sendable { case create, uncache, flush, flushVolume, close, open, openFolder, makeFolder, setAttributes, look, rename, renameExclusively }
        let answer: @Sendable (Request, RelativePath) -> Int32?
    }

    /// Takes over the descriptor and closes it at the end.
    init(descriptor: Int32, simulation: Simulation? = nil) throws {
        self.descriptor = descriptor
        self.simulation = simulation
        var info = statfs()
        isNetwork = simulation != nil || fstatfs(descriptor, &info) == 0 && info.f_flags & UInt32(MNT_LOCAL) == 0
    }

    deinit { Darwin.close(descriptor) }

    private func send(_ request: Simulation.Request, _ path: RelativePath, _ call: () -> Int32) -> Int32 {
        if let code = simulation?.answer(request, sent(path)) {
            errno = code
            return -1
        }
        return call()
    }

    // MARK: Names

    /// As soon as anyone lists a folder of an SMB share, macOS finds the names in it only in its own form. A
    /// copy looked up in any other form would seem to be missing. The catalog keeps the original names.
    func sent(_ path: RelativePath) -> RelativePath { isNetwork ? path.inSystemForm : path }

    func cString(_ path: RelativePath) -> [CChar] { sent(path).cString }

    /// Only the last name.
    func cName(_ path: RelativePath) -> [CChar] { sent(path).name.map(CChar.init(bitPattern:)) + [0] }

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
        case (ENAMETOOLONG, let place?): return .nameTooLong(place)
        case (EILSEQ, let place?): return .nameNotAllowed(place)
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
        try status(of: path, for: place).map(FoundItem.init)
    }

    func status(of path: RelativePath, for place: DestinationPlace? = nil) throws -> stat? {
        var info = stat()
        if send(.look, path, { fstatat(descriptor, cString(path), &info, AT_SYMLINK_NOFOLLOW_ANY) }) == 0 { return info }
        let error = error(errno, place)
        switch error {
        case .failed(_, errno: ENOENT), .failed(_, errno: ENOTDIR): return nil
        default: throw error
        }
    }

    /// The spelling on disk of an item that may have been found by another one.
    func nameOnDisk(_ path: RelativePath) -> [UInt8]? {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_NAME)
        var answer = [UInt8](repeating: 0, count: 2048)
        let options = UInt(FSOPT_NOFOLLOW_ANY)
        guard getattrlistat(descriptor, cString(path), &request, &answer, answer.count, options) == 0 else { return nil }
        // Four bytes with the total length, then a reference: offset from itself and length.
        return answer.withUnsafeBytes { bytes in
            let offset = 4 + Int(bytes.loadUnaligned(fromByteOffset: 4, as: Int32.self))
            let length = Int(bytes.loadUnaligned(fromByteOffset: 8, as: UInt32.self))
            guard length > 0, offset >= 12, offset + length <= bytes.count else { return nil }
            return Array(bytes[offset..<offset + length - 1])   // without the final zero
        }
    }

    /// Only the names. A share may list links as regular files, so the kind has to come from `find`.
    func names(in path: RelativePath?) throws -> [String]? {
        let copy = openat(descriptor, path.map(cString) ?? [46, 0], O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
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
        let folder = openFolder(path)
        guard folder >= 0 else { throw error(errno, place) }
        return try OpenFolder(descriptor: folder, simulation: simulation)
    }

    /// Returns a negative number and sets `errno` if it fails.
    func openFolder(_ path: RelativePath) -> Int32 {
        send(.openFolder, path) { openat(descriptor, cString(path), O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC) }
    }

    /// Creates a folder in an existing one. Fails like `openFolder`.
    func makeFolder(_ path: RelativePath, in parent: OpenFolder) -> Int32 {
        send(.makeFolder, path) { mkdirat(parent.descriptor, cName(path), 0o755) }
    }

    func openFile(_ path: RelativePath, for place: DestinationPlace? = nil) throws -> Int32 {
        let file = send(.open, path) { openat(descriptor, cString(path), O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC) }
        guard file >= 0 else { throw error(errno, place) }
        return file
    }

    func readLink(_ path: RelativePath, for place: DestinationPlace? = nil) throws -> [UInt8] {
        let link = openat(descriptor, cString(path), O_RDONLY | O_SYMLINK | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard link >= 0 else { throw error(errno, place) }
        defer { Darwin.close(link) }
        var target = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let count = freadlink(link, &target, target.count)
        guard count >= 0 else { throw error(errno, place) }
        return target.prefix(count).map(UInt8.init(bitPattern:))
    }

    /// Fails with `POSIXError.EEXIST` if the name is taken.
    func createFile(_ path: RelativePath, for place: DestinationPlace? = nil) throws -> Int32 {
        let file = send(.create, path) {
            openat(descriptor, cString(path), O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW_ANY | O_CLOEXEC, 0o644)
        }
        if file < 0 { throw errno == EEXIST ? POSIXError(.EEXIST) : error(errno, place) }
        return file
    }

    /// Makes writes to an open file go straight to the server.
    func uncache(_ file: Int32, at path: RelativePath) { _ = send(.uncache, path) { fcntl(file, F_NOCACHE, 1) } }

    /// Makes the server store what was written to this file.
    func flush(_ file: Int32, at path: RelativePath, for place: DestinationPlace? = nil) throws {
        guard send(.flush, path, { fsync(file) }) == 0 else { throw error(errno, place) }
    }

    /// Returns false if the volume cannot do this, which is the case for SMB shares. The sandbox does not allow it
    /// for any volume.
    func flushVolume(marker: RelativePath) throws -> Bool {
        if Sandbox.isActive { return false }
        let simulated = simulation?.answer(.flushVolume, marker)
        #if DEBUG
        // Flushing the whole disk of a busy Mac dozens of times makes tests slow, and says nothing about a
        // process that was killed.
        if simulated == nil, getenv("GLIDER_NO_FLUSH") != nil {
            var info = stat()
            guard fstat(descriptor, &info) == 0 else { throw DestinationError.connectionLost }
            return true
        }
        #endif
        // Unlike most calls, this one returns the error code and leaves `errno` alone.
        let code = simulated ?? fsync_volume_np(descriptor, Int32(SYNC_VOLUME_FULLSYNC | SYNC_VOLUME_WAIT))
        if code == ENOTSUP { return false }
        guard code == 0 else { throw error(code < 0 ? errno : code) }
        return true
    }

    /// Writes to a file and flushes that, with everything the server flushes along with it.
    func flush(through marker: RelativePath) throws {
        let file = openat(descriptor, cString(marker), O_WRONLY | O_CREAT | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC, 0o644)
        guard file >= 0 else { throw error(errno) }
        // Written first, because a flush without a change may never reach the server.
        let isFlushed = pwrite(file, "\n", 1, 0) == 1 && fcntl(file, F_FULLFSYNC) == 0
        let code = isFlushed ? 0 : errno
        guard Darwin.close(file) == 0, code == 0 else { throw error(code == 0 ? errno : code) }
    }

    /// Network file systems may report a failed write only here.
    func close(_ file: Int32, at path: RelativePath, for place: DestinationPlace) throws {
        guard send(.close, path, { Darwin.close(file) }) == 0 else { throw error(errno, place) }
    }

    /// Sets the dates, and the permissions if there are any, with a single request. Works on a link
    /// itself. Returns false if the volume refuses, but success proves nothing.
    func setAttributes(of path: RelativePath, modifiedNanoseconds: Int64, createdNanoseconds: Int64?, mode: mode_t?) -> Bool {
        if set(path, modifiedNanoseconds, createdNanoseconds, mode) { return true }
        // The other values matter more than the creation date, which some volumes do not have.
        return createdNanoseconds != nil && set(path, modifiedNanoseconds, nil, mode)
    }

    /// Hides or locks an item in Finder. Nothing can be moved or changed once it is locked.
    func setFinderFlags(of path: RelativePath, _ flags: FinderFlags) -> Bool {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_FLAGS)
        var value = flags.system
        return setattrlistat(descriptor, cString(path), &request, &value, 4, UInt32(FSOPT_NOFOLLOW_ANY)) == 0
    }

    private func set(_ path: RelativePath, _ modified: Int64, _ created: Int64?, _ mode: mode_t?) -> Bool {
        func bytes(_ nanoseconds: Int64) -> [UInt8] {
            var (seconds, rest) = nanoseconds.quotientAndRemainder(dividingBy: 1_000_000_000)
            if rest < 0 { (seconds, rest) = (seconds - 1, rest + 1_000_000_000) }   // before 1970
            return withUnsafeBytes(of: timespec(tv_sec: Int(seconds), tv_nsec: Int(rest)), Array.init)
        }
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(ATTR_CMN_MODTIME)
        // In the order of the constants.
        var values = bytes(modified)
        if let created {
            request.commonattr |= attrgroup_t(ATTR_CMN_CRTIME)
            values = bytes(created) + values
        }
        if let mode {
            request.commonattr |= attrgroup_t(ATTR_CMN_ACCESSMASK)
            values += withUnsafeBytes(of: UInt32(mode), Array.init)
        }
        return send(.setAttributes, path) {
            setattrlistat(descriptor, cString(path), &request, &values, values.count, UInt32(FSOPT_NOFOLLOW_ANY))
        } == 0
    }

    // MARK: Small files

    func read(_ path: RelativePath) throws -> Data? {
        let file = openat(descriptor, cString(path), O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        if file < 0, errno == ENOENT { return nil }
        guard file >= 0 else { throw error(errno) }
        defer { Darwin.close(file) }
        var data = [UInt8](repeating: 0, count: 65_536)
        let count = Darwin.read(file, &data, data.count)
        guard count >= 0 else { throw error(errno) }
        return Data(data.prefix(count))
    }

    /// Unlike `read`, for files of any size.
    func readAll(_ path: RelativePath) throws -> Data? {
        let file = openat(descriptor, cString(path), O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        if file < 0, errno == ENOENT { return nil }
        guard file >= 0 else { throw error(errno) }
        defer { Darwin.close(file) }
        var data = Data(), block = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            let count = Darwin.read(file, &block, block.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { throw error(errno) }
            if count == 0 { return data }
            data.append(contentsOf: block.prefix(count))
        }
    }

    /// Creates a small file and flushes it.
    func write(_ data: Data, to path: RelativePath) throws {
        let file = try createFile(path)
        let isWritten = data.withUnsafeBytes { Darwin.write(file, $0.baseAddress, $0.count) } == data.count
        let code = isWritten && fcntl(file, F_FULLFSYNC) == 0 ? 0 : errno
        guard Darwin.close(file) == 0, code == 0 else {
            try? remove(path)
            throw error(code == 0 ? errno : code)
        }
    }

    /// Does nothing if the item is gone already.
    func remove(_ path: RelativePath, isFolder: Bool = false, for place: DestinationPlace? = nil) throws {
        let options = AT_SYMLINK_NOFOLLOW_ANY | (isFolder ? AT_REMOVEDIR : 0)
        guard unlinkat(descriptor, cString(path), options) != 0 else { return }
        let error = error(errno, place)
        if case .failed(_, errno: ENOENT) = error { return }
        throw error
    }

    // MARK: Renaming

    /// Fails with `POSIXError.EEXIST` if the name is taken, also by another spelling of it.
    func renameToFreeName(_ from: RelativePath, _ to: RelativePath, for place: DestinationPlace? = nil) throws {
        if canRenameExclusively.load(ordering: .relaxed) {
            do { return try rename(from, to, .renameExclusively, for: place) } catch DestinationError.failed(_, errno: ENOTSUP) {
                // The answer holds for the whole volume.
                canRenameExclusively.store(false, ordering: .relaxed)
            }
        }
        // FAT, exFAT and SMB shares cannot do this in one step. One race remains: a file that appears
        // between these two calls is overwritten. The writer record keeps other Macs with Glider away,
        // but not other programs that use the same share.
        guard try find(to, for: place) == nil else { throw POSIXError(.EEXIST) }
        try renameOver(from, to, for: place)
    }

    func renameOver(_ from: RelativePath, _ to: RelativePath, for place: DestinationPlace? = nil) throws {
        try rename(from, to, .rename, for: place)
    }

    private func rename(
        _ from: RelativePath, _ to: RelativePath, _ request: Simulation.Request, for place: DestinationPlace?
    ) throws {
        let options = UInt32(RENAME_NOFOLLOW_ANY | (request == .renameExclusively ? RENAME_EXCL : 0))
        if send(request, to, { renameatx_np(descriptor, cString(from), descriptor, cString(to), options) }) == 0 { return }
        throw errno == EEXIST ? POSIXError(.EEXIST) : error(errno, place)
    }
}

extension FoundItem {
    init(_ info: stat) {
        let kind: FileKind? = switch info.st_mode & S_IFMT {
        case S_IFREG: .file
        case S_IFDIR: .folder
        case S_IFLNK: .link
        default: nil
        }
        let facts = FileFacts(info, kind: kind ?? .file)
        self.init(kind: kind, copy: .init(size: facts.size, modifiedNanoseconds: facts.modifiedNanoseconds))
    }
}

extension RelativePath {
    var cString: [CChar] { bytes.map(CChar.init(bitPattern:)) + [0] }

    /// The path itself, then its parent and so on.
    var andParents: [RelativePath] { Array(sequence(first: self, next: \.parent)) }
}
