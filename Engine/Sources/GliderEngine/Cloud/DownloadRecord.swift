import CryptoKit
import Foundation

/// The downloads that a run could not release, for the next run on this Mac.
///
/// The user may have opened, edited or downloaded a file again since then, and then it is not up to Glider any
/// more to release it. All of that moves the time of the last status change. So a file only counts if it is exactly
/// as the run has left it. The record lies next to the catalog and never leaves this Mac.
struct DownloadRecord: Codable {
    private struct Entry: Codable {
        let source: RelativePath
        let path: RelativePath
        let facts: FileFacts
        let size: Int64
        let state: Data
    }

    private var entries: [Entry] = []

    /// Leaves out what is not on this Mac. Can block.
    init(_ downloads: [CloudSession.Download], in sources: [ScanSource]) {
        for download in downloads {
            guard let source = sources.first(where: { $0.name == download.item.source }), let path = download.item.path,
                  let state = Self.state(of: download.item.fullPath, download.facts.kind, in: source)
            else { continue }
            entries.append(Entry(source: source.name, path: path, facts: download.facts, size: download.size, state: state))
        }
    }

    /// Everything that nobody has touched since. Can block.
    func untouched(in sources: [ScanSource]) -> [CloudSession.Download] {
        entries.compactMap { entry in
            let item = RunReport.Item(source: entry.source, path: entry.path)
            guard let source = sources.first(where: { $0.name == entry.source }),
                  Self.state(of: item.fullPath, entry.facts.kind, in: source) == entry.state
            else { return nil }
            return .init(item: item, facts: entry.facts, size: entry.size)
        }
    }

    /// Returns nothing for contents that are not here. For a package, everything in it counts.
    private static func state(of path: RelativePath, _ kind: FileKind, in source: ScanSource) -> Data? {
        guard let facts = try? SourceFile.facts(of: path, in: source, kind: kind), !facts.isOffloaded else { return nil }
        var hash = SHA256()
        func add(_ facts: FileFacts) {
            for value in [facts.size, facts.modifiedNanoseconds, facts.statusChangedNanoseconds, Int64(bitPattern: facts.inode), Int64(facts.mode)] {
                withUnsafeBytes(of: value.littleEndian) { hash.update(bufferPointer: $0) }
            }
        }
        add(facts)
        if kind == .folder {
            guard let folder = source.url(of: path)?.path, let names = try? FileManager.default.subpathsOfDirectory(atPath: folder)
            else { return nil }
            for name in names.sorted() {
                var info = stat()
                guard lstat(folder + "/" + name, &info) == 0 else { return nil }
                hash.update(data: Data(name.utf8) + [0])
                add(FileFacts(info, kind: .file))
            }
        }
        return Data(hash.finalize())
    }

    // MARK: File

    /// Without a readable record, the downloads simply stay.
    static func read(_ file: URL) -> DownloadRecord? {
        (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(DownloadRecord.self, from: $0) }
    }

    func write(to file: URL) throws {
        if entries.isEmpty {
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        } else {
            try JSONEncoder().encode(self).write(to: file, options: .atomic)
        }
    }
}
