import Foundation

/// Something is wrong with the file to be backed up. The destination is fine.
public enum SourceError: Error, Hashable {
    case missing(RelativePath)
    /// The file was edited or replaced while it was being copied. Worth another try.
    case changed(RelativePath)
    /// The contents exist only in iCloud.
    case offloaded(RelativePath)
    case failed(RelativePath, errno: Int32)

    init(_ code: Int32, _ path: RelativePath) {
        self = switch code {
        case ENOENT, ENOTDIR: .missing(path)
        case ELOOP: .changed(path)   // the scan saw a file, now there is a link
        case EDEADLK: .offloaded(path)
        default: .failed(path, errno: code)
        }
    }
}

public enum DestinationError: Error, Hashable {
    // Refusals before anything is written
    case missingDestination
    /// The folder is there, but on another volume. Typical for a share that is not mounted.
    case wrongVolume(found: VolumeIdentity)
    case overlapsSource(URL)
    case insideAnotherBackupSet
    /// The folder has contents that Glider did not create.
    case notOwned
    case alreadyABackupSet(UUID)
    case noBackupSet
    case otherBackupSet(UUID)
    case newerFormat(Int)
    /// Names the missing or unreadable part of the backup set.
    case damaged(String)

    // Writer
    case heldByAnotherMac(WriterRecord)
    /// This store has not claimed the backup set, or lost it to a takeover.
    case notTheWriter

    // Problems with one item
    /// Something else has this name, or the name of a folder on the way. Holds the spelling on disk,
    /// which may differ in letter case or Unicode form.
    case nameTaken(DestinationPlace, by: String)
    case nameNotAllowed(DestinationPlace)
    /// A single name or the whole path.
    case nameTooLong(DestinationPlace)
    /// The server would store the item under another name without saying so.
    case nameReserved(DestinationPlace)
    case linkInPath(DestinationPlace)
    case linksNotSupported(DestinationPlace)
    /// Someone else edited, replaced or removed the file. It was left alone.
    case changedOutside(DestinationPlace, found: FoundItem?)
    case failed(DestinationPlace?, errno: Int32)

    // Problems that concern every item
    case full
    /// The volume is gone or does not answer. Nothing can be said about the last step until it is back.
    case connectionLost
}

extension DestinationError {
    /// For the folder the user chose, which has to exist already.
    static func opening(_ code: Int32) -> Self {
        code == ENOENT || code == ENOTDIR ? .missingDestination : .failed(nil, errno: code)
    }
}

/// Metadata a copy does not have. The catalog still knows the dates. Permissions are missing here, because
/// a volume keeps them for all files or for none: see `DestinationStore.losesPermissions`. Finder flags are
/// missing, too, because they are only ever in the catalog.
public enum MetadataLoss: Hashable, Sendable {
    case modificationTime
    case creationTime
    case extendedAttribute(String)
    /// Not even their names could be read.
    case allExtendedAttributes
    /// Names users of one Mac, and could keep Glider from moving the copy. So it is never copied.
    case accessControlList
}
