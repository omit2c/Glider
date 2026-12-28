import Foundation

/// Puts a copy of the catalog at the destination, so that another Mac can read the history.
///
/// The copy is complete and checked before the pointer names it, and the copy before it stays. So an
/// interruption at any point leaves a valid one. Repeating the export is harmless.
///
/// The caller holds the run lock and the claim, and no run is open. The catalog names no user, no server and
/// no login. It does contain every path, and which volume and folder a source is, because that protects
/// against backing up another folder in its place.
struct CatalogExport: Sendable {
    private static let kept = 2

    let catalog: Catalog
    let store: DestinationStore
    /// Where the copy is made before it goes to the destination. On a local volume.
    let file: URL
    let control: IOThreadPool
    let stallLimit: Duration
    let hook: @Sendable (RunPoint) throws -> Void

    func publish() async throws {
        // An old catalog must never replace a newer copy.
        try await Self.requireNewest(catalog, in: store, control, stallLimit)
        defer { try? FileManager.default.removeItem(at: file) }
        let (id, run) = try await catalog.export(to: file)
        let finished = try await catalog.runsByFolder().filter { $0.value.status != .running }
        try await control.run(stallLimit: stallLimit) { job in
            let earlier = try store.readableCatalogPointer()?.generations ?? []
            let name = Self.freeName(for: run, besides: earlier)
            let (size, sha256) = try store.uploadCatalog(file, as: name) {
                try job.checkpoint()
                try hook(.uploadingCatalog)
            }
            try store.flush()
            try hook(.catalogUploaded)
            // Another Mac may have taken over meanwhile.
            try store.confirmClaim()
            let new = CatalogPointer.Generation(id: id, file: name, size: size, sha256: sha256.hex, run: RunMark(run))
            let generations = Array(([new] + earlier).prefix(Self.kept))
            try store.setCatalogPointer(CatalogPointer(backupSet: store.backupSet.id, generations: generations))
            try hook(.catalogSwitched)

            for old in try store.catalogFiles() where !generations.contains(where: { $0.file == old }) {
                try store.removeCatalog(old)
            }
            // The copy has everything these could tell.
            for run in try Journal.runs(in: store) where finished[run] != nil { try Journal.remove(run, in: store) }
        }
    }

    /// Another Mac may have continued the set, or this catalog may come from an old backup of this Mac.
    static func requireNewest(
        _ catalog: Catalog, in store: DestinationStore, _ control: IOThreadPool, _ stallLimit: Duration
    ) async throws {
        let newest = try await control.run(stallLimit: stallLimit) { _ in try store.readableCatalogPointer()?.generations.first }
        if let newest, try await !catalog.hasExport(newest.id) { throw RunFailure.outdatedCatalog }
    }

    /// Usually the number of the run. A cleanup exports the same run again.
    private static func freeName(for run: Catalog.Run, besides generations: [CatalogPointer.Generation]) -> String {
        let names = Set(generations.map(\.file))
        var name = "\(run.id).sqlite", next = 2
        while names.contains(name) {
            name = "\(run.id)-\(next).sqlite"
            next += 1
        }
        return name
    }
}

extension Catalog {
    /// Writes a consistent copy to a new file. The copy knows the returned identifier, and so does this
    /// catalog from now on.
    func export(to file: URL) throws -> (id: UUID, run: Run) {
        guard let run = try latestRun() else { throw CatalogError.nothingToExport }
        guard run.status != .running else { throw CatalogError.runStillOpen(run.id) }
        try? FileManager.default.removeItem(at: file)
        let id = UUID()
        try addExport(id)
        // Leaves out what deleted rows have left behind in the file.
        try database.run("VACUUM INTO ?", [file.path])
        return (id, run)
    }

    func addExport(_ id: UUID) throws {
        try database.run("INSERT OR IGNORE INTO export VALUES (?)", [id.uuidString])
    }

    /// False for a copy that was made from a newer catalog, or from one on another Mac.
    func hasExport(_ id: UUID) throws -> Bool {
        try database.exists("SELECT 1 FROM export WHERE uuid = ?", [id.uuidString])
    }
}
