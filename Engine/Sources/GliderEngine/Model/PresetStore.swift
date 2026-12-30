import Foundation

public enum PresetError: Error, Hashable, Sendable {
    case newerFormat(Int)
    case damaged(String)
    /// The file exists but could not be read.
    case unreadable(String)
    case invalid([Preset.Problem])
    /// The file belongs to another preset, for example a copy made in Finder.
    case wrongFileName
}

/// Keeps every preset in a JSON file of its own, so that one damaged file does not affect the others.
public struct PresetStore: Sendable {
    public static let format = 8

    public struct Contents: Sendable {
        /// Sorted by name.
        public var presets: [Preset] = []
        /// Files that were left alone.
        public var problems: [(file: URL, error: PresetError)] = []
    }

    private struct Header: Decodable { let format: Int }
    private struct Document: Codable {
        let format: Int
        let preset: Preset
    }

    private let folder: URL

    /// The folder is created with the first preset.
    public init(folder: URL) { self.folder = folder }

    /// Includes files Glider cannot decode.
    public func hasFiles() throws -> Bool { try !presetFiles().isEmpty }

    public func load() throws -> Contents {
        var contents = Contents()
        for file in try presetFiles().sorted(by: { $0.path < $1.path }) {
            do throws(PresetError) {
                contents.presets.append(try stored(in: file))
            } catch {
                contents.problems.append((file, error))
            }
        }
        contents.presets.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return contents
    }

    private func presetFiles() throws -> [URL] {
        do {
            return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "json" }
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
    }

    /// Reads one preset from any place.
    public static func read(_ file: URL) throws(PresetError) -> Preset {
        let data: Data
        do { data = try Data(contentsOf: file) } catch { throw .unreadable(error.localizedDescription) }
        let preset: Preset
        do {
            let format = try JSONDecoder().decode(Header.self, from: data).format
            if format > Self.format { throw PresetError.newerFormat(format) }
            guard format > 0 else { throw PresetError.damaged("format \(format)") }
            preset = try JSONDecoder().decode(Document.self, from: data).preset
        } catch let error as PresetError {
            throw error
        } catch {
            throw .damaged(String(describing: error))
        }
        guard preset.problems.isEmpty else { throw .invalid(preset.problems) }
        return preset
    }

    /// Refuses to replace a file that Glider cannot read.
    public func save(_ preset: Preset) throws {
        let file = file(for: preset.id)
        if FileManager.default.fileExists(atPath: file.path) { _ = try stored(in: file) }
        try Self.write(preset, to: file)
    }

    /// Writes one preset to any place, replacing what is there.
    public static func write(_ preset: Preset, to file: URL) throws {
        guard preset.problems.isEmpty else { throw PresetError.invalid(preset.problems) }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(Document(format: format, preset: preset))
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
    }

    /// Backups at the destination stay.
    public func remove(_ id: Preset.ID) throws {
        try FileManager.default.removeItem(at: file(for: id))
    }

    private func stored(in file: URL) throws(PresetError) -> Preset {
        let preset = try Self.read(file)
        guard file.lastPathComponent == self.file(for: preset.id).lastPathComponent else { throw .wrongFileName }
        return preset
    }

    private func file(for id: Preset.ID) -> URL { folder.appending(path: "\(id.uuidString).json") }
}
