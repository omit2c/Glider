import Foundation
import Synchronization

/// Folders with copies of the photos, one for each album, as the albums are now.
///
/// They are made from the backup and not from Photos, once everything else is safe. No state contains them, so they can be
/// made again at any time, and nothing that goes wrong here makes a backup incomplete. The catalog knows what Glider has
/// made, and nothing else is ever moved, replaced or removed.
final class AlbumFolders: Sendable {
    static let name = try! RelativePath("Albums")

    /// A copy in the backup that belongs into an album.
    struct File: Sendable {
        /// Below the current state.
        let source: RelativePath
        let version: Catalog.Version
        let ending: String
    }

    struct Photo: Sendable {
        let id: String
        let stem: String
        /// What it looks like now, and the movie of a Live Photo.
        let files: [File]
    }

    struct Album: Sendable {
        let album: PhotoAlbum
        let photos: [Photo]
    }

    private struct Work: Sendable {
        let file: File
        let target: RelativePath
        /// The name is free, so a copy with the same contents can move there.
        let isFree: Bool
    }

    private struct Full: Error {}

    /// Stays free at the destination, because the next photos matter more than another copy of the ones that are there.
    private static let mostReserve: Int64 = 10_000_000_000

    let store: DestinationStore
    let catalog: Catalog
    let run: String
    let pool: IOThreadPool
    let stallLimit: Duration
    let gate: PauseGate
    let steps: StepCounter
    let meter: ProgressMeter
    let hook: @Sendable (RunPoint) throws -> Void
    private let state = Mutex(AlbumReport())

    init(
        store: DestinationStore, catalog: Catalog, run: String, pool: IOThreadPool, stallLimit: Duration, gate: PauseGate, steps: StepCounter,
        meter: ProgressMeter, hook: @escaping @Sendable (RunPoint) throws -> Void
    ) {
        self.store = store
        self.catalog = catalog
        self.run = run
        self.pool = pool
        self.stallLimit = stallLimit
        self.gate = gate
        self.steps = steps
        self.meter = meter
        self.hook = hook
    }

    /// Also after `update` has thrown.
    var report: AlbumReport { state.withLock { $0 } }

    // MARK: Everything

    /// Moves come first, because a new name for an album should cost nothing. Copies come last, when there is most space.
    func update(_ albums: [Album]) async throws {
        let records = try await catalog.albumCopies()
        let folders = Self.folders(for: albums, records.filter { $0.sha256 == nil }.map(\.path))
        state.withLock { $0.albums = folders.count }
        let known = Dictionary(records.filter { $0.sha256 != nil }.map { (Self.key($0.path), $0) }) { first, _ in first }

        var isRight: Set<[UInt8]> = [], work: [Work] = []
        for result in try await concurrently(folders, { try await self.look(at: $0.folder, $0.photos, known) }) {
            isRight.formUnion(result.isRight)
            work += result.work
            state.withLock { $0.left += result.work.count + result.unnamed }
        }
        work.sort { $0.target < $1.target }
        var old = known.values.filter { !isRight.contains(Self.key($0.path)) }.sorted { $0.path < $1.path }

        try await move(&old, to: &work)
        var stuck: Set<[UInt8]> = []
        for chunk in old.chunks(of: 256) {
            try await gate.wait()
            let isGone = try await onPool { job in try chunk.map { try self.remove($0, job) } }
            try await catalog.forgetAlbumCopies(zip(chunk, isGone).filter(\.1).map(\.0.path))
            stuck.formUnion(zip(chunk, isGone).filter { !$1 }.map { Self.key($0.0.path) })
        }
        // Without its record, nobody would know any more whose copy is in the way.
        work.removeAll { stuck.contains(Self.key($0.target)) }
        try await removeFolders(besides: folders.map(\.folder))
        try await copy(work)
        state.withLock { $0.isFinished = true }
    }

    // MARK: Names

    private static func key(_ path: RelativePath) -> [UInt8] { SearchText.fold(path.bytes) }

