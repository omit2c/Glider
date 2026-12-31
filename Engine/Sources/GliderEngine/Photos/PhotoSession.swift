import Foundation
import Synchronization

/// One look at the Photos library, shared by all sources that a photo preset has at the destination.
///
/// It turns items into paths and facts, so that the rest of a run can treat them like files.
final class PhotoSession: Sendable {
    struct File: Sendable {
        let item: String
        let key: PhotoRegistry.Key
        let facts: FileFacts
    }

    /// A list that is ready to be backed up.
    struct List: Sendable {
        let contents: Data
        let facts: FileFacts
    }

    private struct State {
        var registry = PhotoRegistry()
        var albums: [PhotoAlbum] = []
        /// By their full path.
        var files: [RelativePath: File] = [:]
        var owners: [RelativePath: (item: String, key: PhotoRegistry.Key)] = [:]
        /// What a scan would find, without the source itself.
        var events: [PhotoArea: [ScanEvent]] = [:]
        var lists: [RelativePath: List] = [:]
        /// Lists whose copies are damaged or missing.
        var damagedLists: [RelativePath: RestoreProblem] = [:]
        /// Why nothing is known about the library.
        var failure: Int32?
        /// False if this look says too little to change anything.
        var isUsable = false
        /// Items that Photos lists without their original.
        var incomplete: [RunReport.Omission] = []
        /// The files of every item that the library has. Empty for one that lacks its original.
        var items: [String: [RelativePath]] = [:]
        /// What the preset leaves out: whole items, and all files.
        var excludedItems: Set<String> = []
        var excludedFiles: [RelativePath: PhotoRegistry.Place] = [:]
        var excludedTotal = ChangePlan.Total()
        /// Items in the folder for hidden photos.
        var apart: Set<String> = []
        /// Items that nobody has asked about their identifier in iCloud, or that had none.
        var unidentified: [String] = []
    }

    let library: any PhotoLibrary
    let settings: PhotoSettings
    /// How long the library may take without handing out anything.
    let patience: Duration
    private let state = Mutex(State())
    private let pool = IOThreadPool(name: "Glider photos", threads: 1)

    init(_ library: any PhotoLibrary, _ settings: PhotoSettings, patience: Duration) {
        self.library = library
        self.settings = settings
        self.patience = patience
    }

    var sources: [any SourceAccess] { PhotoArea.allCases.filter { $0 != .shared || settings.includesShared }.map { PhotoAccess(area: $0, session: self) } }

    func file(at path: RelativePath) -> File? { state.withLock { $0.files[path] } }
    func owner(of path: RelativePath) -> (item: String, key: PhotoRegistry.Key)? { state.withLock { $0.owners[path] } }
    func list(at path: RelativePath) -> List? { state.withLock { $0.lists[path] } }
    func events(in area: PhotoArea) -> [ScanEvent] { state.withLock { $0.events[area] ?? [] } }
    var failure: Int32? { state.withLock { $0.failure } }
    var omissions: [RunReport.Omission] { state.withLock { $0.incomplete } }

    // MARK: Before the scan

    /// What the caller knows and wants.
    struct Request: Sendable {
        var approval = Approval()
        /// Only a run may write into the catalog.
        var isRun: Bool
        var stallLimit: Duration
        /// How many items have been seen, and how many there are in the end.
        var progress: @Sendable (Int) -> Void
    }

