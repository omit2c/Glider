import Foundation
import GliderEngine
import Observation

/// Shows one version from the backup. Its contents come from the destination into a temporary file, which goes
/// as soon as nobody looks at it any more.
@MainActor @Observable public final class QuickLookModel {
    public struct Loading: Hashable, Sendable {
        public var name: String
        public var size: Int64
        /// From 0 to 1.
        public var share = 0.0
    }

    /// The file to show.
    public private(set) var file: URL?
    public private(set) var loading: Loading?

    @ObservationIgnored private let model: PresetModel
    @ObservationIgnored private let app: AppModel
    @ObservationIgnored private var task: Task<Void, Never>?

    /// One folder for each running Glider, so that they do not take away each other's files.
    private nonisolated static let folder = FileManager.default.temporaryDirectory.appending(path: "Glider Quick Look \(getpid())", directoryHint: .isDirectory)

    public init(_ model: PresetModel, in app: AppModel) {
        self.model = model
        self.app = app
    }

    /// Only files. What is left of a folder in the backup can be spread over several places.
    public static func canShow(_ entry: Catalog.Entry) -> Bool { entry.version.kind == .file && entry.location != .removed }

    public func show(_ entry: Catalog.Entry) {
        guard Self.canShow(entry) else { return }
        close()
        let loading = Loading(name: String(decoding: entry.path.bytes.split(separator: UInt8(ascii: "/")).last ?? [], as: UTF8.self), size: entry.version.size)
        self.loading = loading
        task = Task {
            let folder = Self.folder.appending(path: UUID().uuidString, directoryHint: .isDirectory)
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let copy = try await VersionCopy(app.location(of: model))
                let watcher = Task {
                    for await progress in copy.progress where !Task.isCancelled && loading.size > 0 {
                        self.loading?.share = min(1, Double(progress.bytesDone) / Double(loading.size))
                    }
                }
                defer { watcher.cancel() }
                let file = try await copy.write(entry, into: folder)
                try Task.checkCancellation()
                self.file = file
                self.loading = nil
            } catch {
                try? FileManager.default.removeItem(at: folder)
                // Somebody has closed this or looks at something else by now.
                guard !Task.isCancelled else { return }
                self.loading = nil
                app.problem = error
            }
        }
    }

    public func close() {
        task?.cancel()
        task = nil
        loading = nil
        if let file { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        file = nil
    }

    /// Before Glider quits.
    public nonisolated static func removeFiles() { try? FileManager.default.removeItem(at: folder) }

    /// For tests.
    func finish() async { await task?.value }
}