    /// A folder for each album that has photos in the backup. `known` are folders from before, whose spelling stays, because
    /// many volumes cannot tell another letter case apart.
    static func folders(for albums: [Album], _ known: [RelativePath] = []) -> [(folder: RelativePath, photos: [Photo])] {
        var spellings = Dictionary(known.map { (key($0), $0) }) { first, _ in first }
        func path(_ parent: RelativePath, _ name: String) -> RelativePath {
            let path = parent.appending(try! RelativePath(name))
            if let known = spellings[key(path)] { return known }
            spellings[key(path)] = path
            return path
        }
        let albums = albums.filter { !$0.photos.isEmpty }.sorted { $0.album.id < $1.album.id }
        // Before the albums, so that an album beside a folder of the same name gets another one.
        let parents = albums.map { $0.album.folders.reduce(name) { path($0, PhotoNames.clean($1, orElse: "Folder")) } }
        var taken = Set(parents.flatMap { $0.andParents.map(key) })
        return zip(albums, parents).map { album, parent in
            let name = PhotoNames.folder(for: album.album) { taken.insert(key(parent.appending(try! RelativePath($0)))).inserted }
            return (path(parent, name), album.photos)
        }
    }

    /// Gives every photo of an album its names, and finds out which of them are there already.
    private func look(
        at folder: RelativePath, _ photos: [Photo], _ known: [[UInt8]: AlbumCopy]
    ) async throws -> (isRight: Set<[UInt8]>, work: [Work], unnamed: Int) {
        try await gate.wait()
        let result = try await onPool { [self] job -> (Set<[UInt8]>, [Work], [AlbumCopy], Int) in
            guard let names = try Self.concerningOneFile({ try self.names(in: folder) }) else {
                return ([], [], [], photos.reduce(0) { $0 + $1.files.count })
            }
            let onDisk = Set(names.map { SearchText.fold(Array($0.utf8)) })
            var isRight: Set<[UInt8]> = [], work: [Work] = [], adopted: [AlbumCopy] = [], taken: Set<[UInt8]> = [], unnamed = 0
            // By their paths, which never change. So the same photo always gets the plain name.
            for photo in photos.sorted(by: { $0.files[0].source < $1.files[0].source }) {
                let code = PhotoNames.code(for: photo.id)
                var isNamed = false
                for length in [0, 6, 12, code.count] where !isNamed {
                    try job.checkpoint()
                    let stem = length == 0 ? photo.stem : photo.stem + "_" + code.prefix(length)
                    guard !taken.contains(SearchText.fold(Array(stem.utf8))) else { continue }
                    var found: [AlbumCopy] = [], new: [Work] = [], isFree = true
                    for file in photo.files where isFree {
                        let target = folder.appending(try RelativePath("\(stem).\(file.ending)")), key = Self.key(target)
                        let isThere = onDisk.contains(SearchText.fold(Array(target.name)))
                        if isThere, let copy = known[key], copy.modifiedNanoseconds != nil {
                            if copy.sha256 == file.version.sha256 { found.append(copy) } else { new.append(.init(file: file, target: copy.path, isFree: false)) }
                        } else if isThere {
                            // From an interrupted backup, or from one that this catalog does not know. Or somebody else's.
                            if let copy = try Self.concerningOneFile({ try adopt(target, file, job) }) ?? nil {
                                found.append(copy)
                                adopted.append(copy)
                            } else { isFree = false }
                        } else { new.append(.init(file: file, target: target, isFree: true)) }
                    }
                    guard isFree else { continue }
                    taken.insert(SearchText.fold(Array(stem.utf8)))
                    isRight.formUnion(found.map { Self.key($0.path) })
                    work += new
                    isNamed = true
                }
                if !isNamed { unnamed += photo.files.count }
            }
            return (isRight, work, adopted, unnamed)
        }
        if !result.2.isEmpty { try await catalog.save(result.2) }
        return (result.0, result.1, result.3)
    }

    private func names(in folder: RelativePath) throws -> [String] {
        let place = DestinationPlace.current(folder)
        guard try store.look(at: place)?.kind == .folder else { return [] }
        do { return try store.root.names(in: store.path(place)) ?? [] } catch DestinationError.failed(nil, let code) {
            throw DestinationError.failed(place, errno: code)
        }
    }

