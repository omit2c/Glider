import Foundation
import Synchronization

/// Small files in deep folders, some of them in `node_modules`. The same number of files always gives the
/// same names and sizes.
struct TestSet: Sendable {
    static let excludedFolder = "node_modules"
    static let filesPerFolder = 25
    static let deepest = 10

    let count: Int

    /// Of every five folders, three are in `node_modules`. The others form chains of ten levels.
    static func folder(of index: Int) -> String {
        let folder = index / filesPerFolder, position = folder % 5
        if position < 2 {
            let number = folder / 5 * 2 + position
            let levels = (0...number % deepest).map { "level \($0)" }.joined(separator: "/")
            return "project \(number / deepest)/source/\(levels)"
        }
        let number = folder / 5 * 3 + position - 2
        return "project \(number / 15)/\(excludedFolder)/module \(number % 15)"
    }

    static func isExcluded(_ index: Int) -> Bool { index / filesPerFolder % 5 >= 2 }

    /// Files, folders and bytes a run copies.
    func amount(excluding: Bool) -> (files: Int, folders: Int, bytes: Int64) {
        var folders: Set<String> = [], files = 0, bytes: Int64 = 0
        for index in 0..<count where !(excluding && Self.isExcluded(index)) {
            files += 1
            bytes += Int64(SmallFiles.size(of: index))
            guard index % Self.filesPerFolder == 0 else { continue }
            var folder = Self.folder(of: index)
            while !folder.isEmpty, folders.insert(folder).inserted { folder = (folder as NSString).deletingLastPathComponent }
        }
        return (files, folders.count, bytes)
    }

    /// Without contents, the files have their size but take no space, which is enough for a scan.
    func create(at root: String, withContents: Bool, payload: Payload, stop: StopSignal) throws {
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        let next = Atomic(0)
        let folders = (count + Self.filesPerFolder - 1) / Self.filesPerFolder
        let results = onThreads(4) { _ in
            Result {
                while true {
                    let folder = next.add(1, ordering: .relaxed).oldValue
                    guard folder < folders else { return }
                    try stop.check()
                    let first = folder * Self.filesPerFolder
                    let path = root + "/" + Self.folder(of: first)
                    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
                    for index in first..<min(first + Self.filesPerFolder, count) {
                        try Self.createFile(
                            "\(path)/file \(index).dat", size: SmallFiles.size(of: index), seed: index, payload: withContents ? payload : nil)
                    }
                }
            }
        }
        for result in results { try result.get() }
    }

    static func createLargeFiles(_ count: Int, megabytes: Int, at root: String, payload: Payload, stop: StopSignal) throws {
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        for index in 0..<count {
            try stop.check()
            try createFile("\(root)/large \(index).dat", size: megabytes * 1_000_000, seed: index + 1, payload: payload)
        }
    }

    private static func createFile(_ path: String, size: Int, seed: Int, payload: Payload?) throws {
        let file = try check(open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o644), "open")
        defer { close(file) }
        if let payload { try payload.write(size, seed: seed, to: file) } else { try check(ftruncate(file, off_t(size)), "ftruncate") }
    }
}

/// Carries a cancellation to threads that know nothing of tasks.
final class StopSignal: Sendable {
    private let isStopped = Atomic(false)
    func stop() { isStopped.store(true, ordering: .relaxed) }
    func check() throws { if isStopped.load(ordering: .relaxed) { throw CancellationError() } }
}
