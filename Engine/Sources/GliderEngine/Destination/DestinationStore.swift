import Foundation
import Synchronization

/// Where a preset keeps its backup set.
public struct DestinationAddress: Hashable, Sendable {
    /// Chosen by the user. Has to exist, Glider never creates it.
    public var folder: URL
    /// The preset's own folder below it, for example `Glider Backups/Projects`.
    public var subfolder: RelativePath
    /// The volume the user saw when choosing the folder.
    public var volume: VolumeIdentity

    public init(folder: URL, subfolder: RelativePath, volume: VolumeIdentity) {
        self.folder = folder
        self.subfolder = subfolder
        self.volume = volume
    }
}

/// The contents of `.glider/backup-set.json`.
public struct BackupSet: Codable, Hashable, Sendable {
    public static let currentFormat = 1
    public let format: Int
    public let id: UUID
}

/// The files of one backup set.
///
/// All calls block and belong on an `IOThreadPool`. They may run in parallel as long as no two work on
/// the same path. Errors are a `SourceError`, a `DestinationError` or whatever a checkpoint throws.
///
/// The set's folder stays open, and every call starts from it instead of from a path. If the volume
/// goes away, calls fail with `connectionLost` and cannot reach a local folder of the same name. The
/// caller then opens a new store, which checks volume and identifier again. An open store keeps the
/// volume from being ejected normally.
///
/// The system resolves each path in one call that refuses links in every component, so nobody can slip
/// in a link between a check and its use. Two races remain. Someone may edit a file between the check
/// of size and time and the rename that replaces it. And a server may resolve links on its own side,
/// which a client cannot see.
public final class DestinationStore: Sendable {
    public let backupSet: BackupSet
    public let isCaseSensitive: Bool
    /// True if a listing returns names byte for byte as they were created.
    ///
    /// If not, Glider sends all names in composed form: a file created that way is found by both forms on
    /// an SMB share, one created in decomposed form is not. The original bytes stay in the catalog, and
    /// places and moves always use them, so a restored file gets its own name back.
    public let keepsNames: Bool
    let root: OpenFolder
    let state = Mutex(State())

    struct State {
        /// Folders that need no request before a file goes into them. If one vanishes, the rename
        /// fails, and `inFolder` starts over.
        var folders: Set<RelativePath> = []
        var claim: WriterRecord?
        var losesPermissions = false
    }

    private init(_ backupSet: BackupSet, in root: OpenFolder) throws {
        self.backupSet = backupSet
        self.root = root
        // Finds the identity file only if case does not matter. Some servers misreport this.
        isCaseSensitive = try root.find(RelativePath(".glider/BACKUP-SET.JSON")) == nil
        keepsNames = try root.names(in: RelativePath(".glider"))?.contains { $0.utf8.elementsEqual(Self.nameProbe.name) } ?? false
    }

    /// True as soon as one file came back with other permissions than were set. That is the nature of the
    /// volume and not of this file, so they are not even sent from then on.
    public var losesPermissions: Bool { state.withLock { $0.losesPermissions } }

    // MARK: Opening

    /// Creates a backup set in a folder that is empty or does not exist yet.
    public static func create(
        at address: DestinationAddress, avoiding sources: [URL], id: UUID = UUID()
    ) throws -> DestinationStore {
        try create(at: address, avoiding: sources, id: id, simulation: nil)
    }

