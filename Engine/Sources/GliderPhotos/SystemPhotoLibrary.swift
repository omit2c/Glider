import CoreLocation
import Foundation
import GliderEngine
import Photos

/// The System Photo Library. Only reads it, because nothing in here asks Photos to change anything.
///
/// Older versions of macOS do not tell how large a file is, and without that nobody knows whether a download fits.
@available(macOS 27, *)
public final class SystemPhotoLibrary: PhotoLibrary {
    /// For trying things out: only this many items, half of them the newest and half of them the oldest.
    private let sample: Int?

    public init(sample: Int? = nil) { self.sample = sample }

    // MARK: Access

    public enum Access: Sendable { case notAsked, denied, limited, full }

    public static var access: Access { access(PHPhotoLibrary.authorizationStatus(for: .readWrite)) }

    /// Makes macOS ask the user if it has never done that. There is no question for reading only.
    @discardableResult public static func requestAccess() async -> Access { access(await PHPhotoLibrary.requestAuthorization(for: .readWrite)) }

    private static func access(_ status: PHAuthorizationStatus) -> Access {
        switch status {
        case .authorized: .full
        case .limited: .limited
        case .notDetermined: .notAsked
        default: .denied
        }
    }

    public func requireAccess() throws {
        guard Self.access == .full else { throw PhotoError.noAccess }
        // It would look empty, for example because the drive with the library is not connected.
        if let reason = PHPhotoLibrary.shared().unavailabilityReason { throw Self.failure(reason) }
    }

    // MARK: Changes

    public func changeToken() throws -> Data {
        try NSKeyedArchiver.archivedData(withRootObject: PHPhotoLibrary.shared().currentChangeToken, requiringSecureCoding: true)
    }

    public func deletedItems(since token: Data) throws -> Set<String>? {
        // Whatever goes wrong here means that Photos does not know, and then nothing counts as deleted.
        guard let token = try? NSKeyedUnarchiver.unarchivedObject(ofClass: PHPersistentChangeToken.self, from: token),
              let changes = try? PHPhotoLibrary.shared().fetchPersistentChanges(since: token) else { return nil }
        var deleted: Set<String> = []
        for change in changes {
            guard let details = try? change.changeDetails(for: .asset) else { return nil }
            deleted.formUnion(details.deletedLocalIdentifiers)
        }
        return deleted
    }

    // MARK: Items

    public func items(_ body: (PhotoItem) throws -> Void) throws {
        for found in sample.map(Self.sample) ?? [PHAsset.fetchAssets(with: Self.options())] {
            for index in 0..<found.count {
                try autoreleasepool { try body(Self.item(found.object(at: index))) }
            }
        }
        // A library that goes away in the meantime must not look like one with fewer photos.
        try requireAccess()
    }

    public func item(_ id: String) throws -> PhotoItem? {
        try autoreleasepool {
            if let asset = Self.asset(id) { return Self.item(asset) }
            try requireAccess()
            return nil
        }
    }

    public func cloudIdentifiers(of ids: [String]) throws -> [String: String] {
        PHPhotoLibrary.shared().cloudIdentifierMappings(forLocalIdentifiers: ids).compactMapValues { try? $0.get().stringValue }
    }

