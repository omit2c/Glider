import Foundation
import GliderEngine
import Observation

/// What the conditions of a preset ask about.
public struct SystemState: Hashable, Sendable {
    public var hasMainsPower = true
    public var isOnline = true
    public var isWired = false
    /// Empty without Wi-Fi, and also if macOS does not tell.
    public var wifiName: String?
    public var mayReadWiFiName = true

    public init() {}
}

public enum SystemEvent: Hashable, Sendable {
    case launched, woke, networkChanged, powerChanged, volumesChanged, clockChanged
}

/// Starts backups by itself: decides when one is due, waits until its conditions are met and its destination is
/// there, and then puts it in the same queue as a click would.
@MainActor public final class Autopilot {
    /// Why a backup that is due has not started.
    public enum Waiting: Hashable, Sendable {
        case mainsPower, network
        /// macOS does not tell Glider the name of the network.
        case wifiPermission
        case destination, login
        case space(free: Int64, needed: Int64)
    }

    /// Worth a notification.
    public enum Notice: Hashable, Sendable {
        case failed, decision, damaged, filesMissing, login
        /// The destination has been away for a long time.
        case overdue
        /// The destination is full soon.
        case space
    }

    /// Why a backup cannot start without the user in front of the window.
    public enum Refusal: Error, Hashable {
        case removed, noFolders
        /// Glider shows a preview before it copies anything for the first time.
        case neverBackedUp
        case condition(Waiting)
    }

    private struct Record {
        /// A backup should start as soon as it can.
        var isDue = false
        /// Starts that never got to an attempt, for example because the user stopped them right away.
        var handled: Date?
        var retryAt: Date?
        var tries = 0
        /// Unknown until somebody has looked.
        var isThere: Bool?
        /// A wrong password again and again could lock the account, so only the user tries again.
        var needsLogin = false
        var isWorking = false
        var hasNews = false
        var lastNotice: Notice?
        var knowsAboutSpace = false
    }

    nonisolated static let retries: [TimeInterval] = [1, 2, 5, 10, 30, 60].map { $0 * 60 }
    /// A connection that comes and goes does not start a backup each time.
    nonisolated static let pause: TimeInterval = 15 * 60
    nonisolated static let longTime: TimeInterval = 10 * 24 * 3600

    private let app: AppModel
    private let state: () async -> SystemState
    private let notify: (PresetModel, Notice) -> Void
    private let now: () -> Date
    private let calendar: () -> Calendar
    private let usesTimer: Bool
    private var records: [Preset.ID: Record] = [:]
    private var timer: Task<Void, Never>?
    private var isRunning = false

    /// `state` reads the current values. Whoever knows about changes calls `handle`.
    public init(
        _ app: AppModel, state: @escaping () async -> SystemState, notify: @escaping (PresetModel, Notice) -> Void,
        now: @escaping () -> Date = { .now }, calendar: @escaping () -> Calendar = { .current }, usesTimer: Bool = true
    ) {
        self.app = app
        self.state = state
        self.notify = notify
        self.now = now
        self.calendar = calendar
        self.usesTimer = usesTimer
    }

    /// Once the presets are loaded.
    public func start() {
        isRunning = true
        app.changed = { [weak self] in self?.presetsChanged(byUser: $0) }
        app.backupEnded = { [weak self] in self?.ended($0, isAutomatic: $1) }
        handle(.launched)
    }

    /// Before Glider quits, so that nothing new starts.
    public func stop() {
        isRunning = false
        timer?.cancel()
    }

    // MARK: What happens

    public func handle(_ event: SystemEvent) {
        guard isRunning else { return }
        for model in active {
            switch event {
            case .launched:
                if model.preset.automation!.startsAtLaunch { records[model.id, default: Record()].isDue = true }
                look(at: model)
            case .woke, .networkChanged, .volumesChanged:
                // Worth another try right now.
                records[model.id, default: Record()].retryAt = nil
                look(at: model)
            case .powerChanged, .clockChanged: break
            }
        }
        evaluate()
    }

    private func presetsChanged(byUser: Bool) {
        guard isRunning else { return }
        if byUser { for id in records.keys { records[id]!.retryAt = nil } }
        evaluate()
    }

