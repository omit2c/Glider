import Foundation
import GliderEngine
import Observation

/// What one earlier backup has changed. Reads only the catalog on this Mac.
@MainActor @Observable public final class RunDetails: Identifiable {
    public enum Category: Hashable, Sendable, CaseIterable { case new, changed, deleted, missing }

    public struct Result: Sendable {
        public var rows: [Category: [PreviewModel.Row]] = [:]
        /// How many items a category has, also those that are not in `rows`.
        public var counts: [Category: Int] = [:]
        public var totals: [Category: ChangePlan.Total] = [:]
        /// What could not be backed up, see `RunReport.Reason.code`.
        public var reasons: [RelativePath: String] = [:]
    }

    public let model: PresetModel
    public let run: Catalog.Run
    public private(set) var result: Result?
    public private(set) var failure: (any Error)?

    @ObservationIgnored private let app: AppModel

    public init(_ run: Catalog.Run, of model: PresetModel, in app: AppModel) {
        self.run = run
        self.model = model
        self.app = app
    }

    public func load() async {
        do {
            let catalog = try app.catalog(of: model.preset), changes = try await catalog.changes(in: run.id, limit: PreviewModel.maximumRows)
            let folders = try await catalog.sources()
            let names = folders.reduce(into: [:]) { $0[$1.id] = try? RelativePath($1.folderName) }
            var result = Result()
            for (category, kind) in [(Category.new, RunChanges.Kind.added), (.changed, .changed), (.deleted, .deleted)] {
                guard let total = changes.totals[kind] else { continue }
                (result.totals[category], result.counts[category]) = (total, total.count)
                result.rows[category] = changes.entries[kind, default: []].compactMap { entry in
                    let isFolder = entry.version.kind == .folder
                    return names[entry.sourceID].map { .init(path: $0.appending(entry.path), size: isFolder ? nil : entry.version.size, isFolder: isFolder) }
                }
            }
            let sources = Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0.folderName) })
            let missing = try await catalog.omissions(in: run.id).compactMap { OmittedItem($0, sources: sources) }
            if !missing.isEmpty {
                result.counts[.missing] = missing.count
                result.rows[.missing] = missing.prefix(PreviewModel.maximumRows).map { .init(path: $0.path, size: nil, isFolder: false) }
                for item in missing.prefix(PreviewModel.maximumRows) { result.reasons[item.path] = item.code }
            }
            self.result = result
        } catch { failure = error }
    }
}