    /// Has to be complete before the first scan. Whatever is wrong with the library is reported by the scan.
    func prepare(_ known: inout [KnownSource], _ catalog: Catalog?, _ request: Request) async throws {
        let registry = try await catalog?.photoRegistry() ?? PhotoRegistry()
        let backup = PhotoArea.allCases.reduce(into: [PhotoArea: KnownSource]()) { found, area in
            found[area] = known.first { $0.name == area.name }
        }
        let look: Look
        do {
            look = try await pool.run(stallLimit: request.stallLimit) { [self] job in
                try Look(library, settings, registry, backup, request, job)
            }
        } catch {
            try Task.checkCancellation()
            // The catalog is not involved here, so this can only be the library.
            let code = switch error {
            case PhotoError.noAccess: EPERM
            case IOThreadPoolError.stalled: ETIMEDOUT
            default: EIO
            }
            return state.withLock { $0.failure = code }
        }
        if request.isRun, look.isUsable { try await catalog?.save(look.registry) }
        for index in known.indices {
            if look.isOtherLibrary { known[index].isSameFolder = false }
            // Said about the library, so it goes for everything that comes from it.
            if request.approval.allowsEmptySource { known[index].mayBeEmpty = true }
            // Shared albums come and go. If all are gone, the look says about each photo what that means.
            if known[index].name == PhotoArea.shared.name, look.isUsable { known[index].mayBeEmpty = true }
            // A source with nothing but excluded files is not empty.
            if !look.excludedFiles.isEmpty { known[index].mayBeEmpty = true }
            if let area = PhotoArea.allCases.first(where: { $0.name == known[index].name }) { 
                known[index].moves = look.moves[area] ?? [:]
                known[index].uncounted = look.sidecars[area] ?? []
            }
            // Lists are written anew at the end anyway.
            guard known[index].name == PhotoArea.library.name else { continue }
            for entry in known[index].open where PhotoLists.names.contains(entry.path) {
                if let problem = known[index].damaged.removeValue(forKey: entry.id) {
                    state.withLock { $0.damagedLists[entry.path] = problem }
                }
            }
        }
        state.withLock { state in
            state.registry = look.registry
            state.incomplete = look.incomplete
            state.items = look.paths
            state.excludedItems = look.excludedItems
            state.excludedFiles = look.excludedFiles
            state.excludedTotal = look.excludedTotal
            state.apart = look.apart
            state.unidentified = look.unidentified
            state.albums = look.albums
            state.files = look.files
            state.events = look.events
            state.isUsable = look.isUsable
            for photo in look.registry.photos {
                for (key, place) in photo.files { for place in place.both { state.owners[place.fullPath] = (photo.id, key) } }
            }
        }
    }

    // MARK: During the copies

    /// So many items without an identifier, and the library most likely has none, because it is not in iCloud.
    private static let maximumUnidentified = 500

    /// Asks for the identifiers in iCloud, which find an item again after the library was repaired. That takes long, so
    /// nothing waits for it at the beginning. Every part is saved, and the next run goes on where this one stops.
    func identify(_ catalog: Catalog, stallLimit: Duration) async throws {
        let unidentified = state.withLock { state in state.isUsable ? state.unidentified.filter { state.registry[$0]?.cloudID == nil } : [] }
        guard !unidentified.isEmpty else { return }
        // Not the thread that the next look needs.
        let pool = IOThreadPool(name: "Glider photo identifiers", threads: 1)
        var without = 0
        // In any order, so that those without one are not always the first.
        for part in unidentified.shuffled().chunks(of: 100) {
            let found = try await pool.run(stallLimit: stallLimit) { [library] _ in try library.cloudIdentifiers(of: part) }
            without = found.isEmpty ? without + part.count : 0
            if !found.isEmpty {
                try await catalog.save(cloudIDs: found)
                state.withLock { state in
                    for (id, cloudID) in found {
                        if let position = state.registry.positions[id] { state.registry.change(at: position) { $0.cloudID = cloudID } }
                    }
                }
            }
            if without >= Self.maximumUnidentified { return }
        }
    }

    // MARK: After the copies