    private func ended(_ model: PresetModel, isAutomatic: Bool) {
        var record = records[model.id] ?? Record()
        switch model.attempt?.outcome {
        case .complete, .omissions:
            (record.tries, record.isThere, record.needsLogin, record.isDue) = (0, true, false, false)
        case .failed:
            if case ShareError.loginNeeded? = model.failure { record.needsLogin = true }
            if Self.isAway(model.failure) { record.isThere = false }
            // The user has seen how a backup ended that they started, and without a schedule nobody would try again.
            if isAutomatic, isActive(model), record.needsLogin || Self.isAway(model.failure) {
                record.isDue = true
                delay(&record)
            }
        case .canceled, nil: break
        }
        records[model.id] = record
        switch model.attempt?.outcome {
        case .failed where record.needsLogin: tell(.login, about: model)
        case .failed where !record.isDue: tell(.failed, about: model)
        case .complete, .omissions:
            if !model.holds.isEmpty { tell(.decision, about: model) } else if model.health.hasNews {
                tell(.damaged, about: model)
            } else if !model.openOmissions.isEmpty {
                tell(.filesMissing, about: model)
            } else { records[model.id]!.lastNotice = nil }
        default: break
        }
        if [.complete, .omissions].contains(model.attempt?.outcome) { tellAboutSpace(model) }
        guard isRunning else { return }
        evaluate()
    }

    /// Several presets often share a drive, and it is full only once.
    private func tellAboutSpace(_ model: PresetModel) {
        let others = app.presets.filter { $0 !== model && app.sharesDestination($0, model) }
        let isKnown = ([model] + others).contains { records[$0.id]?.knowsAboutSpace == true }
        for preset in [model] + others { records[preset.id, default: Record()].knowsAboutSpace = model.spaceWarning != nil }
        if model.spaceWarning != nil, !isKnown { notify(model, .space) }
    }

    /// The user has logged in to the server, or wants to.
    public func connect(_ model: PresetModel) async throws {
        try await app.connect(model, asksForLogin: true)
        records[model.id]?.needsLogin = false
        records[model.id]?.retryAt = nil
        evaluate()
    }

    /// The same news only once, until a backup is complete again.
    private func tell(_ notice: Notice, about model: PresetModel) {
        guard records[model.id, default: Record()].lastNotice != notice else { return }
        records[model.id, default: Record()].lastNotice = notice
        notify(model, notice)
    }

    private static func isAway(_ error: (any Error)?) -> Bool {
        switch error {
        case ShareError.unreachable?, ShareError.noSuchShare?, is IOThreadPoolError, DestinationError.connectionLost?,
             DestinationError.missingDestination?, DestinationError.wrongVolume?: true
        default: false
        }
    }

    private func delay(_ record: inout Record) {
        record.retryAt = now() + Self.retries[min(record.tries, Self.retries.count - 1)]
        record.tries += 1
    }

    // MARK: Deciding

    /// The first backup is always the user's own, after a preview.
    private var active: [PresetModel] {
        app.presets.filter { $0.preset.automation?.hasTrigger == true && $0.hasBackup && !$0.preset.sources.isEmpty }
    }

    /// Goes through all presets, starts what can start, and sleeps until the next time something may be due.
    func evaluate() {
        guard isRunning else { return }
        let active = active, ids = Set(active.map(\.id))
        for model in app.presets where !ids.contains(model.id) {
            (model.waiting, model.nextStart) = (nil, nil)
            records[model.id]?.isDue = false
        }
        for model in active {
            let now = now(), record = records[model.id] ?? Record()
            let last = [model.attempt?.date, record.handled].compactMap(\.self).max()
            let next = model.preset.automation!.nextStart(after: last, now: now, calendar: calendar())
            if let next, next <= now, !model.isBusy { records[model.id, default: Record()].isDue = true }
            let isDue = records[model.id]?.isDue == true
            model.nextStart = isDue ? nil : next
            if !isDue { model.waiting = nil }
            if isDue || record.retryAt.map({ $0 <= now }) == true { work(on: model) }
        }
        setTimer(active)
    }

    private func setTimer(_ active: [PresetModel]) {
        timer?.cancel()
        guard usesTimer else { return }
        let times = active.compactMap(\.nextStart) + active.compactMap { records[$0.id]?.retryAt }
        guard let next = times.filter({ $0 > now() }).min() else { return }
        // Not longer than an hour, should the clock have changed without anybody noticing.
        let delay = min(max(next.timeIntervalSince(now()), 1), 3600)
        timer = Task {
            try? await Task.sleep(for: .seconds(delay), tolerance: .seconds(min(delay / 10, 30)))
            if !Task.isCancelled { evaluate() }
        }
    }

    // MARK: Working on one preset

    private func look(at model: PresetModel) {
        if model.preset.automation!.startsOnConnect { work(on: model) }
    }

