import Darwin
import Foundation
import GliderEngine

/// The one folder a run may write to and delete.
struct RunFolder: Sendable {
    static let prefix = "smb-probe"
    let path: String

    init(in folder: TestFolder) throws {
        path = try folder.makeRunFolder(prefix: Self.prefix).path(percentEncoded: false)
            .trimmingSuffix("/")
    }

    /// For a folder that this program has created before.
    init(existing path: String) { self.path = path }

    /// Deletes this run folder and nothing else. Links are removed, never followed.
    /// Returns how many files were deleted and what could not be deleted.
    func remove(workers: Int = 16) -> (deleted: Int, problems: [String]) {
        var folders = [path]
        var files: [[CChar]] = []
        var problems: [String] = []
        var next = 0
        while next < folders.count {
            let folder = folders[next]
            next += 1
            do {
                for entry in try list(folder) {
                    let child = join(folder, entry.name)
                    var isFolder = false
                    // A network share may list a link as something else, so the listing alone is not trusted.
                    if entry.type != UInt8(DT_REG) {
                        var status = stat()
                        try check(lstat(child, &status), "lstat")
                        isFolder = status.st_mode & S_IFMT == S_IFDIR
                    }
                    if isFolder {
                        folders.append(folder + "/" + String(decoding: entry.name, as: UTF8.self))
                    } else {
                        files.append(child)
                    }
                }
            } catch {
                problems.append("\(error)")
            }
        }
        let all = files
        let found = onThreads(workers) { worker in
            var failed: [String] = []
            for index in stride(from: worker, to: all.count, by: workers) where unlink(all[index]) != 0 {
                failed.append("\(CallError.last("unlink"))")
            }
            return failed
        }.flatMap { $0 }
        problems += found
        for folder in folders.reversed() where rmdir(folder) != 0 {
            problems.append("\(CallError.last("rmdir"))")
        }
        return (all.count - found.count, problems)
    }
}

extension String {
    fileprivate func trimmingSuffix(_ suffix: String) -> String {
        hasSuffix(suffix) ? String(dropLast(suffix.count)) : self
    }
}