    /// The lists that are not in the backup yet as they should be. Call this once everything else is recorded.
    func lists(_ catalog: Catalog) async throws -> [ChangePlan.Item] {
        let (registry, albums, damaged, excluded, isUsable) = state.withLock { ($0.registry, $0.albums, $0.damagedLists, $0.excludedItems, $0.isUsable) }
        guard isUsable else { return [] }
        let copies = try await copies(in: catalog)
        let old = Dictionary((copies[.library] ?? []).map { ($0.path, $0) }) { first, _ in first }
        let contents = try PhotoLists(registry: registry, albums: settings.albums == .none ? nil : albums, copies: copies, excluded: excluded).files()
        return contents.compactMap { path, contents in
            let known = old[path], isOpen = known.map { $0.endRun == nil } ?? false
            let isSame = isOpen && known?.version.sha256 == Checksum.sha256(of: contents)
            let problem = isOpen ? damaged[path] : nil
            if isSame, problem == nil { return nil }
            let facts = isSame ? FileFacts(known!.version) : .ofPhoto(size: Int64(contents.count), modified: .now, created: nil)
            state.withLock { $0.lists[PhotoArea.library.name.appending(path)] = List(contents: contents, facts: facts) }
            let change: ChangePlan.Item.Change = if let problem { .repair(isMissing: problem == .missing) } else { isOpen ? .changed : .new }
            return ChangePlan.Item(path: path, facts: facts, change: change, previous: known)
        }
    }

    /// What belongs into the folders for the albums, and nothing in them if the preset makes none any more. Returns nothing if
    /// this look says too little, or if there is nothing to do.
    func albumFolders(_ catalog: Catalog) async throws -> [AlbumFolders.Album]? {
        let (registry, albums, excluded, apart, isUsable) = state.withLock { ($0.registry, $0.albums, $0.excludedFiles, $0.apart, $0.isUsable) }
        guard isUsable else { return nil }
        guard settings.albums == .folders else { return try await catalog.albumCopies().isEmpty ? nil : [] }
        let copies = Dictionary((try await copies(in: catalog)[.photos] ?? []).filter { $0.endRun == nil }.map { ($0.path, $0.version) }) { first, _ in first }
        func photo(_ id: String) -> AlbumFolders.Photo? {
            guard let photo = registry[id], photo.area == .photos, !apart.contains(id) else { return nil }
            func file(_ roles: PhotoRole...) -> AlbumFolders.File? {
                for role in roles {
                    let places = photo.files.filter { $0.key.role == role }.flatMap(\.value.both).sorted { $0.path < $1.path }
                    for place in places {
                        guard let version = copies[place.path], version.kind == .file, version.destination != nil,
                              let end = place.path.description.split(separator: ".").last else { continue }
                        return .init(source: place.fullPath, version: version, ending: String(end))
                    }
                }
                return nil
            }
            // The JPEG next to a RAW file, if the preset leaves out the RAW file.
            let isReduced = photo.files.contains { $0.key.role == .photo && $0.value.both.contains { excluded[$0.fullPath] != nil } }
            guard let main = file(.editedPhoto, .editedVideo, .photo, .video, .audio) ?? (isReduced ? file(.alternatePhoto) : nil) else { return nil }
            let movie = file(.editedPairedVideo, .pairedVideo)
            return .init(id: id, stem: photo.stem, files: [main] + (movie.map { $0.ending.lowercased() == main.ending.lowercased() ? [] : [$0] } ?? []))
        }
        return albums.filter { !$0.isShared }.map { album in
            var seen: Set<String> = []
            return .init(album: album, photos: album.items.filter { seen.insert($0).inserted }.compactMap(photo))
        }
    }

    private func copies(in catalog: Catalog) async throws -> [PhotoArea: [Catalog.Entry]] {
        var copies: [PhotoArea: [Catalog.Entry]] = [:]
        for source in try await catalog.sources() {
            guard let area = PhotoArea.allCases.first(where: { $0.name.description == source.folderName }) else { continue }
            // What an incremental backup keeps of deleted photos is still there, too.
            copies[area] = try await catalog.openEntries(of: source.id) + catalog.retainedEntries(of: source.id)
        }
        return copies
    }

    /// How many items the library has, and how many of them have files that this plan copies.
    func count(in plan: ChangePlan) -> PhotoCount {
        let copies = Set(plan.sources.flatMap { source in source.items.lazy.filter { $0.movedFrom == nil }.map { source.name.appending($0.path) } })
        return state.withLock { state in
            PhotoCount(
                items: state.items.count, toCopy: state.items.values.count { $0.contains(where: copies.contains) }, excluded: state.excludedTotal)
        }
    }

