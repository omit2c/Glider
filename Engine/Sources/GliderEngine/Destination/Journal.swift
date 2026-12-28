import CryptoKit
import Foundation
import Synchronization

/// What a run is about to do at the destination, written down before it does it.
///
/// The file `.glider/journal/<run>.jsonl` has one line for each batch of steps before they are carried
/// out, and another one once they are. It is deleted at the end of the run, when the catalog has all
/// results. A journal that is still there belongs to a run that was interrupted.
///
/// Every line starts with its checksum, so a line that was only half written is recognized.
final class Journal: Sendable {
    struct Batch: Codable, Sendable {
        let number: Int
        /// In the order in which they may be carried out one by one.
        let steps: [Step]
    }

    private struct Line: Codable {
        var format: Int?
        var run: UUID?
        /// For a Mac whose catalog does not know the run.
        var mark: RunMark?
        var batch: Batch?
        var done: Int?
    }

    private static let format = 1
    private static let folder = try! RelativePath(".glider/journal")

    private let root: OpenFolder
    private let file: Int32
    private let end = Mutex<off_t>(0)

    /// Starts an empty journal for a run, replacing one it already has.
    init(for run: Catalog.Run, in store: DestinationStore) throws {
        try store.requireClaim()
        root = store.root
        guard mkdirat(root.descriptor, root.cString(Self.folder), 0o755) == 0 || errno == EEXIST else { throw root.error(errno) }
        let path = try Self.path(run.folderName)
        try root.remove(path)
        do { file = try root.createFile(path) } catch is POSIXError {
            throw DestinationError.damaged(path.description)
        }
        try append(Line(format: Self.format, run: run.uuid, mark: RunMark(run)))
    }

    deinit { close(file) }

    /// Returns once this and everything written before it survives a power failure, as far as the
    /// destination can promise that: see `DestinationStore.flush`.
    func begin(_ batch: Batch) throws { try append(Line(batch: batch)) }

    /// Says that every step of the batch has been carried out, and makes that permanent.
    func finish(_ number: Int) throws { try append(Line(done: number)) }

    private func append(_ line: Line) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        let json = try encoder.encode(line)
        let data = Data(Self.checksum(json).utf8) + Data(" ".utf8) + json + Data("\n".utf8)
        try end.withLock { end in
            var written = 0
            try data.withUnsafeBytes { bytes in
                while written < bytes.count {
                    let count = pwrite(file, bytes.baseAddress! + written, bytes.count - written, end + off_t(written))
                    if count >= 0 { written += count } else if errno != EINTR { throw root.error(errno) }
                }
            }
            end += off_t(written)
        }
        if try root.flushVolume(marker: Self.folder) { return }
        guard fcntl(file, F_FULLFSYNC) == 0 else { throw root.error(errno) }
    }

    private static func checksum(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func path(_ run: String) throws -> RelativePath { try folder.appending(Array((run + ".jsonl").utf8)) }

    // MARK: After an interruption

    /// The folder names of all runs that have left a journal.
    static func runs(in store: DestinationStore) throws -> [String] {
        try (store.root.names(in: folder) ?? []).filter { $0.hasSuffix(".jsonl") }.map { String($0.dropLast(6)) }
    }

    static func remove(_ run: String, in store: DestinationStore) throws {
        try store.requireClaim()
        try store.root.remove(path(run))
    }

    /// Reads what an interrupted run has planned.
    ///
    /// The last line may be incomplete. Its batch was never begun, because that needs the whole line. Damage
    /// anywhere else means that someone has changed the file. `skippingDamage` reads around it.
    static func batches(of run: Catalog.Run, in store: DestinationStore, skippingDamage: Bool = false) throws -> [Batch] {
        let path = try path(run.folderName)
        guard let data = try store.root.readAll(path) else { return [] }
        var batches: [Batch] = [], isTorn = false
        for (index, text) in data.split(separator: UInt8(ascii: "\n")).enumerated() {
            guard let line = decode(text) else {
                isTorn = true
                continue
            }
            if isTorn, !skippingDamage { throw DestinationError.damaged(path.description) }
            if index == 0 {
                if let format = line.format, format > Self.format { throw DestinationError.newerFormat(format) }
                guard line.run == run.uuid || skippingDamage else { throw DestinationError.damaged(path.description) }
            }
            if let batch = line.batch { batches.append(batch) }
        }
        return batches
    }

    /// Reads the journal of a run that the catalog does not know, as far as it is readable.
    static func contents(of run: String, in store: DestinationStore) throws -> (mark: RunMark?, batches: [Batch]) {
        let lines = try (store.root.readAll(path(run)) ?? Data()).split(separator: UInt8(ascii: "\n")).compactMap(decode)
        if let format = lines.first?.format, format > Self.format { throw DestinationError.newerFormat(format) }
        return (lines.first?.mark, lines.compactMap(\.batch))
    }

    private static func decode(_ text: Data) -> Line? {
        let parts = text.split(separator: UInt8(ascii: " "), maxSplits: 1)
        guard parts.count == 2, parts[0].elementsEqual(checksum(Data(parts[1])).utf8) else { return nil }
        return try? JSONDecoder().decode(Line.self, from: Data(parts[1]))
    }
}