    static func create(
        at address: DestinationAddress, avoiding sources: [URL], id: UUID = UUID(), simulation: OpenFolder.Simulation?
    ) throws -> DestinationStore {
        let base = try openBase(address, avoiding: sources, simulation)
        try refuseOuterSet(address)
        for component in address.subfolder.andParents.reversed() {
            guard mkdirat(base.descriptor, component.cString, 0o755) == 0 || errno == EEXIST else {
                throw base.error(errno)
            }
            // Opened before the next step, because mkdirat would follow a link on the way.
            _ = try base.folder(component)
        }
        let root = try base.folder(address.subfolder)
        if let existing = try readIdentity(root) { throw DestinationError.alreadyABackupSet(existing.id) }
        guard try isLeftover(root) else { throw DestinationError.notOwned }

        for name in layout {
            guard mkdirat(root.descriptor, name, 0o755) == 0 || errno == EEXIST else { throw root.error(errno) }
        }
        do { close(try root.createFile(nameProbe)) } catch POSIXError.EEXIST {}
        // The identity comes last and at once, so a set without it was never finished.
        let backupSet = BackupSet(format: BackupSet.currentFormat, id: id)
        let draft = try RelativePath(identity.description + ".new")
        do {
            try root.remove(draft)
            try root.write(JSONEncoder().encode(backupSet), to: draft)
            try root.renameToFreeName(draft, identity)
        } catch POSIXError.EEXIST {
            // Another Mac creates a set here at the same moment.
            throw try readIdentity(root).map { DestinationError.alreadyABackupSet($0.id) } ?? DestinationError.notOwned
        }
        do {
            let store = try DestinationStore(backupSet, in: root)
            try store.flush()
            return store
        } catch {
            // Nobody knows this set yet, and with its identity it would block the next attempt.
            try? root.remove(identity)
            throw error
        }
    }

    public static func open(
        at address: DestinationAddress, expecting id: UUID, avoiding sources: [URL]
    ) throws -> DestinationStore {
        let base = try openBase(address, avoiding: sources)
        guard let root = try openSet(address, in: base), let found = try readIdentity(root) else {
            throw DestinationError.noBackupSet
        }
        guard found.id == id else { throw DestinationError.otherBackupSet(found.id) }
        for name in layout where try root.find(RelativePath(name))?.kind != .folder {
            throw DestinationError.damaged(name)
        }
        return try DestinationStore(found, in: root)
    }

    /// The backup set at an address, for example to connect a preset to it again.
    public static func find(at address: DestinationAddress, avoiding sources: [URL] = []) throws -> BackupSet? {
        guard let root = try openSet(address, in: openBase(address, avoiding: sources)) else { return nil }
        return try readIdentity(root)
    }

    /// True if nothing was ever written into this set.
    func isUntouched() throws -> Bool { try Self.isLeftover(root, withIdentity: true) }

    private static let layout = [".glider", ".glider/staging", "Current", "Versions", "Deleted"]
    private static let identity = try! RelativePath(".glider/backup-set.json")
    /// An empty file whose name has two Unicode forms. The listing shows what became of it.
    private static let nameProbe = try! RelativePath(".glider/name-\u{E9}")

    private static let flushMarker = try! RelativePath(".glider/flush")