    /// How much of the library is in the backup, also after a run that was stopped. Nothing if this look says too little.
    /// `damaged` are the copies that are known to be damaged or missing.
    func progress(
        _ catalog: Catalog, besides omissions: [RunReport.Omission], _ damaged: Set<Catalog.Entry.ID>
    ) async throws -> PhotoProgress? {
        let (items, files, isUsable) = state.withLock { ($0.items, $0.files, $0.isUsable) }
        guard isUsable else { return nil }
        var backedUp: Set<RelativePath> = []
        for (area, entries) in try await copies(in: catalog) {
            for entry in entries where entry.endRun == nil && !damaged.contains(entry.id) {
                let path = area.name.appending(entry.path)
                guard let facts = files[path]?.facts, facts.size == 0 ? facts.hasTime(of: entry.version) : facts.hasSizeAndTime(of: entry.version)
                else { continue }
                backedUp.insert(path)
            }
        }
        backedUp.subtract(omissions.map(\.item.fullPath))
        return PhotoProgress(items: items.count, backedUp: items.values.count { !$0.isEmpty && $0.allSatisfy(backedUp.contains) })
    }
}

extension FileFacts {
    static func ofPhoto(size: Int64, modified: Date?, created: Date?, isOffloaded: Bool = false, kind: FileKind = .file) -> FileFacts {
        // Whole milliseconds, and only years that fit. Broken files can say anything.
        func nanoseconds(_ date: Date) -> Int64 { Int64(min(max(date.timeIntervalSince1970, -9e9), 9e9) * 1_000) * 1_000_000 }
        return FileFacts(
            kind: kind, size: size, modifiedNanoseconds: modified.map(nanoseconds) ?? 0, statusChangedNanoseconds: 0, inode: 0,
            mode: kind == .folder ? 0o755 : 0o644, isOffloaded: isOffloaded, createdNanoseconds: created.map(nanoseconds))
    }

    /// As they were backed up.
    init(_ version: Catalog.Version) {
        self.init(
            kind: version.kind, size: version.size, modifiedNanoseconds: version.modifiedNanoseconds,
            statusChangedNanoseconds: version.sourceStatusChangedNanoseconds, inode: version.sourceInode, mode: version.mode,
            isOffloaded: false, createdNanoseconds: version.createdNanoseconds, finderFlags: version.finderFlags ?? [])
    }
}

/// Goes through the whole library once and compares it with what the backup knows of it.
private struct Look: Sendable {
    var registry: PhotoRegistry
    var incomplete: [RunReport.Omission] = []
    var albums: [PhotoAlbum] = []
    var files: [RelativePath: PhotoSession.File] = [:]
    var excludedItems: Set<String> = []
    /// By their full path, also those that the backup does not have.
    var excludedFiles: [RelativePath: PhotoRegistry.Place] = [:]
    /// Of what is in the library.
    var excludedTotal = ChangePlan.Total()
    /// By item, and empty for one that lacks its original. Without those that the preset leaves out.
    var paths: [String: [RelativePath]] = [:]
    var events: [PhotoArea: [ScanEvent]] = [:]
    /// Items in the folder for hidden photos.
    var apart: Set<String> = []
    /// Items whose identifier in iCloud is not known.
    var unidentified: [String] = []
    /// Copies that are in that folder and should not be, or the other way round, by the path below the area where they belong.
    var moves: [PhotoArea: [RelativePath: Catalog.Entry]] = [:]
    /// Everything that the backup has or gets of XMP files, by the path below the area.
    var sidecars: [PhotoArea: Set<RelativePath>] = [:]
    /// Most of what was there before is gone, and nobody knows why.
    var isOtherLibrary = false
    /// False if nothing may follow from this look.
    var isUsable = false

    /// Those of the own library first.
    private var items: [PhotoItem] = []
    /// The folder below the shared albums, for each item there.
    private var sharedFolders: [String: String] = [:]
    /// What the backup has of all this, by its full path.
    private var known: [RelativePath: Catalog.Entry] = [:]
    /// The part of it that the registry had never heard of.
    private var strangers: [RelativePath: Catalog.Entry] = [:]
    private var folders: Set<RelativePath> = []
    /// Full paths that copies leave for another one.
    private var left: Set<RelativePath> = []
    private var damaged: Set<Catalog.Entry.ID> = []

