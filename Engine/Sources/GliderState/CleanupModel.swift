import Foundation
import GliderEngine
import Observation

/// Shows what a cleanup would delete before the user confirms it.
@MainActor @Observable public final class CleanupModel: Identifiable {
    public enum Purpose: Sendable { case excludedFiles, deletedFiles }

    public let model: PresetModel
    public let purpose: Purpose
    public private(set) var plan: CleanupPlan?
    public private(set) var paths: [PreviewModel.Row] = []
    public private(set) var failure: (any Error)?

    @ObservationIgnored private let app: AppModel

    public init(_ purpose: Purpose, of model: PresetModel, in app: AppModel) {
        self.purpose = purpose
        self.model = model
        self.app = app
    }

    public func load() async {
        do {
            let plan = try await app.planCleanup(purpose == .excludedFiles ? app.excludedFiles(of: model) : .deletedFiles, of: model)
            let names = try await app.catalog(of: model.preset).sources().reduce(into: [:]) { $0[$1.id] = try? RelativePath($1.folderName) }
            var seen: Set<RelativePath> = [], rows: [PreviewModel.Row] = []
            for entry in plan.versions where entry.version.kind != .folder {
                guard rows.count < PreviewModel.maximumRows else { break }
                guard let path = names[entry.sourceID]?.appending(entry.path), seen.insert(path).inserted else { continue }
                rows.append(.init(path: path, size: entry.version.size, isFolder: false))
            }
            paths = rows
            self.plan = plan
        } catch { failure = error }
    }

    public func confirm() {
        if let plan { app.startCleanup(plan, of: model) }
    }
}
