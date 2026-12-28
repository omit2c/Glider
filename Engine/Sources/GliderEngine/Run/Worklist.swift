/// Sorts the plan of one source into what a run can do now and what it has to leave.
///
/// So far only new items are published. Whatever would replace, delete or make room is left.
struct Worklist {
    typealias Item = ChangePlan.Item

    struct Amount {
        var files = 0
        var bytes: Int64 = 0

        mutating func add(_ item: Item) {
            if item.facts.kind != .folder { files += 1 }
            bytes += item.contentSize
        }
    }

    /// Parents come before their contents.
    private(set) var newFolders: [Item] = []
    /// Only the catalog has to change.
    private(set) var folderUpdates: [Item] = []
    /// New files and links, and those that have to be compared at the source.
    private(set) var files: [Item] = []
    /// Packages with any work in them, by their full path. They are planned again on their own.
    private(set) var packages: [RelativePath: Amount] = [:]
    private(set) var omissions: [RunReport.Omission] = []

    private let source: RelativePath

    /// `package` returns the full path of the package an item belongs to.
    init(_ plan: ChangePlan.Source, package: (RelativePath, _ isFolder: Bool) -> RelativePath? = { _, _ in nil }) {
        source = plan.name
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
            } else if item.needsDownload {
                omit(item.path, .onlineOnly)
            } else if isFolder, item.change == .changed {
                folderUpdates.append(item)
                continue
            } else if item.change == .verifyAtSource {
                files.append(item)
            } else if item.isPlainlyNew {
                if isFolder { newFolders.append(item) } else { files.append(item) }
                continue
            } else {
                omit(item.path, .notYetSupported(item.change == .kindChanged ? .changeOfKind : .replacement))
                for entry in item.clearFirst where entry.path != item.path && entry.endRun == nil {
                    omit(entry.path, .notYetSupported(.deletion))
                }
            }
            if isFolder { leftFolders.insert(item.path) }
        }
        for entry in plan.deletions where isLoose(entry.path, entry.version.kind) {
            omit(entry.path, .notYetSupported(.deletion))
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

    /// True if part of the old contents would have to go. Publishing only the rest would leave a
    /// package that never existed.
    var needsMoreThanNewItems: Bool {
        omissions.contains {
            switch $0.reason {
            case .notYetSupported, .inTheWay: true
            default: false
            }
        }
    }

    private mutating func omit(_ path: RelativePath?, _ reason: RunReport.Reason) {
        omissions.append(.init(item: .init(source: source, path: path), reason: reason))
    }
}

extension ChangePlan.Item {
    /// Nothing at the destination is affected, not even a copy that was kept after a deletion.
    var isPlainlyNew: Bool { change == .new && previous == nil && clearFirst.isEmpty }
    var contentSize: Int64 { facts.kind == .file ? facts.size : 0 }
}
