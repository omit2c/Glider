import Foundation

/// The folders of a preset as they are found right now. Reading them can block.
struct RunPlaces: Sendable {
    struct Source: Sendable {
        let scan: ScanSource
        /// Together they tell whether this is still the same folder. Empty if it cannot be opened.
        let identity: (volumeID: String?, rootID: String)?
        let errno: Int32
    }

    let sources: [Source]
    let destination: DestinationAddress

    var sourceURLs: [URL] { sources.map(\.scan.url) }

    init(_ preset: Preset) throws {
        guard preset.problems.isEmpty else { throw RunFailure.invalidPreset(preset.problems) }
        sources = try preset.sources.map { source in
            try Source(ScanSource(name: RelativePath(source.folderName), url: source.folder.locate()))
        }
        // The preset compares the last known paths, but folders may have moved since.
        let overlaps = SourceOverlap.find(in: sources.map(\.scan))
        guard overlaps.isEmpty else {
            throw RunFailure.invalidPreset(overlaps.map {
                .overlap(outer: preset.sources[$0.outer].id, inner: preset.sources[$0.inner].id)
            })
        }
        let folder = preset.destination.locate()
        destination = try DestinationAddress(
            folder: folder, subfolder: RelativePath(preset.destinationSubfolder ?? preset.suggestedSubfolder),
            volume: preset.destinationVolume ?? VolumeIdentity(of: folder))
    }
}

extension RunPlaces.Source {
    init(_ source: ScanSource) {
        scan = source
        let descriptor = open(source.url.path.inSystemForm, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        var info = stat()
        guard descriptor >= 0, fstat(descriptor, &info) == 0 else {
            errno = Darwin.errno
            identity = nil
            if descriptor >= 0 { close(descriptor) }
            return
        }
        defer { close(descriptor) }
        errno = 0
        let volume: String? = switch try? VolumeIdentity(descriptor: descriptor) {
        case .local(let uuid): uuid
        case .network(let share): "share:\(share)"
        case nil: nil
        }
        identity = (volume, String(info.st_ino))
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
