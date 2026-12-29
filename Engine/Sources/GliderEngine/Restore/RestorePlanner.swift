import Foundation

/// Finds out which files a selection means and where each of them goes. Reads only the catalog and the
/// target.
struct RestorePlanner {
    let catalog: Catalog
    let selection: RestoreSelection
    let target: RestoreTarget

    private struct Part {
        let source: RelativePath
        /// The path of the selected item with its source, or the source itself.
        let path: RelativePath
        let entries: [Catalog.Entry]
    }

    /// Without conflicts, which take a look at the target.
    func plan() async throws -> RestorePlan {
        let sources = try await catalog.sources()
        let (parts, run) = try await parts(sources)
        guard parts.contains(where: { !$0.entries.isEmpty }) else { throw RestoreError.nothingToRestore }

        var roots: [RestorePlan.Root] = [], units: [RestorePlan.Unit] = []
        for part in parts where !part.entries.isEmpty {
            let strip: Int
            switch target {
            case .folder(let url):
                if roots.isEmpty { roots.append(.init(url: url, mayBeCreated: true)) }
                // Keeps the item's own name, or that of the source for a complete state.
                strip = part.path.components.count - 1
            case .original(let folders):
                guard let url = folders[part.source.description] else {
                    throw RestoreError.missingFolder(source: part.source.description)
                }
                roots.append(.init(url: url, mayBeCreated: false))
                strip = 1
            }
            units += try await self.units(part, root: roots.count - 1, strip: strip, run: run)
        }
        var plan = RestorePlan(roots: roots)
        plan.folders = units.filter { !$0.isPackage && $0.isFolder }.sorted { $0.path < $1.path }
        plan.items = units.filter { $0.isPackage || !$0.isFolder }.sorted { $0.path < $1.path }
        for entry in units.flatMap(\.entries) {
            if entry.isGone { plan.gone.append(entry) } else {
                plan.total.add(entry.version.kind, size: entry.version.size)
            }
        }
        if case .version = selection { return plan }

        let entries = Dictionary(units.flatMap(\.entries).map { ($0.id, $0) }) { first, _ in first }
        for omission in try await catalog.omissions(in: run) {
            let source = sources.first { $0.id == omission.sourceID }?.folderName
            guard parts.contains(where: { $0.source.description == source && $0.source.appending(omission.path).isInside($0.path) })
            else { continue }
            if let entry = omission.fallback.flatMap({ entries[$0] }) {
                plan.substitutes.append(.init(omission: omission, version: entry))
            } else {
                plan.omitted.append(omission)
            }
        }
        return plan
    }

    /// The entries of each source, and the run whose state they show.
    private func parts(_ sources: [Catalog.Source]) async throws -> ([Part], Catalog.Run.ID) {
        switch selection {
        case .state(let run): return (try await complete(sources, at: run), run)
        case .source(let id, let run): return (try await complete(sources.filter { $0.id == id }, at: run), run)
        case .item(let path, let id, let run):
            guard let source = sources.first(where: { $0.id == id }) else { throw RestoreError.nothingToRestore }
            guard try await catalog.finishedRuns().contains(where: { $0.id == run }) else { throw CatalogError.runNotFinished(run) }
            return ([try await part(path, at: run, source)], run)
        case .version(let id):
            guard let entry = try await catalog.entry(id), let source = sources.first(where: { $0.id == entry.sourceID }) else {
                throw RestoreError.nothingToRestore
            }
            // The last run that still had it, whether its state is offered or not.
            let last = if let end = entry.endRun { max(entry.firstRun, end - 1) } else { try await catalog.latestRun()!.id }
            let name = try RelativePath(source.folderName)
            guard entry.version.kind == .folder || package(around: entry.path, in: name) != nil else {
                return ([Part(source: name, path: name.appending(entry.path), entries: [entry])], last)
            }
            return ([try await part(entry.path, at: last, source)], last)
        case .photo(let id, let run):
            guard let entry = try await catalog.entry(id), let source = sources.first(where: { $0.id == entry.sourceID }) else {
                throw RestoreError.nothingToRestore
            }
            let last = if let run { run } else if let end = entry.endRun { max(entry.firstRun, end - 1) } else { try await catalog.latestRun()!.id }
            let name = try RelativePath(source.folderName), path = name.appending(entry.path)
            var parts = [Part(source: name, path: path, entries: [entry])]
            for other in try await catalog.photoFiles(with: path) where other != path {
                guard let source = sources.first(where: { other.isInside(try! RelativePath($0.folderName)) }), let below = other.belowSource else { continue }
                let entries = try await catalog.item(below, at: last, source: source.id)
                try parts.append(Part(source: RelativePath(source.folderName), path: other, entries: entries))
            }
            return (parts, last)
        }
    }

    private func complete(_ sources: [Catalog.Source], at run: Catalog.Run.ID) async throws -> [Part] {
        var parts: [Part] = []
        for source in sources {
            let name = try RelativePath(source.folderName)
            try await parts.append(Part(source: name, path: name, entries: catalog.state(of: run, source: source.id)))
        }
        return parts
    }

