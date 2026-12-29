import CryptoKit
import Foundation

/// Enough of a run to recognize it without the catalog that has it.
struct RunMark: Codable, Hashable, Sendable {
    let number: Catalog.Run.ID
    let uuid: UUID
    let folderName: String
    /// Milliseconds since 1970.
    let startedAt: Int64
    let strategy: Strategy

    init(_ run: Catalog.Run) {
        number = run.id
        uuid = run.uuid
        folderName = run.folderName
        startedAt = run.startedAt.milliseconds
        strategy = run.strategy
    }
}

/// The contents of `.glider/catalog/current.json`: which copies of the catalog are valid.
struct CatalogPointer: Codable, Hashable, Sendable {
    struct Generation: Codable, Hashable, Sendable {
        /// New for every copy, because a cleanup changes the catalog without a new run.
        let id: UUID
        /// The name in `.glider/catalog`.
        let file: String
        let size: Int64
        let sha256: String
        /// The newest run in this copy.
        let run: RunMark
    }

    static let currentFormat = 1
    var format = currentFormat
    let backupSet: UUID
    /// The newest one comes first.
    var generations: [Generation]
}

extension DestinationStore {
    static let catalogFolder = try! RelativePath(".glider/catalog")
    private static let pointer = try! RelativePath(".glider/catalog/current.json")

    func catalogPath(_ name: String) throws -> RelativePath { try Self.catalogFolder.appending(Array(name.utf8)) }

    /// Returns nothing if no catalog was exported yet. Fails with `damaged` if the file makes no sense.
    func catalogPointer() throws -> CatalogPointer? {
        struct Format: Decodable { var format: Int }
        guard let data = try root.read(Self.pointer) else { return nil }
        if let found = try? JSONDecoder().decode(Format.self, from: data), found.format > CatalogPointer.currentFormat {
            throw DestinationError.newerFormat(found.format)
        }
        guard let pointer = try? JSONDecoder().decode(CatalogPointer.self, from: data), pointer.backupSet == backupSet.id else {
            throw DestinationError.damaged(Self.pointer.description)
        }
        return pointer
    }

    /// A damaged pointer counts as none. The next export replaces it.
    func readableCatalogPointer() throws -> CatalogPointer? {
        do { return try catalogPointer() } catch DestinationError.damaged { return nil }
    }

    /// Takes effect at once: whoever reads the file finds the old or the new pointer.
    func setCatalogPointer(_ pointer: CatalogPointer) throws {
        try requireClaim()
        let draft = try RelativePath(Self.pointer.description + ".new")
        try root.remove(draft)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        do { try root.write(encoder.encode(pointer), to: draft) } catch is POSIXError {
            throw DestinationError.damaged(draft.description)
        }
        try root.renameOver(draft, Self.pointer)
        try flush()
    }

    /// The names of all copies of the catalog, also of those the pointer does not name.
    func catalogFiles() throws -> [String] {
        try (root.names(in: Self.catalogFolder) ?? []).filter { $0.hasSuffix(".sqlite") }
    }

    func removeCatalog(_ name: String) throws {
        try requireClaim()
        try root.remove(catalogPath(name))
    }

    /// Stores a copy of the catalog and reads it back. Returns its checksum.
    func uploadCatalog(_ file: URL, as name: String, checkpoint: () throws -> Void) throws -> (size: Int64, sha256: [UInt8]) {
        try requireClaim()
        guard mkdirat(root.descriptor, root.cString(Self.catalogFolder), 0o755) == 0 || errno == EEXIST else { throw root.error(errno) }
        let path = try catalogPath(name), local = try LocalFile(file)
        // Left from an attempt that was interrupted.
        try root.remove(path)
        let copy: Int32
        do { copy = try root.createFile(path) } catch is POSIXError { throw DestinationError.damaged(path.description) }
        var isOpen = true
        defer { if isOpen { close(copy) } }
        if root.isNetwork { root.uncache(copy, at: path) }
        var size: Int64 = 0
        let throttle = throttle
        let sha256 = try Checksum.sha256(checkpoint: checkpoint) { buffer in
            let count = try local.read(into: buffer)
            var written = 0
            while written < count {
                let result = write(copy, buffer.baseAddress! + written, count - written)
                if result >= 0 { written += result } else if errno != EINTR { throw root.error(errno) }
            }
            size += Int64(count)
            try throttle?.pass(count, checkpoint: checkpoint)
            return count
        }
        try root.flush(copy, at: path)
        isOpen = false
        guard close(copy) == 0 else { throw root.error(errno) }
        guard try readCatalog(name, checkpoint: checkpoint, into: { _ in }) == sha256 else {
            throw DestinationError.damaged(path.description)
        }
        return (size, sha256)
    }

    /// Reads a copy of the catalog from the server and not from this Mac's memory. Returns its checksum.
    func readCatalog(
        _ name: String, checkpoint: () throws -> Void, into use: (UnsafeRawBufferPointer) throws -> Void
    ) throws -> [UInt8] {
        let file = try root.openFile(catalogPath(name))
        defer { close(file) }
        _ = fcntl(file, F_NOCACHE, 1)
        let throttle = throttle
        return try Checksum.sha256(checkpoint: checkpoint) { buffer in
            while true {
                let count = Darwin.read(file, buffer.baseAddress, buffer.count)
                if count < 0, errno == EINTR { continue }
                guard count >= 0 else { throw root.error(errno) }
                try use(UnsafeRawBufferPointer(rebasing: buffer[..<count]))
                try throttle?.pass(count, checkpoint: checkpoint)
                return count
            }
        }
    }
}

/// A file on this Mac that is open for reading.
struct LocalFile: ~Copyable {
    let descriptor: Int32

    init(_ url: URL) throws {
        descriptor = open(url.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    }

    deinit { close(descriptor) }

    func read(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
        while true {
            let count = Darwin.read(descriptor, buffer.baseAddress, buffer.count)
            if count >= 0 { return count }
            if errno != EINTR { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        }
    }
}

extension [UInt8] {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}
