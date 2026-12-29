import Foundation
import GliderEngine
import Observation

/// Which folders and files take up the most space in a backup. Reads only the catalog on this Mac.
@MainActor @Observable public final class StorageDetails: Identifiable {
    public let model: PresetModel
    public private(set) var use: StorageUse?
    public private(set) var failure: (any Error)?

    private var matcher: RuleMatcher
    @ObservationIgnored private let app: AppModel

    public init(of model: PresetModel, in app: AppModel) {
        (self.model, self.app) = (model, app)
        matcher = model.preset.matcher(profiles: app.profiles)
    }

    public func load() async {
        // The rules may have changed since this was shown the last time.
        matcher = model.preset.matcher(profiles: app.profiles)
        do { use = try await app.catalog(of: model.preset).storageUse() } catch { failure = error }
    }

    /// The next backup leaves it out already, although its copies still take up space.
    public func isExcluded(_ path: RelativePath, isFolder: Bool) -> Bool { matcher.decision(for: path, isFolder: isFolder) == .exclude }

    /// A whole folder of the preset is taken out in its settings instead.
    public func canExclude(_ path: RelativePath, isFolder: Bool) -> Bool {
        model.preset.photos == nil && path.components.count > 1 && !isExcluded(path, isFolder: isFolder)
    }

    /// Copies that are in the backup stay there.
    public func exclude(_ path: RelativePath) {
        app.exclude(path, in: model)
        matcher = model.preset.matcher(profiles: app.profiles)
    }
}