    init(
        _ library: any PhotoLibrary, _ settings: PhotoSettings, _ old: PhotoRegistry, _ backup: [PhotoArea: KnownSource],
        _ request: PhotoSession.Request, _ job: IOJob
    ) throws {
        registry = old
        try library.requireAccess()
        // Before anything else. What is deleted during the look is found the next time.
        let token = try library.changeToken()
        let deleted = try old.token.flatMap { try library.deletedItems(since: Data($0)) } ?? []
        var ids: Set<String> = []
        try library.items { item in
            try job.checkpoint()
            guard ids.insert(item.id).inserted else { return }
            items.append(item)
            request.progress(items.count)
        }
        // The oldest first, so that it gets the plain name whatever the order of the library is.
        items.sort { ($0.created ?? .distantFuture, $0.id) < ($1.created ?? .distantFuture, $1.id) }
        if settings.albums != .none { albums = try library.albums() }
        let own = ids
        var sharedAlbums: [PhotoAlbum] = []
        if settings.includesShared {
            var shared: [PhotoItem] = []
            sharedAlbums = try library.sharedAlbums { item in
                try job.checkpoint()
                guard ids.insert(item.id).inserted else { return }
                shared.append(item)
                request.progress(items.count + shared.count)
            }
            items += shared.sorted { ($0.created ?? .distantFuture, $0.id) < ($1.created ?? .distantFuture, $1.id) }
            if settings.albums != .none { albums += sharedAlbums }
        }

        let wasPresent = Set(old.photos.lazy.filter { $0.state == .present }.map(\.id))
        let new = items.filter { old[$0.id] == nil }
        // Without a look at the shared albums, nothing is known about what is in them.
        var missing = registry.photos.indices.filter { position in
            let photo = registry.photos[position]
            return !ids.contains(photo.id) && (settings.includesShared || photo.area != .shared)
        }
        // The library was repaired or loaded again. All identifiers are different then, except for those in iCloud.
        var byCloudID: [String: Int] = [:]
        for position in missing { if let id = registry.photos[position].cloudID { byCloudID[id] = position } }
        var cloudIDs: [String: String] = [:], foundAgain: Set<String> = []
        // Asking takes long, so this only does it as long as there is something to find. `identify` does the rest.
        for part in new.map(\.id).chunks(of: 100) {
            guard !byCloudID.isEmpty else { break }
            try job.checkpoint()
            for (id, cloudID) in try library.cloudIdentifiers(of: part) {
                cloudIDs[id] = cloudID
                guard let position = byCloudID.removeValue(forKey: cloudID) else { continue }
                if wasPresent.contains(registry.photos[position].id) { foundAgain.insert(id) }
                registry.change(at: position) { $0.id = id }
            }
        }
        missing.removeAll { ids.contains(registry.photos[$0].id) }
        findFolders(of: sharedAlbums, besides: own)

        // Shared albums say nothing about whose library this is.
        let present = wasPresent.intersection(own).count + foundAgain.intersection(own).count
        // Whoever treats missing photos as deleted has seen a list of them, and not another library.
        let unconfirmed = missing.count { registry.photos[$0].area != .shared && registry.photos[$0].state == .present && !deleted.contains(registry.photos[$0].id) }
        if !own.isEmpty, unconfirmed > present, !request.approval.allowsNewFolder {
            isOtherLibrary = true
            return
        }
        // Without any item, the planner asks whether the source may be empty.
        guard !own.isEmpty || request.approval.allowsEmptySource || !old.photos.contains(where: { $0.area != .shared && $0.state != .deleted })
        else { return }
        isUsable = true
        for position in missing {
            let photo = registry.photos[position]
            let isConfirmed = photo.files.values.contains { request.approval.deletedPhotos.contains($0.fullPath) }
            // Whoever leaves a shared album has deleted nothing, whatever Photos says about it. So only the user can decide.
            if deleted.contains(photo.id) && photo.area != .shared || isConfirmed { registry.setState(.deleted, at: position) } else if photo.state == .present {
                registry.setState(.missing, at: position)
            }
        }
        registry.token = Array(token)

        for area in PhotoArea.allCases {
            for entry in backup[area]?.open ?? [] { known[area.name.appending(entry.path)] = entry }
            damaged.formUnion(backup[area]?.damaged.keys.map(\.self) ?? [])
        }
        let registered = Set(old.photos.flatMap { $0.files.values.flatMap { $0.both.map(\.fullPath) } })
        strangers = known.filter { $0.value.version.kind == .file && !registered.contains($0.key) }
        var names = PhotoNames(old, known: PhotoArea.allCases.flatMap { area in
            ((backup[area]?.open ?? []) + (backup[area]?.retained ?? [])).filter { $0.version.kind == .file }.map { (area, $0.path) }
        }, folders: settings.folders)
        for item in items {
            try job.checkpoint()
            try add(item, cloudIDs[item.id], library, settings, &names)
        }
        addTheRest(settings)
        // Most items of shared albums have none, so only the first run with them asks.
        let isNew = Set(new.map(\.id))
        unidentified = items.lazy.map(\.id).filter { id in registry[id].map { $0.cloudID == nil && ($0.area != .shared || isNew.contains(id)) } ?? false }
    }

