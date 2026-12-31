import AppKit

/// The app of a service that this run has to wait for.
public struct ClosedApp: Hashable, Sendable {
    public let service: CloudService
    /// When Glider has noticed.
    public let since: Date

    public init(service: CloudService, since: Date) { (self.service, self.since) = (service, since) }
}

/// Whether the app of a service is there, and when to open it.
///
/// Without its app, OneDrive delivers nothing, forgets what was asked for, and macOS releases nothing.
struct CloudAppWatch: Sendable {
    struct Limits: Sendable {
        /// Between two looks.
        var check = Duration.seconds(2)
        /// From the start of the app until it is asked for something. It needs a moment.
        var settling = Duration.seconds(5)
        /// When Glider opens the app, counted from the moment it was gone.
        var openings: [Duration] = [.zero, .seconds(60), .seconds(300)]
        /// After that, the run goes on without the service.
        var waiting = Duration.seconds(20 * 60)
        /// So often may the app quit without delivering anything in between.
        var fruitlessStarts = 5
    }

    enum State: Sendable { case here, closed, givenUp }

    struct Change: Equatable, Sendable {
        var isGone = false
        var isBack = false
        /// Glider should open it now.
        var opens = false
    }

    let limits: Limits
    private(set) var state = State.here
    /// How often the app was closed and came back.
    private(set) var returns = 0
    private(set) var noticed: Date?
    private var closedSince: ContinuousClock.Instant?
    private var runningSince: ContinuousClock.Instant?
    private var opened = 0
    private var fruitless = 0

    init(_ limits: Limits) { self.limits = limits }

    mutating func look(isRunning: Bool, at now: ContinuousClock.Instant = .now) -> Change {
        var change = Change()
        if isRunning {
            guard closedSince != nil else { return change }
            let start = runningSince ?? now
            runningSince = start
            guard now - start >= limits.settling else { return change }
            (closedSince, runningSince, noticed, opened, state) = (nil, nil, nil, 0, .here)
            returns += 1
            change.isBack = true
            return change
        }
        runningSince = nil
        if closedSince == nil {
            (closedSince, noticed, state) = (now, .now, .closed)
            fruitless += 1
            change.isGone = true
        }
        let time = now - closedSince!
        if fruitless > limits.fruitlessStarts || time >= limits.waiting {
            state = .givenUp
        } else if opened < limits.openings.count, time >= limits.openings[opened] {
            opened += 1
            change.opens = true
        }
        return change
    }

    mutating func arrived() { fruitless = 0 }
}

extension CloudAccess {
    public func isAppRunning(for service: CloudService) -> Bool? { nil }
    public func openApp(for service: CloudService, visibly: Bool) {}
}

extension ICloudAccess {
    /// Depends on where the app comes from. The first one was found on the Mac that the measurements were made with.
    private static let apps: [CloudService: [String]] = [.oneDrive: ["com.microsoft.OneDrive-mac", "com.microsoft.OneDrive"]]

    public func isAppRunning(for service: CloudService) -> Bool? {
        guard let ids = Self.apps[service] else { return nil }
        let isRunning = ids.contains { NSRunningApplication.runningApplications(withBundleIdentifier: $0).contains { !$0.isTerminated } }
        return isRunning ? true : Self.place(of: ids) == nil ? nil : false
    }

    public func openApp(for service: CloudService, visibly: Bool) {
        guard let app = Self.apps[service].flatMap(Self.place) else { return }
        let options = NSWorkspace.OpenConfiguration()
        options.activates = visibly
        options.hides = !visibly
        options.addsToRecentItems = false
        // If it does not work, the next look notices.
        NSWorkspace.shared.openApplication(at: app, configuration: options) { _, _ in }
    }

    private static func place(of ids: [String]) -> URL? { ids.lazy.compactMap(NSWorkspace.shared.urlForApplication(withBundleIdentifier:)).first }
}
