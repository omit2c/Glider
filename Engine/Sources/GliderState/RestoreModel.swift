import Foundation
import GliderEngine
import Observation

/// One restore, from choosing the target to the report.
@MainActor @Observable public final class RestoreModel: Identifiable {
    public enum Step {
        case choosing
        case planning
        /// Shows what would happen. Nothing has been changed yet.
        case confirming(RestorePlan)
        case restoring(Job)
        case done(RestoreReport)
        case failed(any Error)
    }

    public let model: PresetModel
    public let selection: RestoreSelection
    /// For the user, for example the name of a file.
    public let name: String
    public private(set) var step = Step.choosing
    public private(set) var target: RestoreTarget?
    public var choices = RestoreChoices()

    @ObservationIgnored private let app: AppModel
    @ObservationIgnored private var service: RestoreService?
    @ObservationIgnored private var planning: Task<Void, Never>?

    public init(_ selection: RestoreSelection, name: String, of model: PresetModel, in app: AppModel) {
        self.selection = selection
        self.name = name
        self.model = model
        self.app = app
    }

    /// Restores into a new folder inside `folder`, so nothing that is there can be in the way.
    public func plan(newFolderIn folder: URL) {
        let name = Self.freeName(Self.folderName(now: .now), in: folder)
        plan(to: .folder(folder.appending(path: name, directoryHint: .isDirectory)))
    }

    public func planOriginal() {
        planning = Task {
            step = .planning
            let preset = model.preset
            do { try await plan(.original(preset: preset)) } catch { step = .failed(error) }
        }
    }

    private enum Wanted { case target(RestoreTarget), original(preset: Preset) }

    func plan(to target: RestoreTarget) {
        planning = Task {
            step = .planning
            do { try await plan(.target(target)) } catch { step = .failed(error) }
        }
    }

    private func plan(_ wanted: Wanted) async throws {
        let target = switch wanted {
        case .target(let target): target
        case .original(let preset): try await Blocking.run { RestoreTarget.original(of: preset) }
        }
        self.target = target
        let service = try await RestoreService(app.location(of: model))
        self.service = service
        let plan = try await service.plan(selection, to: target)
        guard !Task.isCancelled else { return }
        choices = RestoreChoices()
        step = .confirming(plan)
    }

    func finishPlanning() async { await planning?.value }

    public func goBack() {
        planning?.cancel()
        step = .choosing
    }

    /// Runs next to a backup, which keeps what it replaces.
    public func restore() {
        guard case .confirming(let plan) = step, let service else { return }
        let job = Job(.restore, sleep: app.sleep) { if $0 { service.pause() } else { service.resume() } }
        step = .restoring(job)
        planning = Task { [choices] in
            let report = await job.run(service.progress, service.takeActivity) { await service.restore(plan, choices: choices) }
            step = .done(report)
        }
    }

    /// The new folder, to show it in Finder.
    public var newFolder: URL? { if case .folder(let url) = target { url } else { nil } }

    static func folderName(now: Date) -> String {
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd HH.mm"
        return "Restored " + format.string(from: now)
    }

    static func freeName(_ name: String, in folder: URL) -> String {
        sequence(first: 1) { $0 + 1 }.lazy.map { $0 == 1 ? name : "\(name) \($0)" }
            .first { !FileManager.default.fileExists(atPath: folder.appending(path: $0).path) }!
    }
}