    /// An album keeps the folder that its photos have already, also under a new name.
    private mutating func findFolders(of albums: [PhotoAlbum], besides own: Set<String>) {
        var taken = Set(registry.photos.lazy.filter { $0.area == .shared }.map { SearchText.fold(Array($0.folder.utf8)) })
        // In an order that does not depend on names, so that two albums with the same one do not take turns.
        for album in albums.sorted(by: { $0.id < $1.id }) {
            let known = album.items.first { registry[$0]?.area == .shared }.flatMap { registry[$0]?.folder }
            let folder = known ?? PhotoNames.folder(for: album) { taken.insert(SearchText.fold(Array($0.utf8))).inserted }
            for item in album.items where sharedFolders[item] == nil && !own.contains(item) { sharedFolders[item] = folder }
        }
    }

    /// Where a file of this item belongs now.
    private func current(_ place: PhotoRegistry.Place, of item: String) -> PhotoRegistry.Place {
        apart.contains(item) ? place.whenHidden ?? place : place
    }

    /// Finds or chooses the paths of an item and says what they hold now.
    ///
    /// Also for what the preset leaves out. So nobody takes it for deleted, and it has its place should that change.
    private mutating func add(
        _ item: PhotoItem, _ cloudID: String?, _ library: any PhotoLibrary, _ settings: PhotoSettings, _ names: inout PhotoNames
    ) throws {
        let choice = settings.exclusions.choice(for: PhotoTraits(item))
        if settings.separatesHidden, item.isHidden { apart.insert(item.id) }
        if registry[item.id] == nil {
            let album = sharedFolders[item.id], area = album == nil ? PhotoArea.photos : .shared
            let place = names.place(for: item, inShared: album) { path in
                let places = PhotoRegistry.Place(area: area, path: path).both
                guard let copy = places.compactMap({ strangers[$0.fullPath]?.version }).first else { return false }
                return item.files.contains {
                    let facts = item.facts(of: $0)
                    return $0.role.isOriginal && ($0.size == nil ? facts.hasTime(of: copy) : facts.hasSizeAndTime(of: copy))
                }
            }
            registry.add(.init(id: item.id, area: place.area, folder: place.folder, stem: place.stem))
        }
        let position = registry.positions[item.id]!
        registry.setState(.present, at: position)
        if let cloudID, registry.photos[position].cloudID != cloudID { registry.change(at: position) { $0.cloudID = cloudID } }
        let details = try PhotoLists.details(of: item)
        if registry.photos[position].details != details { registry.change(at: position) { $0.details = details } }
        if choice == .everything { excludedItems.insert(item.id) } else { paths[item.id] = [] }
        let keys = PhotoNames.keys(of: item)
        for (key, file) in keys {
            let usual: PhotoRegistry.Place
            if let known = registry.photos[position].files[key] { usual = known } else {
                usual = names.place(for: file, of: registry.photos[position])
                registry.change(at: position) { $0.files[key] = usual }
            }
            let place = current(usual, of: item.id)
            if choice.leavesOut(key) {
                excludedFiles[place.fullPath] = place
                excludedTotal.add(.file, size: file.size ?? 0)
                continue
            }
            let copy = copy(for: place, usual)?.version
            var facts = item.facts(of: file)
            // An original never changes. Whatever else Photos says about it now is no reason to copy it again.
            if let copy, copy.kind == .file, file.role.isOriginal || file.size == nil && facts.hasTime(of: copy) || facts.hasSizeAndTime(of: copy) {
                facts = FileFacts(copy)
            } else {
                // Trouble with one file is no trouble with the library. Copying it will show what is wrong.
                do { facts.isOffloaded = try !library.isLocal(file, of: item.id) } catch PhotoError.missing, PhotoError.failed {}
            }
            files[place.fullPath] = .init(item: item.id, key: key, facts: facts)
            paths[item.id, default: []].append(place.fullPath)
            send(place, .entry(.init(path: place.fullPath, facts: facts)))
        }

        if settings.writesSidecars, choice != .everything, let contents = PhotoSidecar.contents(of: item) {
            let checksum = Checksum.sha256(of: contents)
            for key in keys.lazy.map(\.key) where !choice.leavesOut(key) {
                guard let own = key.sidecar, let usual = registry.photos[position].files[own] ?? registry.photos[position].files[key]?.sidecar else { continue }
                if registry.photos[position].files[own] == nil { registry.change(at: position) { $0.files[own] = usual } }
                let place = current(usual, of: item.id), copy = copy(for: place, usual)?.version
                // Photos does not say when it changed, but only the contents matter.
                let isSame = copy?.kind == .file && copy?.sha256 == checksum
                let facts = isSame ? FileFacts(copy!) : .ofPhoto(size: Int64(contents.count), modified: .now, created: nil)
                files[place.fullPath] = .init(item: item.id, key: own, facts: facts)
                send(place, .entry(.init(path: place.fullPath, facts: facts)))
            }
        }

        // What the backup has from before goes with it, for example an edit that is a file of another type by now.
        let excludedRoles = Set(keys.lazy.map(\.key).filter(choice.leavesOut).map(\.role))
        for (key, usual) in registry.photos[position].files {
            guard choice.leavesOut(key) || excludedRoles.contains(key.owner.role) && !key.owner.role.isOriginal else { continue }
            for place in usual.both where files[place.fullPath] == nil && known[place.fullPath] != nil { excludedFiles[place.fullPath] = place }
        }
        if choice == .everything { return }

        // An item without its original is not backed up, whatever else there is.
        let originals = registry.photos[position].files.filter { $0.key.role.isOriginal }.values
        let missing = incomplete.count
        for usual in originals where usual.both.allSatisfy({ files[$0.fullPath] == nil && known[$0.fullPath] == nil && excludedFiles[$0.fullPath] == nil }) {
            let place = current(usual, of: item.id)
            incomplete.append(.init(item: .init(source: place.area.name, path: place.path), reason: .noOriginal))
        }
        if originals.isEmpty, let path = try? RelativePath(registry.photos[position].folder + "/" + registry.photos[position].stem) {
            incomplete.append(.init(item: .init(source: registry.photos[position].area.name, path: path), reason: .noOriginal))
        }
        if originals.isEmpty || incomplete.count > missing { paths[item.id] = [] }
    }

