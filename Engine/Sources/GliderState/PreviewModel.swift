import Foundation
import GliderEngine
import Observation

/// What a backup would do now. Changes neither the source nor the destination.
@MainActor @Observable public final class PreviewModel: Identifiable {
    public enum Category: Hashable, Sendable, CaseIterable {
        case new, changed, moved, toVerify, toRepair, removed, onlineOnly, excluded, outOfScope, unconfirmed, blocked, unreadable
    }

    public struct Row: Hashable, Sendable, Identifiable {
        public var path: RelativePath
        /// Empty if nobody knows it.
        public var size: Int64?
        public var isFolder: Bool
        public var id: RelativePath { path }
    }

    /// Enough to get an idea. A first backup can have a million.
    public nonisolated static let maximumRows = 1_000

    public struct Result: Sendable {
        public var summary: ChangePlan.Summary
        public var rows: [Category: [Row]]
        public var holds: [PresetModel.Hold]
        public var suggestions: [FolderSuggestion]
        public var isComplete: Bool

        /// Empty for folders.
        public var photos: PhotoCount?

        /// How many items a category has, also those that are not in `rows`.
        public var counts: [Category: Int]
    }

    public let model: PresetModel
    public private(set) var result: Result?
    public private(set) var failure: (any Error)?
    public private(set) var isRunning = false
    /// How far the search for changes is.
    public private(set) var progress = RunProgress()
    /// What the user has confirmed in this preview.
    public private(set) var approvals: [RelativePath: Approval] = [:]

    @ObservationIgnored private let app: AppModel
    @ObservationIgnored private var task: Task<Void, Never>?

    public init(_ model: PresetModel, in app: AppModel, approving hold: PresetModel.Hold? = nil) {
        self.model = model
        self.app = app
        if let hold { approve(hold) }
    }

    /// Starts over, for example after a rule was changed.
    public func start() {
        task?.cancel()
        isRunning = true
        failure = nil
        let previous = task
        task = Task {
            await previous?.value
            do {
                let coordinator = try await app.coordinator(for: app.upToDate(model), nil, approvals: approvals)
                progress = RunProgress()
                let watcher = Task { for await value in coordinator.progress { progress = value } }
                defer { watcher.cancel() }
                let result = try await Self.look(coordinator)
                guard !Task.isCancelled else { return }
                self.result = result
                model.found = result.suggestions
            } catch {
                guard !Task.isCancelled else { return }
                failure = error
                result = nil
            }
            isRunning = false
        }
    }

    public func cancel() {
        task?.cancel()
        isRunning = false
    }

    /// For tests and for whoever has to wait.
    func finish() async { await task?.value }

    public func approve(_ hold: PresetModel.Hold) {
        var approval = approvals[hold.source] ?? Approval()
        approval.affected = max(approval.affected, hold.approval.affected)
        approval.allowsEmptySource = approval.allowsEmptySource || hold.approval.allowsEmptySource
        approval.allowsNewFolder = approval.allowsNewFolder || hold.approval.allowsNewFolder
        approvals[hold.source] = approval
    }

    public func backUpNow() { app.startBackup(model, approvals: approvals) }

    private nonisolated static func look(_ coordinator: RunCoordinator) async throws -> Result {
        let plan = try await coordinator.preview(), photos = coordinator.photos(in: plan)
        var summary = plan.summary
        var rows: [Category: [Row]] = [:], counts: [Category: Int] = [:]
        func add(_ category: Category, _ path: RelativePath, _ size: Int64?, isFolder: Bool) {
            counts[category, default: 0] += 1
            if rows[category, default: []].count < maximumRows { rows[category, default: []].append(Row(path: path, size: size, isFolder: isFolder)) }
        }
        var held: [RelativePath: ChangePlan.Extent] = [:], blocks: [RelativePath: ChangePlan.DeletionBlock] = [:]
        for source in plan.sources {
            if coordinator.isHeld(source) { held[source.name] = source.extent }
            blocks[source.name] = source.deletionBlock
            for item in source.items {
                let category: Category = switch item.change {
                case .new: item.movedFrom == nil ? .new : .moved
                case .changed, .kindChanged: .changed
                case .verifyAtSource: .toVerify
                case .repair: .toRepair
                }
                let path = source.name.appending(item.path), isFolder = item.facts.kind == .folder
                // A folder with another time is nothing to look at.
                if isFolder, item.change == .changed { continue }
                add(category, path, isFolder ? nil : item.facts.size, isFolder: isFolder)
                if item.needsDownload { add(.onlineOnly, path, item.facts.size, isFolder: false) }
            }
            for entry in source.skippedOnline + source.offloadedPackages {
                let isFolder = entry.facts.kind == .folder
                add(.onlineOnly, source.name.appending(entry.path), isFolder ? nil : entry.facts.size, isFolder: isFolder)
            }
            func addCopy(_ category: Category, _ entry: Catalog.Entry) {
                let isFolder = entry.version.kind == .folder
                add(category, source.name.appending(entry.path), isFolder ? nil : entry.version.size, isFolder: isFolder)
            }
            for entry in source.deletions { addCopy(.removed, entry) }
            for item in source.outOfScope {
                // Of photos, every single file is among the excluded ones already. The rest is what Photos does not know any more.
                if photos != nil, item.reason == .skipped(.excluded) {
                    summary.outOfScope.files -= 1
                    summary.outOfScope.bytes -= item.entry.version.size
                } else { addCopy(.outOfScope, item.entry) }
            }
            for entry in source.unconfirmed { addCopy(.unconfirmed, entry) }
            for item in source.blocked { add(.blocked, source.name.appending(item.item.path), item.item.facts.size, isFolder: false) }
            for item in source.skipped where item.reason == .excluded { add(.excluded, source.name.appending(item.path), nil, isFolder: false) }
            for item in source.unreadable { add(.unreadable, item.path.map(source.name.appending) ?? source.name, nil, isFolder: item.path == nil) }
        }
        return Result(
            summary: summary, rows: rows, holds: PresetModel.holds(held, blocks, isPhotos: photos != nil),
            suggestions: plan.suggestions, isComplete: plan.isComplete, photos: photos, counts: counts)
    }
}