    private static func openBase(
        _ address: DestinationAddress, avoiding sources: [URL], _ simulation: OpenFolder.Simulation? = nil
    ) throws -> OpenFolder {
        let descriptor = Darwin.open(address.folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { throw DestinationError.opening(errno) }
        let base = try OpenFolder(descriptor: descriptor, simulation: simulation)
        // Asked of the open folder, so a volume that disappears now cannot change the answer.
        let volume = try VolumeIdentity(descriptor: descriptor)
        guard volume == address.volume else { throw DestinationError.wrongVolume(found: volume) }
        for source in sources where overlaps(address, source) { throw DestinationError.overlapsSource(source) }
        return base
    }

    private static func openSet(_ address: DestinationAddress, in base: OpenFolder) throws -> OpenFolder? {
        guard try base.find(address.subfolder) != nil else { return nil }
        return try base.folder(address.subfolder)
    }

    private static func readIdentity(_ root: OpenFolder) throws -> BackupSet? {
        struct Format: Decodable { var format: Int }
        guard let data = try root.read(identity) else { return nil }
        // Read on its own first, because a newer format may look different otherwise.
        if let found = try? JSONDecoder().decode(Format.self, from: data), found.format > BackupSet.currentFormat {
            throw DestinationError.newerFormat(found.format)
        }
        guard let set = try? JSONDecoder().decode(BackupSet.self, from: data) else {
            throw DestinationError.damaged(identity.description)
        }
        return set
    }

    /// True for an empty folder and for what an interrupted `create` leaves behind.
    private static func isLeftover(_ root: OpenFolder, withIdentity: Bool = false) throws -> Bool {
        var expected = [
            "": ["Current", "Versions", "Deleted", ".glider"], "Current": [], "Versions": [], "Deleted": [],
            ".glider": ["staging", "backup-set.json.new", "flush", String(decoding: nameProbe.name, as: UTF8.self)], ".glider/staging": [],
        ]
        if withIdentity { expected[".glider"]!.append("backup-set.json") }
        for (folder, names) in expected {
            let found = try root.names(in: folder.isEmpty ? nil : RelativePath(folder)) ?? []
            // Finder writes this file as soon as someone opens the folder.
            guard found.allSatisfy({ names.contains($0) || $0 == ".DS_Store" }) else { return false }
        }
        return true
    }

    // MARK: Overlaps

    /// Compares files as well as names, because one folder can have several paths on macOS, and
    /// names as well as files, because a source may be missing at the moment.
    private static func overlaps(_ address: DestinationAddress, _ source: URL) -> Bool {
        let set = resolved(address.folder).appending(path: address.subfolder.description)
        let source = resolved(source)
        let pair = [set, source].map { ScanSource(name: address.subfolder, url: $0) }
        guard SourceOverlap.find(in: pair).isEmpty else { return true }
        func contains(_ outer: URL, _ inner: URL) -> Bool {
            guard let id = fileID(outer) else { return false }
            return sequence(first: inner) { $0.path == "/" ? nil : $0.deletingLastPathComponent() }.contains { fileID($0) == id }
        }
        return contains(source, set) || contains(set, source)
    }

    /// Resolves links in the part of the path that exists.
    private static func resolved(_ url: URL) -> URL {
        if let path = realpath(url.path, nil) {
            defer { free(path) }
            return URL(filePath: String(cString: path))
        }
        guard url.path != "/", !url.path.isEmpty else { return url }
        return resolved(url.deletingLastPathComponent()).appending(path: url.lastPathComponent)
    }

    private static func fileID(_ url: URL) -> [UInt64]? {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        return [UInt64(bitPattern: Int64(info.st_dev)), info.st_ino]
    }

    private static func refuseOuterSet(_ address: DestinationAddress) throws {
        var folder = resolved(address.folder).appending(path: address.subfolder.description)
        while folder.path != "/" {
            folder.deleteLastPathComponent()
            if access(folder.appending(path: identity.description).path, F_OK) == 0 {
                throw DestinationError.insideAnotherBackupSet
            }
        }
    }

    // MARK: Volume

    /// What this user may still write. Space that macOS could free by itself is not counted.
    public func freeSpace() throws -> Int64 {
        var info = statfs()
        guard fstatfs(root.descriptor, &info) == 0 else { throw root.error(errno) }
        return Int64(clamping: info.f_bavail) * Int64(info.f_bsize)
    }

    /// Makes everything written so far survive a power failure.
    ///
    /// Staged files and moves are not flushed one by one. Without this call, they survive a crash of
    /// Glider, because the system already has them. After a crash of the Mac or the server, or a power
    /// failure, the latest files may be missing, empty or incomplete, and moves may be undone, in any
    /// order. So neither the journal nor the catalog may call a step finished, and no iCloud copy may
    /// be released, before this has returned.
    ///
    /// SMB shares refuse to flush a whole volume. There, the contents of each staged file are flushed on
    /// their own, and this only flushes a marker file. Whether the server secures moves along with it is
    /// not proven, so on a share this is not enough to release an iCloud copy.
    public func flush() throws {
        if try !root.flushVolume(marker: Self.flushMarker) { try root.flush(through: Self.flushMarker) }
    }

    /// True if the volume can flush everything at once, moves included. Every local file system of macOS can.
    func canFlushMoves() throws -> Bool { try root.flushVolume(marker: Self.flushMarker) }

    /// Paths that this volume cannot tell apart. Only the first of each group could be stored.
    ///
    /// Always treats the Unicode forms of a name as equal, which holds for every macOS file system.
    public func collisions(among paths: [RelativePath]) -> [[RelativePath]] {
        let groups = Dictionary(grouping: paths) { path in
            isCaseSensitive ? path.description.precomposedStringWithCanonicalMapping : looseSpelling(path.description)
        }
        return groups.values.filter { $0.count > 1 }.map { $0.sorted() }.sorted { $0[0] < $1[0] }
    }
}