    /// A file package is one item, so a file in it stands for all of it.
    private func part(_ path: RelativePath, at run: Catalog.Run.ID, _ source: Catalog.Source) async throws -> Part {
        let name = try RelativePath(source.folderName)
        var path = path
        if let package = package(around: path, in: name), package != name {
            path = try RelativePath(validating: Array(package.bytes.dropFirst(name.bytes.count + 1)))
        }
        return try await Part(source: name, path: name.appending(path), entries: catalog.item(path, at: run, source: source.id))
    }

    /// The outermost package around a path, with the source.
    private func package(around path: RelativePath, in source: RelativePath) -> RelativePath? {
        var finder = Self.finder(source)
        return finder.package(around: path, isFolder: true)
    }

    private static func finder(_ source: RelativePath) -> PackageFinder {
        PackageFinder(
            source: ScanSource(name: source, url: URL(filePath: "/" + source.description)),
            matcher: RuleMatcher(rules: [], exceptions: []))
    }

    private func units(_ part: Part, root: Int, strip: Int, run: Catalog.Run.ID) async throws -> [RestorePlan.Unit] {
        var finder = Self.finder(part.source)
        var units: [RelativePath: RestorePlan.Unit] = [:]
        func unit(_ path: RelativePath, _ entries: [Catalog.Entry], isPackage: Bool = false) -> RestorePlan.Unit {
            .init(id: .init(root: root, path: path), entries: entries, isPackage: isPackage, strip: strip)
        }
        for entry in part.entries {
            let isFolder = entry.version.kind == .folder
            let full = part.source.appending(entry.path)
            if let package = finder.package(around: entry.path, isFolder: isFolder)?.dropping(strip) {
                units[package, default: unit(package, [], isPackage: true)].entries.append(entry)
            } else if let path = full.dropping(strip) {
                units[path] = unit(path, [entry])
            }
        }
        // Every folder on the way is needed, also those above the selected item.
        for path in units.keys.flatMap({ $0.andParents.dropFirst() }) where units[path] == nil {
            units[path] = unit(path, [])
            // Known in the catalog, unless the item stands for one that was omitted.
            guard case .original = target else { continue }
            if let entry = try await catalog.item(path, at: run, source: part.entries[0].sourceID).first(where: { $0.path == path }),
               entry.version.kind == .folder { units[path]!.entries = [entry] }
        }
        return Array(units.values)
    }

    // MARK: Conflicts

    /// Looks at every place that will be needed. Belongs on an `IOThreadPool`.
    static func conflicts(of plan: RestorePlan, checkpoint: () throws -> Void) throws -> [RestorePlan.Conflict] {
        var found: [RestorePlan.Conflict] = []
        for (index, root) in plan.roots.enumerated() {
            guard FileManager.default.fileExists(atPath: root.url.path) else {
                if root.mayBeCreated { continue }
                throw DestinationError.missingDestination
            }
            let descriptor = open(root.url.path.inSystemForm, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            let folder = try OpenFolder(descriptor: descriptor)
            // Nothing can be said about what is in a folder that does not exist or is something else.
            var closed: Set<RelativePath> = []
            for unit in plan.folders + plan.items where unit.id.root == index {
                try checkpoint()
                if let parent = unit.path.parent, closed.contains(parent) {
                    if unit.isFolder { closed.insert(unit.path) }
                    continue
                }
                guard let info = try folder.status(of: unit.path) else {
                    if unit.isFolder { closed.insert(unit.path) }
                    continue
                }
                let kind = FoundItem(info).kind
                if unit.isFolder, !unit.isPackage {
                    if kind == .folder { continue }
                    closed.insert(unit.path)
                }
                try found.append(.init(
                    id: unit.id, url: root.url.appending(path: unit.path.description), existingKind: kind, existingSize: info.st_size,
                    existingModified: Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec)), backup: unit.top, isPackage: unit.isPackage,
                    looksIdentical: unit.entries.allSatisfy { try looksIdentical($0, unit, folder) },
                    canBeReplaced: unit.isPackage || kind != .folder, existing: FileFacts(info, kind: kind ?? .file)))
            }
        }
        return found
    }

    private static func looksIdentical(_ entry: Catalog.Entry, _ unit: RestorePlan.Unit, _ folder: OpenFolder) throws -> Bool {
        guard let info = try folder.status(of: unit.target(of: entry)), let kind = FoundItem(info).kind, kind == entry.version.kind
        else { return false }
        if kind == .folder { return true }
        let facts = FileFacts(info, kind: kind)
        return facts.size == entry.version.size
            && FileFacts.isSameSourceTime(facts.modifiedNanoseconds, entry.version.modifiedNanoseconds)
    }
}

extension RestorePlan.Unit {
    var isFolder: Bool { isPackage || entries.first.map { $0.version.kind == .folder } ?? true }

    /// What stands for the whole unit.
    var top: Catalog.Entry? { isPackage ? entries.min { $0.path < $1.path } : entries.first }
}

extension RelativePath {
    /// Without the first components. Empty if nothing is left.
    func dropping(_ count: Int) -> RelativePath? {
        if count == 0 { return self }
        let rest = components.dropFirst(count)
        return try? RelativePath(validating: Array(rest.joined(separator: [Self.slash])))
    }
}