    /// Whatever has the contents of this photo at its place may as well be the copy that Glider would make.
    private func adopt(_ target: RelativePath, _ file: File, _ job: IOJob) throws -> AlbumCopy? {
        guard let sha256 = file.version.sha256, let found = try find(target, sha256, file.version.size, job) else { return nil }
        return AlbumCopy(path: target, sha256: sha256, size: file.version.size, modifiedNanoseconds: found.modifiedNanoseconds, sharesSpace: false)
    }

    private func find(_ path: RelativePath, _ sha256: [UInt8], _ size: Int64, _ job: IOJob) throws -> Catalog.Version.Destination? {
        let place = DestinationPlace.current(path)
        guard let found = try store.look(at: place), found.kind == .file, found.copy.size == size,
              try store.checksum(at: place, checkpoint: { try gate.checkpoint(job) }) == sha256 else { return nil }
        return found.copy
    }

    // MARK: Moves

    /// Uses what is in the wrong place, as after a new name for an album. What cannot be moved stays in both lists.
    private func move(_ old: inout [AlbumCopy], to work: inout [Work]) async throws {
        var bySum = Dictionary(grouping: old.filter { $0.modifiedNanoseconds != nil }, by: \.sha256)
        var moves: [(copy: AlbumCopy, work: Work)] = []
        work.removeAll { work in
            guard work.isFree, let copy = bySum[work.file.version.sha256]?.popLast() else { return false }
            moves.append((copy, work))
            return true
        }
        guard !moves.isEmpty else { return }
        try await makeFolders(for: moves.map(\.work.target))
        var moved: Set<RelativePath> = [], filled: Set<[UInt8]> = []
        for chunk in moves.chunks(of: 256) {
            try await gate.wait()
            // Whatever happens now, the next backup finds the copy at one of both places.
            try await catalog.save(chunk.map { $0.copy.planned(at: $0.work.target) })
            let isDone = try await onPool { [store, hook] job in
                try chunk.map { copy, work in
                    try job.checkpoint()
                    return try Self.concerningOneFile { () -> Void in
                        try store.perform(Move(from: .current(copy.path), to: .current(work.target), copy: copy.destination!))
                        try hook(.albumCopied(work.target))
                    } != nil
                }
            }
            let done = zip(chunk, isDone).filter(\.1).map(\.0)
            try await catalog.save(done.map { copy, work in
                var copy = copy
                copy.path = work.target
                return copy
            }, forgetting: done.map(\.copy.path))
            // Somebody has touched these, or taken them away.
            work += zip(chunk, isDone).filter { !$1 }.map(\.0.work)
            moved.formUnion(done.map(\.copy.path))
            filled.formUnion(done.map { Self.key($0.work.target) })
            state.withLock { $0.left -= done.count }
        }
        // An interrupted backup may have planned a copy at a place that is filled now.
        old.removeAll { moved.contains($0.path) || filled.contains(Self.key($0.path)) }
    }

    // MARK: Removals

    /// Returns false if the copy is still there and still belongs to Glider.
    private func remove(_ copy: AlbumCopy, _ job: IOJob) throws -> Bool {
        try job.checkpoint()
        let place = DestinationPlace.current(copy.path)
        return try Self.concerningOneFile {
            guard let found = try store.look(at: place) else { return true }
            let isOwn = if let known = copy.destination { found.matches(known) } else { try find(copy.path, copy.sha256!, copy.size, job) != nil }
            // Whoever has changed it owns it now.
            if isOwn { try store.root.remove(store.path(place), for: place) }
            return true
        } ?? false
    }

    private func removeFolders(besides folders: [RelativePath]) async throws {
        let needed = Set(folders.flatMap { $0.andParents.map(Self.key) })
        let old = try await catalog.albumCopies().filter { $0.sha256 == nil && !needed.contains(Self.key($0.path)) }.map(\.path)
        guard !old.isEmpty else { return }
        let gone = try await onPool { [store] job in
            // The deepest first.
            try old.sorted { ($1.components.count, $1) < ($0.components.count, $0) }.filter { path in
                try job.checkpoint()
                return try Self.concerningOneFile { try store.removeFolder(path) } ?? false
            }
        }
        try await catalog.forgetAlbumCopies(gone)
    }

