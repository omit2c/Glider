import Foundation
import UniformTypeIdentifiers

/// Recognizes file packages by their extension, without touching the disk. What another app declares
/// as a package counts too, as long as that app is installed.
struct PackageNames {
    private var extensions: [ArraySlice<UInt8>: Bool] = [:]

    mutating func isPackage(_ name: ArraySlice<UInt8>) -> Bool {
        guard let dot = name.lastIndex(of: UInt8(ascii: ".")), dot > name.startIndex else { return false }
        let bytes = name[(dot + 1)...]
        if let known = extensions[bytes] { return known }
        let text = String(decoding: bytes, as: UTF8.self)
        // For an unknown extension, the system makes up a type that conforms to anything.
        let isPackage = UTType.types(tag: text, tagClass: .filenameExtension, conformingTo: .package)
            .contains { !$0.isDynamic }
        extensions[bytes] = isPackage
        return isPackage
    }
}

/// Finds the package that an item of one source belongs to.
struct PackageFinder {
    private let source: ScanSource
    private let matcher: RuleMatcher
    private var names = PackageNames()
    private var folders: [RelativePath: Bool] = [:]

    init(source: ScanSource, matcher: RuleMatcher) {
        self.source = source
        self.matcher = matcher
    }

    /// The outermost package around an item, or the item itself. Returns the full path.
    mutating func package(around path: RelativePath, isFolder: Bool) -> RelativePath? {
        if names.isPackage(Array(source.url.lastPathComponent.utf8)[...]) { return source.name }
        var found: RelativePath?
        var next = isFolder ? path : path.parent
        while let folder = next {
            if names.isPackage(folder.name) {
                let full = source.name.appending(folder)
                if isWhole(full) { found = full }
            }
            next = folder.parent
        }
        return found
    }

    /// A package that is only entered because of an exception is not backed up as a whole. One whose
    /// name is not valid text has no reliable URL to list it again.
    private mutating func isWhole(_ path: RelativePath) -> Bool {
        if let known = folders[path] { return known }
        let isWhole = matcher.decision(for: path, isFolder: true) == .include
            && String(validating: path.bytes, as: UTF8.self) != nil
        folders[path] = isWhole
        return isWhole
    }
}
