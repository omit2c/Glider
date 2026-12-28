/// Sorts the plan of one source into the kinds of work a run has to do, and what it has to leave.
struct Worklist {
    typealias Item = ChangePlan.Item

    struct Amount {
        var files = 0
        var bytes: Int64 = 0
        /// Copies that are replaced or have to make room.
        var affected = 0
        var deletions = 0
        /// Files whose contents have to come from iCloud. Also counted above.
        var downloads = 0
        var downloadBytes: Int64 = 0

        mutating func add(_ item: Item) {
            if item.facts.kind != .folder { files += 1 }
            bytes += item.contentSize
            affected += item.affected
            if item.needsDownload {
                downloads += 1
                downloadBytes += item.contentSize
            }
        }
    }

    /// Something else has to make room for these folders. Parents come before their contents.
    private(set) var clearingFolders: [Item] = []
    /// Parents come before their contents.
    private(set) var newFolders: [Item] = []
    /// Only the catalog has to change.
    private(set) var folderUpdates: [Item] = []
    /// Files and links that are new or changed, and those that have to be compared at the source.
    private(set) var files: [Item] = []
    /// New or changed files whose contents have to come from iCloud first.
    private(set) var downloads: [Item] = []
    /// Contents come before their folder.
    private(set) var deletions: [Catalog.Entry] = []
    /// Packages with any work in them, by their full path. They are planned again on their own.
    private(set) var packages: [RelativePath: Amount] = [:]
    private(set) var omissions: [RunReport.Omission] = []

    private let source: RelativePath

    /// If the source is held, everything that replaces or removes a copy waits for the user. `package`
    /// returns the full path of the package an item belongs to.
    init(
        _ plan: ChangePlan.Source, isHeld: Bool = false,
        package: (RelativePath, _ isFolder: Bool) -> RelativePath? = { _, _ in nil }
    ) {
        source = plan.name
        let source = plan.name
        func isLoose(_ path: RelativePath, _ kind: FileKind, _ item: Item? = nil) -> Bool {
            guard let root = package(path, kind == .folder) else { return true }
            var amount = packages[root] ?? Amount()
            if let item { amount.add(item) }
            packages[root] = amount
            return false
        }

        var leftFolders: Set<RelativePath> = []
        for item in plan.items where isLoose(item.path, item.facts.kind, item) {
            let isFolder = item.facts.kind == .folder
            if let parent = item.path.parent, leftFolders.contains(parent) {
                omit(item.path, .insideOmittedFolder)
            } else if isFolder, item.change == .changed {
                folderUpdates.append(item)
                continue
            } else if isHeld, !item.isPlainlyNew, item.change != .verifyAtSource {
                omit(item.path, .awaitingConfirmation)
                for entry in item.clearFirst where entry.path != item.path && entry.endRun == nil {
                    omit(entry.path, .awaitingConfirmation)
                }
            } else {
                if item.needsDownload {
                    downloads.append(item)
                } else if !isFolder {
                    files.append(item)
                } else if item.clearFirst.isEmpty {
                    newFolders.append(item)
                } else {
                    clearingFolders.append(item)
                }
                continue
            }
            if isFolder { leftFolders.insert(item.path) }
        }

        // A package that is gone as a whole cannot be planned again. There is nothing left to compare.
        let gone = Set(plan.deletions.lazy.filter { $0.version.kind == .folder }.map { source.appending($0.path) })
        for entry in plan.deletions {
            if let root = package(entry.path, entry.version.kind == .folder), !gone.contains(root) {
                packages[root, default: Amount()].deletions += 1
            } else if isHeld {
                omit(entry.path, .awaitingConfirmation)
            } else {
                deletions.append(entry)
            }
        }
        for entry in plan.skippedOnline where isLoose(entry.path, .file) { omit(entry.path, .onlineOnly) }
        for blocked in plan.blocked where isLoose(blocked.item.path, blocked.item.facts.kind) {
            let reason: RunReport.Reason = switch blocked.reason {
            case .sameName(let other): .sameName(as: other)
            case .insideBlockedFolder: .insideOmittedFolder
            case .needsDeletion, .outOfScopeInTheWay: .inTheWay
            }
            omit(blocked.item.path, reason)
        }
        for unreadable in plan.unreadable { omit(unreadable.path, .unreadable(errno: unreadable.errno)) }
    }

    /// True if part of the contents cannot be brought to the state of the source. Publishing only the
    /// rest would leave a package that never existed.
    var isBlocked: Bool { omissions.contains { $0.reason == .inTheWay } }

    /// True if something new exists only in iCloud and must not be fetched.
    var lacksContents: Bool { omissions.contains { $0.reason == .onlineOnly } }

    /// True if copies would be replaced or removed.
    var changesExistingCopies: Bool {
        !deletions.isEmpty || !clearingFolders.isEmpty || (files + downloads).contains { !$0.isPlainlyNew && $0.change != .verifyAtSource }
    }

    private mutating func omit(_ path: RelativePath?, _ reason: RunReport.Reason) {
        omissions.append(.init(item: .init(source: source, path: path), reason: reason))
    }
}

extension ChangePlan.Item {
    /// Nothing at the destination is affected, not even a copy that was kept after a deletion.
    var isPlainlyNew: Bool { change == .new && clearFirst.isEmpty && (previous == nil || facts.kind == .folder) }
    /// How many copies are replaced or have to make room, counted like `ChangePlan.Extent`.
    fileprivate var affected: Int {
        let cleared = clearFirst.count { $0.path != path }
        guard let previous, change != .verifyAtSource else { return cleared }
        return previous.version.kind == .folder && facts.kind == .folder ? cleared : cleared + 1
    }
    var contentSize: Int64 { facts.kind == .file ? facts.size : 0 }
}
