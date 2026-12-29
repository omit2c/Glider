import Foundation
import GliderEngine
import Observation

/// What is in a folder that Glider recommends to exclude.
@MainActor @Observable public final class FolderDetails: Identifiable {
    public enum Failure: Error { case notReadable }

    public let model: PresetModel
    public let path: RelativePath
    /// What the lists are sorted by. A folder that is only conspicuous for its size has its largest folders first.
    public let order: FolderContents.Order
    /// Stays while the folder is read again.
    public private(set) var contents: FolderContents?
    public private(set) var failure: (any Error)?
    public private(set) var isReading = false

    @ObservationIgnored private let app: AppModel
    @ObservationIgnored private var latest = 0

    public init(_ suggestion: FolderSuggestion, of model: PresetModel, in app: AppModel) {
        (path, self.model, self.app) = (suggestion.path, model, app)
        order = suggestion.reasons == [.largeSize] ? .bytes : .files
    }

    /// Reads the folder with the rules as they are now.
    public func load() async {
        latest += 1
        let turn = latest, preset = model.preset
        isReading = true
        defer { if turn == latest { isReading = false } }
        do {
            guard let url = try await Blocking.run({ [path] in preset.url(of: path) }),
                  let new = await FolderContents.read(
                    path, at: url, matcher: preset.matcher(profiles: app.profiles), thresholds: preset.suggestions, order: order)
            else { throw Failure.notReadable }
            guard turn == latest, !Task.isCancelled else { return }
            (contents, failure) = (new, nil)
            if new.isComplete { model.update(new.suggestions, inside: path) }
        } catch {
            guard turn == latest, !Task.isCancelled else { return }
            failure = error
        }
    }

    /// Copies that are in the backup stay there.
    public func exclude(_ rule: Rule.Kind) async {
        app.exclude(rule, in: model)
        await load()
    }
}

extension PresetModel {
    /// Replaces what the last scan has said about a folder and everything in it.
    fileprivate func update(_ suggestions: [FolderSuggestion], inside path: RelativePath) {
        let place = found.firstIndex { $0.path.isInside(path) } ?? found.endIndex
        found.removeAll { $0.path.isInside(path) }
        found.insert(contentsOf: suggestions, at: place)
    }
}
