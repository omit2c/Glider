/// What a backup takes up at the destination, as its catalog knows it. A drive may round up small files.
public struct StorageUse: Sendable {
    public struct Totals: Hashable, Sendable {
        /// What belongs to the newest state.
        public var current = ChangePlan.Total()
        /// Versions that were replaced or deleted since.
        public var earlier = ChangePlan.Total()

        public var bytes: Int64 { current.bytes + earlier.bytes }
    }

    public struct Folder: Sendable, Identifiable {
        /// Starts with the name of the source.
        public var path: RelativePath
        /// With everything below it.
        public var totals = Totals()
        /// Largest first. Empty for a folder without folders.
        public var folders: [Folder]?

        public var id: RelativePath { path }
    }

    /// One path with all its versions.
    public struct File: Sendable, Identifiable {
        public var path: RelativePath
        public var bytes: Int64
        public var versions: Int
        /// The newest state does not contain it any more.
        public var isDeleted: Bool

        public var id: RelativePath { path }
    }

    public var totals = Totals()
    /// The sources, largest first.
    public var folders: [Folder] = []
    /// Only the largest ones.
    public var files: [File] = []
}

extension Catalog {
    private static let copy = "kind = 0 AND area <> 3", copySize = "ifnull(dest_size, size)"

    public func storageTotals() throws -> StorageUse.Totals {
        var totals = try database.query("""
            SELECT \(Self.totalColumns) FROM entry WHERE \(Self.copy)
            """) { StorageUse.Totals($0, at: 0) }[0]
        for copy in try albumCopies() { totals += StorageUse.Totals(copy) }
        return totals
    }

    private static let totalColumns = """
        ifnull(sum(end_run IS NULL), 0), ifnull(sum(CASE WHEN end_run IS NULL THEN \(copySize) ELSE 0 END), 0), \
        ifnull(sum(end_run IS NOT NULL), 0), ifnull(sum(CASE WHEN end_run IS NOT NULL THEN \(copySize) ELSE 0 END), 0)
        """

    /// Goes through the whole catalog, which takes a moment for a large backup.
    public func storageUse(files limit: Int = 200) throws -> StorageUse {
        let names = try sources().reduce(into: [Source.ID: RelativePath]()) { $0[$1.id] = try? RelativePath($1.folderName) }
        var use = StorageUse()
        let rows = try database.query("""
            SELECT source_id, parent, \(Self.totalColumns) FROM entry WHERE \(Self.copy) GROUP BY source_id, parent
            """) { (source: $0.int(0), parent: $0.blob(1), totals: StorageUse.Totals($0, at: 2)) }
        var totals: [RelativePath: StorageUse.Totals] = [:], inside: [RelativePath: [RelativePath]] = [:]
        func add(_ new: StorageUse.Totals, to folder: RelativePath) {
            use.totals += new
            // Adds up along the way to the source, so that every folder includes what is below it.
            var path = folder
            while true {
                if totals[path] == nil, let parent = path.parent { inside[parent, default: []].append(path) }
                totals[path, default: .init()] += new
                guard let parent = path.parent else { break }
                path = parent
            }
        }
        for row in rows {
            guard let source = names[row.source] else { continue }
            add(row.totals, to: row.parent.isEmpty ? source : try source.appending(RelativePath(validating: row.parent)))
        }
        // No source, but made by Glider as well.
        for copy in try albumCopies() where copy.destination != nil { add(StorageUse.Totals(copy), to: copy.path.parent!) }
        func sorted(_ paths: [RelativePath]) -> [StorageUse.Folder] {
            paths.map { path in
                StorageUse.Folder(path: path, totals: totals[path]!, folders: inside[path].map(sorted))
            }
            .sorted { ($1.totals.bytes, $0.path) < ($0.totals.bytes, $1.path) }
        }
        use.folders = sorted(Set(names.values).union([AlbumFolders.name]).filter { totals[$0] != nil })
        use.files = try database.query("""
            SELECT source_id, parent, name, sum(\(Self.copySize)), count(*), max(end_run IS NULL) FROM entry WHERE \(Self.copy)
            GROUP BY source_id, parent, name ORDER BY 4 DESC, 1, 2, 3 LIMIT ?
            """, [Int64(limit)]) { row -> StorageUse.File? in
                guard let source = names[row.int(0)] else { return nil }
                return try StorageUse.File(
                    path: source.appending(RelativePath(validating: Self.join(row.blob(1), row.blob(2)))), bytes: row.int(3),
                    versions: Int(row.int(4)), isDeleted: row.int(5) == 0)
            }.compactMap(\.self)
        return use
    }
}

extension StorageUse.Totals {
    fileprivate init(_ row: SQLiteRow, at column: Int32) {
        current = .init(files: Int(row.int(column)), bytes: row.int(column + 1))
        earlier = .init(files: Int(row.int(column + 2)), bytes: row.int(column + 3))
    }

    /// Without copies that share their contents with the photo itself.
    fileprivate init(_ copy: AlbumCopy) {
        if copy.destination != nil { current = .init(files: 1, bytes: copy.sharesSpace ? 0 : copy.size) }
    }

    static func += (one: inout Self, other: Self) {
        one.current.files += other.current.files
        one.current.bytes += other.current.bytes
        one.earlier.files += other.earlier.files
        one.earlier.bytes += other.earlier.bytes
    }
}