    /// The copy that a file has already, also if it has to move to this place.
    private mutating func copy(for place: PhotoRegistry.Place, _ usual: PhotoRegistry.Place) -> Catalog.Entry? {
        if let entry = known[place.fullPath] { return entry }
        guard let old = usual.both.compactMap({ known[$0.fullPath] }).first, old.version.kind == .file else { return nil }
        moves[place.area, default: [:]][place.path] = old
        left.insert(place.area.name.appending(old.path))
        // Nothing to go on with elsewhere.
        return damaged.contains(old.id) ? nil : old
    }

    /// Files that are in the backup and not in the library. Only what is really gone may look like it.
    private mutating func addTheRest(_ settings: PhotoSettings) {
        let now = Dictionary(items.map { ($0.id, $0) }) { first, _ in first }
        var gone: Set<RelativePath> = []
        for photo in registry.photos {
            for (key, usual) in photo.files {
                let current = current(usual, of: photo.id).fullPath
                if key.role.isSidecar { for place in usual.both { sidecars[place.area, default: []].insert(place.path) } }
                for path in usual.both.map(\.fullPath) where files[path] == nil && excludedFiles[path] == nil {
                    let isGone = switch photo.state {
                    case .deleted: true
                    case .missing: false
                    // A second copy, once the one in the right place is there.
                    case .present where files[current] != nil: known[current] != nil
                    // The photo is there, so it is the preset that wants no XMP file any more, or there is nothing to say.
                    case .present where key.role.isSidecar && photo.files[key.owner].map { files[self.current($0, of: photo.id).fullPath] != nil } == true: true
                    case .present: !key.owner.role.isOriginal && isEditGone(photo, now[photo.id], key.owner.role)
                    }
                    if isGone { gone.insert(path) }
                }
            }
        }
        for area in PhotoArea.allCases {
            for (path, entry) in known.sorted(by: { $0.key < $1.key }) where path.isInside(area.name) && entry.version.kind == .file {
                guard files[path] == nil, excludedFiles[path] == nil, !gone.contains(path), !left.contains(path) else { continue }
                let place = PhotoRegistry.Place(area: area, path: entry.path)
                if area == .library, PhotoLists.names.contains(entry.path) {
                    if entry.path != PhotoLists.albums || settings.albums != .none {
                        send(place, .entry(.init(path: path, facts: FileFacts(entry.version))))
                    }
                } else {
                    send(place, .skipped(path, .notConfirmed))
                }
            }
        }
        for (path, place) in excludedFiles.sorted(by: { $0.key < $1.key }) {
            // Without a copy, its folders would be empty.
            if known[path] != nil { send(place, .skipped(path, .excluded)) } else { events[place.area, default: []].append(.skipped(path, .excluded)) }
        }
    }