    /// One thing at a time for each preset. What comes in meanwhile is dealt with afterwards.
    private func work(on model: PresetModel) {
        guard records[model.id]?.isWorking != true else { return records[model.id]!.hasNews = true }
        records[model.id, default: Record()].isWorking = true
        Task {
            repeat {
                records[model.id]?.hasNews = false
                await find(model)
                await tryToStart(model)
            } while records[model.id]?.hasNews == true && isRunning
            records[model.id]?.isWorking = false
            setTimer(active)
        }
    }

    private func isActive(_ model: PresetModel) -> Bool { isRunning && active.contains { $0 === model } }

    /// Notices that the destination has come back.
    private func find(_ model: PresetModel) async {
        guard isActive(model), !model.isBusy, let record = records[model.id], !record.isDue, model.preset.automation!.startsOnConnect,
              record.retryAt.map({ $0 <= now() }) ?? true else { return }
        var isThere = await app.destinations.isThere(model.preset)
        if !isThere, !record.needsLogin, model.preset.destinationShare != nil, await state().isOnline {
            do {
                try await app.connect(model, asksForLogin: false)
                isThere = true
            } catch ShareError.loginNeeded { needLogin(model) } catch {}
        }
        guard isActive(model), var record = records[model.id] else { return }
        if isThere {
            let last = model.attempt?.date ?? .distantPast
            if record.isThere == false, now().timeIntervalSince(last) >= Self.pause || model.attempt?.outcome == .failed { record.isDue = true }
            (record.tries, record.retryAt) = (0, nil)
        } else if model.preset.destinationShare != nil, !record.needsLogin {
            delay(&record)
        }
        record.isThere = isThere
        records[model.id] = record
    }

    private func needLogin(_ model: PresetModel) {
        records[model.id]?.needsLogin = true
        tell(.login, about: model)
    }

    private func tryToStart(_ model: PresetModel) async {
        guard isActive(model), !model.isBusy, let record = records[model.id], record.isDue else { return }
        if record.needsLogin { return model.waiting = .login }
        if let time = record.retryAt, time > now() { return model.waiting = model.waiting ?? .destination }
        if let condition = await unmetCondition(of: model) { return model.waiting = condition }
        do {
            try await app.connect(model, asksForLogin: false)
        } catch {
            guard isActive(model) else { return }
            if case ShareError.loginNeeded = error {
                needLogin(model)
                model.waiting = .login
            } else {
                model.waiting = .destination
                records[model.id]?.isThere = false
                delay(&records[model.id]!)
                let last = model.runs.first { [.complete, .omissions].contains($0.status) }?.startedAt
                if let last, now().timeIntervalSince(last) > Self.longTime { tell(.overdue, about: model) }
            }
            return
        }
        if let needed = model.preset.automation?.minimumFreeSpace, let free = await app.destinations.space(model.preset)?.free, free < needed {
            guard isActive(model) else { return }
            model.waiting = .space(free: free, needed: needed)
            records[model.id]?.retryAt = now() + Self.retries.last!
            return
        }
        // The user may have started or changed something meanwhile.
        guard isActive(model), !model.isBusy, records[model.id]?.isDue == true else { return }
        model.waiting = nil
        records[model.id]!.isDue = false
        records[model.id]!.retryAt = nil
        records[model.id]!.isThere = true
        records[model.id]!.handled = now()
        app.startBackup(model, isAutomatic: true)
    }

    /// For somebody who is not in front of the window, such as Shortcuts or Siri. Returns false if a backup of this
    /// preset is running or waiting already.
    public func requestBackup(of id: Preset.ID) async throws(Refusal) -> Bool {
        await app.loaded()
        guard let model = app.model(id) else { throw .removed }
        guard !model.preset.sources.isEmpty else { throw .noFolders }
        guard model.hasBackup else { throw .neverBackedUp }
        guard !model.isBusy else { return false }
        if let condition = await unmetCondition(of: model) { throw .condition(condition) }
        guard !model.isBusy else { return false }
        app.startBackup(model, isAutomatic: true)
        return true
    }

    /// A condition that the user may skip for one backup.
    public func unmetCondition(of model: PresetModel) async -> Waiting? {
        guard let automation = model.preset.automation else { return nil }
        let state = await state()
        if automation.needsMainsPower, !state.hasMainsPower { return .mainsPower }
        guard !automation.wifiNetworks.isEmpty, !(state.isWired && automation.allowsWired) else { return nil }
        guard let name = state.wifiName else { return state.mayReadWiFiName ? .network : .wifiPermission }
        return automation.wifiNetworks.contains(name) ? nil : .network
    }

    /// For tests: waits until nothing is going on.
    func settle() async {
        while records.values.contains(where: \.isWorking) || app.isWorking { try? await Task.sleep(for: .milliseconds(2)) }
    }
}