    // MARK: Copies

    private func copy(_ work: [Work]) async throws {
        guard !work.isEmpty else { return }
        let bytes = work.reduce(0) { $0 + $1.file.version.size }
        let canClone = try await onPool { [store] _ in store.canClone }, room = try await room()
        guard canClone || bytes <= room else { return state.withLock { $0.missingSpace = bytes - room } }
        var copied: Int64 = 0
        meter.change {
            $0.phase = .makingAlbums
            ($0.filesDone, $0.filesTotal) = (0, work.count)
            ($0.bytesDone, $0.bytesTotal) = (0, bytes)
        }
        try await makeFolders(for: work.map(\.target))
        for chunk in work.chunks(of: 256) {
            try await gate.wait()
            try await catalog.save(chunk.map {
                AlbumCopy(path: $0.target, sha256: $0.file.version.sha256, size: $0.file.version.size, modifiedNanoseconds: nil, sharesSpace: false)
            })
            let done = Mutex<[AlbumCopy]>([])
            let result: Result<Void, any Error>
            do {
                _ = try await concurrently(chunk) { work in
                    let portion = ProgressPortion(files: 1, bytes: work.file.version.size, of: self.meter)
                    defer { portion.finish() }
                    try await self.gate.wait()
                    if let copy = try await self.onPool({ try self.copy(work, portion, $0) }) { done.withLock { $0.append(copy) } }
                }
                result = .success(())
            } catch { result = .failure(error) }
            // What is there is there, also if the rest has to wait for the next backup.
            let copies = done.withLock(\.self)
            try await catalog.save(copies)
            state.withLock {
                $0.left -= copies.count
                $0.copied += copies.count
            }
            copied += copies.reduce(0) { $0 + $1.size }
            do { try result.get() } catch is Full {
                let missing = try await bytes - copied - self.room()
                return state.withLock { $0.missingSpace = max(1, missing) }
            }
        }
    }

    private func room() async throws -> Int64 {
        try await onPool { [store] _ in try store.freeSpace() - min(Self.mostReserve, store.size() / 20) }
    }

    /// Returns nothing if this file cannot be copied.
    private func copy(_ work: Work, _ portion: ProgressPortion, _ job: IOJob) throws -> AlbumCopy? {
        let place = DestinationPlace.staging(run: run, worker: "albums-\(job.worker)", step: steps.next())
        let source = DestinationPlace.current(work.file.source), version = work.file.version
        do {
            return try Self.concerningOneFile {
                let sharesSpace = try store.clone(source, version, to: place)
                var copy = version.destination!
                if !sharesSpace {
                    let staged = try stage(source, version, at: place, portion, job)
                    guard let staged else { return nil }
                    copy = staged
                }
                do { try store.perform(Move(from: place, to: .current(work.target), copy: copy)) } catch {
                    if error as? DestinationError != .connectionLost { try? store.discard(place) }
                    throw error
                }
                try hook(.albumCopied(work.target))
                return AlbumCopy(
                    path: work.target, sha256: version.sha256, size: version.size, modifiedNanoseconds: copy.modifiedNanoseconds, sharesSpace: sharesSpace)
            } ?? nil
        } catch DestinationError.full { throw Full() }
    }

    /// Returns nothing if the copy in the backup is damaged. The check takes care of that one.
    private func stage(
        _ source: DestinationPlace, _ version: Catalog.Version, at place: DestinationPlace, _ portion: ProgressPortion, _ job: IOJob
    ) throws -> Catalog.Version.Destination? {
        guard case .staging(let run, let worker, let step) = place, case .current(let path) = source else { return nil }
        let descriptor = try store.root.openFile(store.path(source), for: source)
        do {
            let file = try SourceFile(path, takingOver: descriptor, facts: FileFacts(version), watch: SourceWatch())
            let copy = try store.stage(file, run: run, worker: worker, step: step, checkpoint: { try gate.checkpoint(job) }, progress: portion.read)
            if copy.sha256 == version.sha256 { return copy.destination }
            try store.discard(copy)
            return nil
        } catch SourceError.failed(_, let code) {
            // Here, the source is the destination.
            throw store.root.error(code, source)
        }
    }

