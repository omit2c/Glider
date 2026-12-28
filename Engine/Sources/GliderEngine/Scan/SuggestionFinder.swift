/// A folder the user may want to exclude. Until the user agrees, it is backed up as usual.
public struct FolderSuggestion: Hashable, Sendable {
    public enum Reason: Hashable, Sendable { case manyFiles, largeSize, manySmallFiles, deep, buildFolder }

    public var path: RelativePath
    public var reasons: Set<Reason>
    /// Files and links in the whole subtree, without excluded ones.
    public var fileCount: Int
    /// Includes files that exist only in iCloud.
    public var byteCount: Int64
}

public struct SuggestionThresholds: Hashable, Sendable {
    public var files: Int
    public var bytes: Int64
    public var smallFiles: Int
    /// Files up to this size count as small.
    public var smallFileSize: Int64
    /// Folder levels below the suggested folder.
    public var depth: Int
    /// Names of folders that usually contain generated files.
    public var folderNames: Set<String>

    public init(
        files: Int = 10_000, bytes: Int64 = 5_000_000_000, smallFiles: Int = 5_000, smallFileSize: Int64 = 16_384,
        depth: Int = 20, folderNames: Set<String> = Self.buildFolderNames
    ) {
        self.files = files
        self.bytes = bytes
        self.smallFiles = smallFiles
        self.smallFileSize = smallFileSize
        self.depth = depth
        self.folderNames = folderNames
    }

    public static let buildFolderNames = Set(
        [RuleProfile.development, .xcode, .python].flatMap(\.rules).compactMap {
            if case .folderName(let name) = $0.kind { name } else { nil }
        }
    )
}

/// Adds up subtrees while the scanner walks them.
///
/// A folder is judged by what is left after subtracting suggested folders below it. A conspicuous
/// folder therefore does not make its ancestors conspicuous, and sibling order has no influence.
/// Inside a known build folder nothing else is suggested.
struct SuggestionFinder {
    private struct Size {
        var files = 0
        var bytes: Int64 = 0
        var smallFiles = 0
        var depth = 0

        mutating func addFile(size: Int64, isSmall: Bool) {
            files += 1
            bytes += size
            if isSmall { smallFiles += 1 }
        }

        mutating func add(subfolder: Size) {
            files += subfolder.files
            bytes += subfolder.bytes
            smallFiles += subfolder.smallFiles
            depth = max(depth, subfolder.depth + 1)
        }
    }

    private struct Folder {
        let path: RelativePath
        let canBeSuggested: Bool
        let isBuildFolder: Bool
        let isInsideBuildFolder: Bool
        var total = Size()
        var unexplained = Size()
    }

    private let thresholds: SuggestionThresholds
    private let buildFolderNames: Set<ArraySlice<UInt8>>
    private var folders: [Folder] = []

    init(thresholds: SuggestionThresholds) {
        self.thresholds = thresholds
        buildFolderNames = Set(thresholds.folderNames.map { Array($0.utf8)[...] })
    }

    mutating func enter(_ path: RelativePath, canBeSuggested: Bool) {
        let parent = folders.last
        folders.append(Folder(
            path: path, canBeSuggested: canBeSuggested,
            isBuildFolder: canBeSuggested && buildFolderNames.contains(path.name),
            isInsideBuildFolder: parent.map { $0.isBuildFolder || $0.isInsideBuildFolder } ?? false
        ))
    }

    mutating func addFile(size: Int64) {
        guard let last = folders.indices.last else { return }
        let isSmall = size <= thresholds.smallFileSize
        folders[last].total.addFile(size: size, isSmall: isSmall)
        folders[last].unexplained.addFile(size: size, isSmall: isSmall)
    }

    mutating func leave() -> FolderSuggestion? {
        guard var folder = folders.popLast() else { return nil }
        let reasons = reasons(for: folder)
        if !reasons.isEmpty { folder.unexplained = Size() }
        if let parent = folders.indices.last {
            folders[parent].total.add(subfolder: folder.total)
            folders[parent].unexplained.add(subfolder: folder.unexplained)
        }
        guard !reasons.isEmpty else { return nil }
        return FolderSuggestion(
            path: folder.path, reasons: reasons, fileCount: folder.total.files, byteCount: folder.total.bytes
        )
    }

    private func reasons(for folder: Folder) -> Set<FolderSuggestion.Reason> {
        guard folder.canBeSuggested, !folder.isInsideBuildFolder, folder.total.files > 0 else { return [] }
        let size = folder.unexplained
        var reasons: Set<FolderSuggestion.Reason> = []
        if folder.isBuildFolder { reasons.insert(.buildFolder) }
        if size.files >= thresholds.files { reasons.insert(.manyFiles) }
        if size.bytes >= thresholds.bytes { reasons.insert(.largeSize) }
        if size.smallFiles >= thresholds.smallFiles { reasons.insert(.manySmallFiles) }
        if size.depth >= thresholds.depth { reasons.insert(.deep) }
        return reasons
    }
}
