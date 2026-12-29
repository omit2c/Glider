import Foundation

/// The sources and the destination of a preset as they are found right now. Reading them can block.
struct RunPlaces: Sendable {
    struct Source: Sendable {
        let access: any SourceAccess
        /// Empty if it cannot be opened.
        let identity: SourceIdentity?
        let errno: Int32

        var name: RelativePath { access.name }

        init(_ access: any SourceAccess) {
            self.access = access
            (identity, errno) = access.find()
        }
    }

    let sources: [Source]
    let destination: DestinationAddress

    /// Folders where no destination may be.
    var sourceURLs: [URL] { sources.compactMap(\.access.folder?.url) }

    /// Where the files of a source of a preset come from.
    typealias Opener = @Sendable (Preset.Source) throws -> any SourceAccess

    static let openFolder: Opener = { source in
        try FolderAccess(ScanSource(name: RelativePath(source.folderName), url: source.folder.locate()))
    }

    init(_ preset: Preset, open: Opener = openFolder) throws {
        guard preset.problems.isEmpty else { throw RunFailure.invalidPreset(preset.problems) }
        sources = try preset.sources.map { try Source(open($0)) }
        // The preset compares the last known paths, but folders may have moved since.
        let folders = zip(preset.sources, sources).compactMap { source, found in found.access.folder.map { (id: source.id, folder: $0) } }
        let overlaps = SourceOverlap.find(in: folders.map(\.folder))
        guard overlaps.isEmpty else {
            throw RunFailure.invalidPreset(overlaps.map { .overlap(outer: folders[$0.outer].id, inner: folders[$0.inner].id) })
        }
        let folder = preset.destination.locate()
        destination = try DestinationAddress(
            folder: folder, subfolder: RelativePath(preset.destinationSubfolder ?? preset.suggestedSubfolder),
            volume: preset.destinationVolume ?? VolumeIdentity(of: folder))
    }
}

extension FolderReference {
    /// Falls back to the last known path. Another folder there does no harm: a source is recognized by
    /// its identity and a destination by its volume and backup set.
    public func locate() -> URL {
        var isStale = false
        let found = try? URL(
            resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting], bookmarkDataIsStale: &isStale)
        return found ?? URL(filePath: lastKnownPath, directoryHint: .isDirectory)
    }

    /// A new reference if macOS calls this one stale or the folder has moved. Otherwise nothing. Can block.
    public func refreshed() -> FolderReference? {
        var isStale = false
        guard let found = try? URL(
            resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting], bookmarkDataIsStale: &isStale),
            isStale || found.resolvingSymlinksInPath().path != lastKnownPath
        else { return nil }
        return try? FolderReference(to: found)
    }
}