    // MARK: Parts

    /// Remembers each folder before it is there. One that somebody else has made is used, but never removed.
    private func makeFolders(for targets: [RelativePath]) async throws {
        let known = Set(try await catalog.albumCopies().filter { $0.sha256 == nil }.map(\.path))
        let folders = Set(targets.flatMap { $0.andParents.dropFirst() }).subtracting(known).sorted()
        let new = try await onPool { [store] job in
            try folders.filter {
                try job.checkpoint()
                return try store.look(at: .current($0)) == nil
            }
        }
        try await catalog.save(new.map { AlbumCopy(path: $0, sha256: nil, size: 0, modifiedNanoseconds: nil, sharesSpace: false) })
        try await onPool { [store] job in
            for folder in new {
                try job.checkpoint()
                _ = try Self.concerningOneFile { try store.createFolder(folder) }
            }
        }
    }

    /// Returns nothing if there is trouble with this item alone.
    private static func concerningOneFile<Value>(_ body: () throws -> Value) throws -> Value? {
        do { return try body() } catch where RunReport.Reason(error) != nil { return nil }
    }

    private func onPool<Value: Sendable>(_ body: @escaping @Sendable (IOJob) throws -> Value) async throws -> Value {
        try await pool.run(stallLimit: stallLimit, body)
    }
}

/// What became of the folders for the albums. The backup itself does not depend on it.
public struct AlbumReport: Hashable, Sendable {
    public internal(set) var albums = 0
    /// Files that were copied into them.
    public internal(set) var copied = 0
    /// Files that are not in their album yet. The next backup tries again.
    public internal(set) var left = 0
    /// How much more space the destination needs for them.
    public internal(set) var missingSpace: Int64 = 0
    /// False if the backup was stopped, or the destination lost, before everything was looked at.
    public internal(set) var isFinished = false
}

/// A file or folder that Glider has made below `Albums`.
struct AlbumCopy: Hashable, Sendable {
    /// Below the current state.
    var path: RelativePath
    /// Empty for a folder.
    var sha256: [UInt8]?
    var size: Int64
    /// Empty for a folder, and as long as nobody knows whether the copy is there.
    var modifiedNanoseconds: Int64?
    var sharesSpace: Bool

    var destination: Catalog.Version.Destination? { modifiedNanoseconds.map { .init(size: size, modifiedNanoseconds: $0) } }

    func planned(at path: RelativePath) -> AlbumCopy {
        AlbumCopy(path: path, sha256: sha256, size: size, modifiedNanoseconds: nil, sharesSpace: sharesSpace)
    }
}

extension Catalog {
    func albumCopies() throws -> [AlbumCopy] {
        try database.query("SELECT path, sha256, size, dest_mtime_ns, shares_space FROM album_copy ORDER BY path") {
            try AlbumCopy(
                path: RelativePath(validating: $0.blob(0)), sha256: $0.optionalBlob(1), size: $0.int(2), modifiedNanoseconds: $0.optionalInt(3),
                sharesSpace: $0.int(4) == 1)
        }
    }

    func save(_ copies: [AlbumCopy], forgetting old: [RelativePath] = []) throws {
        guard !copies.isEmpty || !old.isEmpty else { return }
        try database.transaction {
            for path in old { try database.run("DELETE FROM album_copy WHERE path = ?", [path.bytes]) }
            for copy in copies {
                try database.run(
                    "INSERT OR REPLACE INTO album_copy (path, sha256, size, dest_mtime_ns, shares_space) VALUES (?, ?, ?, ?, ?)",
                    [copy.path.bytes, copy.sha256, copy.size, copy.modifiedNanoseconds, Int64(copy.sharesSpace ? 1 : 0)])
            }
        }
    }

    func forgetAlbumCopies(_ paths: [RelativePath]) throws { try save([], forgetting: paths) }
}

extension Array {
    fileprivate func chunks(of size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) }
    }
}