    /// Whoever gets them has to cope with items that are in both parts.
    private static func sample(_ count: Int) -> [PHFetchResult<PHAsset>] {
        [true, false].map { isOldest in
            let options = options()
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: isOldest)]
            options.fetchLimit = max(1, count / 2)
            return PHAsset.fetchAssets(with: options)
        }
    }

    private static func options(_ sources: PHAssetSourceType = .typeUserLibrary) -> PHFetchOptions {
        let options = PHFetchOptions()
        options.includeHiddenAssets = true
        options.includeAllBurstAssets = true
        options.includeAssetSourceTypes = sources
        options.wantsIncrementalChangeDetails = false
        options.prefetchAssetExtendedMetadata = true
        return options
    }

    private static func asset(_ id: String) -> PHAsset? { PHAsset.fetchAssets(withLocalIdentifiers: [id], options: options([.typeUserLibrary, .typeCloudShared])).firstObject }

    private static func item(_ asset: PHAsset) -> PhotoItem {
        var item = PhotoItem(id: asset.localIdentifier, created: asset.creationDate, files: files(of: asset).map(\.file))
        let metadata = asset.extendedMetadata
        item.added = asset.addedDate
        // After reverting an edit, Photos still has a date for it.
        item.adjusted = asset.hasAdjustments ? asset.adjustmentTimestamp : nil
        if #available(macOS 27.3, *), let date = asset.creationDate { item.secondsFromGMT = metadata.timeZone?.secondsFromGMT(for: date) }
        if let place = asset.location?.coordinate, CLLocationCoordinate2DIsValid(place) { (item.latitude, item.longitude) = (place.latitude, place.longitude) }
        item.isFavorite = asset.isFavorite
        item.isHidden = asset.isHidden
        item.isScreenshot = asset.mediaSubtypes.contains(.photoScreenshot)
        item.isUnselectedBurstPhoto = asset.burstIdentifier != nil && !asset.representsBurst && asset.burstSelectionTypes.isEmpty
        if asset.mediaType == .video { item.duration = asset.duration }
        item.caption = metadata.caption.flatMap { $0.isEmpty ? nil : $0 }
        item.keywords = metadata.keywords
        return item
    }

    private static func files(of asset: PHAsset) -> [(file: PhotoFile, resource: PHAssetResource)] {
        var twins: [PhotoFile: Int] = [:]
        return PHAssetResource.assetResources(for: asset).map { resource in
            var file = PhotoFile(role: PhotoRole(rawValue: resource.type.rawValue), name: resource.filename ?? "", size: resource.dataSize.map(Int64.init))
            let twin = twins[file, default: 0]
            twins[file] = twin + 1
            file.twin = twin
            return (file, resource)
        }
    }

    // MARK: Albums

    public func albums() throws -> [PhotoAlbum] {
        var albums: [PhotoAlbum] = []
        func visit(_ found: PHFetchResult<PHCollection>, in folders: [String]) {
            for index in 0..<found.count {
                autoreleasepool {
                    let collection = found.object(at: index), name = collection.localizedTitle ?? ""
                    if let folder = collection as? PHCollectionList {
                        visit(PHCollection.fetchCollections(in: folder, options: nil), in: folders + [name])
                    } else if let album = collection as? PHAssetCollection, album.assetCollectionType == .album, album.assetCollectionSubtype != .albumCloudShared {
                        let members = PHAsset.fetchAssets(in: album, options: Self.options())
                        albums.append(PhotoAlbum(
                            id: album.localIdentifier, name: name, folders: folders, items: (0..<members.count).map { members.object(at: $0).localIdentifier }))
                    }
                }
            }
        }
        visit(PHCollection.fetchTopLevelUserCollections(with: nil), in: [])
        try requireAccess()
        return albums
    }

    public func sharedAlbums(_ body: (PhotoItem) throws -> Void) throws -> [PhotoAlbum] {
        var albums: [PhotoAlbum] = [], left = sample ?? .max
        let found = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumCloudShared, options: nil)
        for index in 0..<found.count {
            let album = found.object(at: index)
            let members = PHAsset.fetchAssets(in: album, options: Self.options(.typeCloudShared))
            var ids: [String] = []
            for index in 0..<min(members.count, left) {
                try autoreleasepool {
                    let item = Self.item(members.object(at: index))
                    ids.append(item.id)
                    try body(item)
                }
            }
            left -= ids.count
            albums.append(PhotoAlbum(id: album.localIdentifier, name: album.localizedTitle ?? "", items: ids, isShared: true))
        }
        try requireAccess()
        return albums
    }

    // MARK: Contents

    /// Photos only tells by handing out the contents, which can take seconds for each file. So this waits for `read`,
    /// which finds out right away if they are not here.
    public func isLocal(_ file: PhotoFile, of item: String) throws -> Bool { true }

    public func read(
        _ file: PhotoFile, of item: String, downloading: Bool, waiting: (Duration) throws -> Void, _ body: (Data) throws -> Void
    ) throws {
        let request: ResourceRequest? = autoreleasepool {
            guard let asset = Self.asset(item) else { return nil }
            return Self.files(of: asset).first { $0.file == file }.map { ResourceRequest($0.resource, downloading: downloading) }
        }
        guard let request else {
            try requireAccess()
            throw PhotoError.missing
        }
        defer { request.end() }
        do { try request.read(waiting: waiting, body) } catch let error as ResourceRequest.Failure {
            throw CloudBusy(error.reason) ?? Self.failure(error.reason)
        }
    }

    private static func failure(_ error: any Error) -> PhotoError {
        let error = error as NSError
        guard error.domain == PHPhotosErrorDomain else { return .failed(CloudBusy.describe(error)) }
        return switch PHPhotosError.Code(rawValue: error.code) {
        case .networkAccessRequired: .onlyInICloud
        case .accessUserDenied, .accessRestricted: .noAccess
        // With what is behind it, because the code of Photos alone says little about iCloud.
        default: .failed(CloudBusy.describe(error).replacing("\(PHPhotosErrorDomain) ", with: "Photos "))
        }
    }
}
