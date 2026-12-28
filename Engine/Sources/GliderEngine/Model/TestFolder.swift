import Foundation

/// The only place probes may write to: an existing folder named `Glider Test`.
public struct TestFolder: Sendable {
    public static let requiredName = "Glider Test"
    public let url: URL

    public init(_ url: URL) throws(TestFolderError) {
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        guard resolved.lastPathComponent == Self.requiredName else { throw .wrongName }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDirectory),
              isDirectory.boolValue
        else { throw .missing }
        self.url = resolved
    }

    /// Creates a new, uniquely named subfolder. Probes write only there and remove only that.
    public func makeRunFolder(prefix: String) throws -> URL {
        let folder = url.appending(path: "\(prefix)-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder
    }
}

public enum TestFolderError: Error { case wrongName, missing }
