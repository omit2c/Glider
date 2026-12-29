import CryptoKit
import Foundation

/// Reads copies from the backup set. Nothing counts as read before its checksum matches the catalog.
///
/// Restoring and checking do not take the run lock. A backup of several days would keep them waiting, and
/// they change nothing that it needs. The price is that a copy may move while they look for it. So if one is not
/// where it should be, the catalog is asked again, and the folders of the run under way are searched, too.
struct CopyReader: Sendable {
    let store: DestinationStore
    let catalog: Catalog
    let places: CopyPlaces
    let pool: IOThreadPool
    let stallLimit: Duration

    init(_ location: BackupSetLocation, _ catalog: Catalog, _ pool: IOThreadPool, stallLimit: Duration, throttle: Throttle? = nil) async throws {
        self.catalog = catalog
        self.pool = pool
        self.stallLimit = stallLimit
        store = try await pool.run(stallLimit: stallLimit) { _ in try location.openStore() }
        store.limitSpeed(with: throttle)
        places = try await CopyPlaces(catalog)
    }

    func isCatalogOutdated() async throws -> Bool {
        do {
            try await CatalogExport.requireNewest(catalog, in: store, pool, stallLimit)
            return false
        } catch RunFailure.outdatedCatalog { return true }
    }

    /// Runs `work` with each place where the copy could be, until it finds it. `work` throws a
    /// `RestoreProblem` if this is not the copy.
    func find<Value: Sendable>(
        _ entry: Catalog.Entry, _ work: @escaping @Sendable (DestinationPlace, IOJob) throws -> Value
    ) async throws -> Value {
        guard let place = places.place(of: entry) else { throw RestoreProblem.removedFromBackup }
        do {
            return try await pool.run(stallLimit: stallLimit) { try work(place, $0) }
        } catch let problem as RestoreProblem where problem == .missing || problem == .damaged {
            let others = try await otherPlaces(of: entry, besides: place)
            for other in others {
                do { return try await pool.run(stallLimit: stallLimit) { try work(other, $0) } } catch is RestoreProblem {}
            }
            throw problem
        }
    }

    private func otherPlaces(of entry: Catalog.Entry, besides known: DestinationPlace) async throws -> [DestinationPlace] {
        guard let entry = try await catalog.entry(entry.id) else { return [] }
        var found: [DestinationPlace] = []
        if entry.location != .current {
            // It has moved since the list was made, perhaps to a folder that is newer than `places`.
            if let place = try await CopyPlaces(catalog).place(of: entry) { found.append(place) }
        } else if let run = try await catalog.latestRun(), run.status == .running {
            let path = places.fullPath(of: entry)
            found = [.current(path), .versions(run: run.folderName, path), .deleted(run: run.folderName, path)]
        }
        return found.filter { $0 != known }
    }

    /// Reads a file completely and compares it with the catalog. `use` gets each block before that is known.
    func read(
        _ entry: Catalog.Entry, at place: DestinationPlace, checkpoint: () throws -> Void,
        use: (UnsafeRawBufferPointer) throws -> Void = { _ in }, attributes: (ExtendedAttributes) throws -> Void = { _ in }
    ) throws {
        let file = try Self.reading { try store.root.openFile(store.path(place), for: place) }
        defer { close(file) }
        var info = stat()
        guard fstat(file, &info) == 0 else { throw store.root.error(errno, place) }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_size == entry.version.size else { throw RestoreProblem.damaged }
        // This Mac's memory could still have what the destination has lost.
        _ = fcntl(file, F_NOCACHE, 1)
        var total: Int64 = 0
        let throttle = store.throttle
        let sha256 = try Checksum.sha256(checkpoint: checkpoint) { buffer in
            while true {
                let count = Darwin.read(file, buffer.baseAddress, buffer.count)
                if count < 0, errno == EINTR { continue }
                guard count >= 0 else { return try Self.reading { throw store.root.error(errno, place) } }
                total += Int64(count)
                guard total <= entry.version.size else { throw RestoreProblem.damaged }
                try use(UnsafeRawBufferPointer(rebasing: buffer[..<count]))
                try throttle?.pass(count, checkpoint: checkpoint)
                return count
            }
        }
        guard sha256 == entry.version.sha256 else { throw RestoreProblem.damaged }
        try attributes(ExtendedAttributes(descriptor: file))
    }

    /// Compares a link with the catalog.
    func readLink(_ entry: Catalog.Entry, at place: DestinationPlace) throws {
        try Self.reading {
            let path = try store.path(place)
            guard let found = try store.root.find(path, for: place) else { throw RestoreProblem.missing }
            guard found.kind == .link, try store.root.readLink(path, for: place) == entry.version.linkTarget else {
                throw RestoreProblem.damaged
            }
        }
    }

    /// Turns errors that concern one copy into a problem. A lost connection stays what it is.
    static func reading<Value>(_ work: () throws -> Value) throws -> Value {
        do { return try work() } catch let error as DestinationError {
            switch error {
            case .failed(_, errno: ENOENT), .failed(_, errno: ENOTDIR): throw RestoreProblem.missing
            case .linkInPath, .failed(_, errno: ELOOP): throw RestoreProblem.damaged
            case .failed(_, let errno): throw RestoreProblem.unreadable(errno: errno)
            default: throw error
            }
        }
    }
}
