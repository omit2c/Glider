import Foundation
import GliderEngine
import Observation

/// Which folders and files take up the most space in a backup. Reads only the catalog on this Mac.
@MainActor @Observable public final class StorageDetails: Identifiable {
    public let model: PresetModel
    public private(set) var use: StorageUse?
    public private(set) var failure: (any Error)?

    @ObservationIgnored private let app: AppModel

    public init(of model: PresetModel, in app: AppModel) { (self.model, self.app) = (model, app) }

    public func load() async {
        do { use = try await app.catalog(of: model.preset).storageUse() } catch { failure = error }
    }
}
