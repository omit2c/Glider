import Foundation

public struct ScanSource: Hashable, Sendable {
    /// The unique folder name of the source at the destination. Every scanned path starts with it.
    public var name: RelativePath
    public var url: URL

    public init(name: RelativePath, url: URL) {
        self.name = name
        self.url = url
    }
}

/// Two sources that would back up the same files twice. The numbers are positions in the checked list.
public struct SourceOverlap: Hashable, Sendable {
    public var outer: Int
    public var inner: Int
    public var isIdentical: Bool

    public init(outer: Int, inner: Int, isIdentical: Bool) {
        self.outer = outer
        self.inner = inner
        self.isIdentical = isIdentical
    }

    /// Compares paths as text without touching the disk, so the caller has to resolve links first.
    /// Letter case and Unicode form are ignored, because they rarely tell two folders apart on macOS.
    public static func find(in sources: [ScanSource]) -> [SourceOverlap] {
        let paths = sources.map { $0.url.standardized.pathComponents.map(looseSpelling) }
        var found: [SourceOverlap] = []
        for first in paths.indices {
            for second in paths.indices.dropFirst(first + 1) {
                if paths[second].starts(with: paths[first]) {
                    found.append(SourceOverlap(outer: first, inner: second, isIdentical: paths[first] == paths[second]))
                } else if paths[first].starts(with: paths[second]) {
                    found.append(SourceOverlap(outer: second, inner: first, isIdentical: false))
                }
            }
        }
        return found
    }
}
