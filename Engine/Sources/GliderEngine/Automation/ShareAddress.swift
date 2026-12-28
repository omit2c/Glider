import Foundation
import NetFS

/// Where macOS finds a network share, such as `smb://server.local/backup`. Never holds a user name or a
/// password. Those stay in the keychain.
public struct ShareAddress: Codable, Hashable, Sendable {
    public let text: String

    public var url: URL { URL(string: text)! }
    public var server: String { url.host(percentEncoded: false) ?? "" }

    public init?(_ url: URL) {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: true), parts.scheme?.lowercased() == "smb",
              parts.host?.isEmpty == false, parts.path.count > 1 else { return nil }
        (parts.user, parts.password, parts.query, parts.fragment) = (nil, nil, nil, nil)
        guard let clean = parts.url else { return nil }
        text = clean.absoluteString
    }

    /// The share a folder is on. Nothing for local folders. Can block.
    public init?(of folder: URL) {
        guard let address = try? folder.resourceValues(forKeys: [.volumeURLForRemountingKey]).volumeURLForRemounting else { return nil }
        self.init(address)
    }

    public init(from decoder: any Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let address = URL(string: text).flatMap({ ShareAddress($0) }) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Not the address of a share"))
        }
        self = address
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(text)
    }
}

public enum ShareError: Error, Hashable, Sendable {
    /// No login in the keychain, or the server refuses it. Only the user can solve that.
    case loginNeeded
    /// The server answers, but not with this share.
    case noSuchShare
    case unreachable(status: Int32)

    init(status: Int32) {
        self = switch status {
        // NetFS uses its own numbers besides those of the system. The last one is "canceled by the user", as
        // reported when a login window would be needed but is not allowed.
        case EAUTH, ENEEDAUTH, EACCES, EPERM, ECANCELED, Self.ENETFSPWDNEEDSCHANGE, Self.ENETFSPWDPOLICY,
             Self.ENETFSACCOUNTRESTRICTED, Self.ENETFSNOAUTHMECHSUPP, -128: .loginNeeded
        case ENOENT, ENODEV, Self.ENETFSNOSHARESAVAIL: .noSuchShare
        default: .unreachable(status: status)
        }
    }

    /// `NetFS.h` defines these, but not in a form that Swift can import.
    private static let ENETFSPWDNEEDSCHANGE: Int32 = -5045, ENETFSPWDPOLICY: Int32 = -5046
    private static let ENETFSACCOUNTRESTRICTED: Int32 = -5999, ENETFSNOSHARESAVAIL: Int32 = -5998, ENETFSNOAUTHMECHSUPP: Int32 = -5997
}

public protocol ShareConnecting: Sendable {
    /// Returns where the share is mounted, also if it was already. `asksForLogin` allows a window of macOS.
    func connect(_ share: ShareAddress, asksForLogin: Bool) async throws -> URL
}

/// Lets macOS connect the share with the login from the keychain.
public struct NetFSConnector: ShareConnecting {
    public init() {}

    public func connect(_ share: ShareAddress, asksForLogin: Bool) async throws -> URL {
        let options = NSMutableDictionary(dictionary: [kNAUIOptionKey: asksForLogin ? kNAUIOptionAllowUI : kNAUIOptionNoUI])
        let (results, continuation) = AsyncStream.makeStream(of: (status: Int32, mountPoints: [String]).self)
        var request: AsyncRequestID?
        let started = NetFSMountURLAsync(share.url as CFURL, nil, nil, nil, options, nil, &request, .global()) { status, _, mountPoints in
            continuation.yield((status, mountPoints as? [String] ?? []))
        }
        if started != 0 { continuation.yield((started, [])) }
        for await result in results {
            // The share can have been there before. Its folder is not always called like the share.
            guard result.status == 0 || result.status == EEXIST, let mountPoint = result.mountPoints.first else {
                throw ShareError(status: result.status)
            }
            return URL(filePath: mountPoint, directoryHint: .isDirectory)
        }
        throw CancellationError()
    }
}

extension FolderReference {
    /// The same folder below another mount point, if it exists there. macOS numbers mount points if a name is in
    /// use, so a share can come back in another place. Can block.
    public func moved(to mountPoint: URL) -> FolderReference? {
        let parts = URL(filePath: lastKnownPath).pathComponents
        guard parts.count >= 3, parts[1] == "Volumes" else { return nil }
        let folder = parts.dropFirst(3).reduce(mountPoint) { $0.appending(path: $1, directoryHint: .isDirectory) }
        guard FileManager.default.fileExists(atPath: folder.path) else { return nil }
        return try? FolderReference(to: folder)
    }
}
