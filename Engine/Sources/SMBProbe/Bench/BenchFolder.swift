import Foundation
import GliderEngine

enum BenchError: Error, CustomStringConvertible, Equatable {
    case outsideTestFolder
    case missingFolder
    case foreignContents(String)
    case notEnoughLocalSpace(needed: Int64)
    case runFailed(String)

    var description: String {
        switch self {
        case .outsideTestFolder: "The destination has to be a folder named \"\(TestFolder.requiredName)\" or one inside it."
        case .missingFolder: "The destination does not exist."
        case .foreignContents(let name):
            "The destination contains \"\(name)\", which no probe has created. Choose an empty folder inside \"\(TestFolder.requiredName)\"."
        case .notEnoughLocalSpace(let needed): "The test set needs \(needed.formatted(.byteCount(style: .file))) on the local disk."
        case .runFailed(let reason): "A backup run did not succeed: \(reason)"
        }
    }
}

/// The one folder at the destination that a measurement may write to and delete.
struct BenchFolder: Sendable {
    static let prefix = "bench-"
    /// Shows that this command has created the folder.
    private static let marker = "glider-bench.txt"
    private static let known = [prefix, RunFolder.prefix + "-"]

    let path: String
    /// Everything but the marker.
    var data: URL { URL(filePath: path + "/data", directoryHint: .isDirectory) }

    /// Accepts a folder only if nothing but the leftovers of probes is in it.
    static func check(_ url: URL) throws -> String {
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL
        guard resolved.pathComponents.contains(TestFolder.requiredName) else { throw BenchError.outsideTestFolder }
        let path = resolved.path(percentEncoded: false)
        let folder = path.hasSuffix("/") ? String(path.dropLast()) : path
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder, isDirectory: &isFolder), isFolder.boolValue else { throw BenchError.missingFolder }
        for name in try FileManager.default.contentsOfDirectory(atPath: folder).sorted() {
            guard name == ".DS_Store" || known.contains(where: name.hasPrefix) else { throw BenchError.foreignContents(name) }
        }
        return folder
    }

    init(in folder: String) throws {
        path = folder + "/" + Self.prefix + UUID().uuidString.prefix(8)
        try makeFolder(path)
        try makeFile(path + "/" + Self.marker, "Created by glider-dev bench. Can be deleted.\n")
        try makeFolder(path + "/data")
    }

    private init(path: String) { self.path = path }

    /// What earlier runs have left behind because they were killed.
    static func leftovers(in folder: String) throws -> [BenchFolder] {
        try FileManager.default.contentsOfDirectory(atPath: folder).sorted().filter { $0.hasPrefix(prefix) }
            .map { BenchFolder(path: folder + "/" + $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path + "/" + marker) }
    }

    /// The marker goes last, so that an interrupted removal can be repeated.
    func remove() -> (deleted: Int, problems: [String]) {
        var status = stat()
        var result = (deleted: 0, problems: [String]())
        if lstat(path + "/data", &status) == 0 { result = RunFolder(existing: path + "/data").remove() }
        guard result.problems.isEmpty else { return result }
        if unlink(path + "/" + Self.marker) != 0 { result.problems.append("\(CallError.last("unlink"))") }
        if rmdir(path) != 0 { result.problems.append("\(CallError.last("rmdir"))") }
        return result
    }
}