    /// Originals do not go away by themselves. An edit does if the user reverts it, or if it was replaced by a file of
    /// another type. That one has to be in the backup first.
    private func isEditGone(_ photo: PhotoRegistry.Photo, _ item: PhotoItem?, _ role: PhotoRole) -> Bool {
        guard let item, item.files.contains(where: \.role.isOriginal) else { return false }
        let successors = photo.files.filter { $0.key.role == role }.map { current($0.value, of: photo.id).fullPath }.filter { files[$0] != nil }
        if successors.isEmpty { return item.adjusted == nil }
        return successors.contains { known[$0] != nil }
    }

    private mutating func send(_ place: PhotoRegistry.Place, _ event: ScanEvent) {
        for folder in (place.path.parent?.andParents ?? []).reversed() {
            let full = place.area.name.appending(folder)
            guard folders.insert(full).inserted else { continue }
            // Folders have no date in Photos. Theirs is that of the first backup.
            let facts = known[full].map { FileFacts($0.version) } ?? .ofPhoto(size: 0, modified: .now, created: nil, kind: .folder)
            events[place.area, default: []].append(.entry(.init(path: full, facts: facts)))
        }
        events[place.area, default: []].append(event)
    }
}

extension PhotoItem {
    /// As a file of its own. An edit has the date of the edit, which tells when it changes.
    func facts(of file: PhotoFile) -> FileFacts {
        let taken = created ?? added
        return .ofPhoto(size: file.size ?? 0, modified: file.role.isOriginal ? taken : adjusted ?? taken, created: taken)
    }
}

extension FileFacts {
    fileprivate func hasTime(of version: Catalog.Version) -> Bool {
        Self.isSameSourceTime(modifiedNanoseconds, version.modifiedNanoseconds)
    }
}

extension Array {
    fileprivate func chunks(of size: Int) -> [[Element]] {
        stride(from: 0, to: count, by: size).map { Array(self[$0..<Swift.min($0 + size, count)]) }
    }
}
