import ActivityKit
import Foundation
import GliderEngine
import GliderState
import Observation

/// Shows each running job as a Live Activity in the menu bar.
///
/// macOS only lets an app start one while it has a visible window. A backup that starts in the background gets its
/// Live Activity once the user opens Glider, and keeps it after the window is closed.
@available(macOS 27.3, *)
@MainActor enum LiveActivities {
    private typealias Shown = ActivityKit.Activity<JobAttributes>

    /// Presets whose job has had one, so that it stays away once the user has dismissed it.
    // ponytail: macOS ends it after 8 hours, start another one if backups really take that long.
    private static var started: Set<UUID> = []

    static func follow(_ app: AppModel) async {
        // Left over from a crash.
        await endAll()
        let (changes, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        continuation.yield()
        for await _ in changes {
            // The progress changes several times a second. This also skips jobs that are over right away.
            try? await Task.sleep(for: .seconds(1))
            let jobs = withObservationTracking {
                app.presets.compactMap { model in model.job.map { (JobAttributes(preset: model.id, name: model.preset.name), state($0, model.preset)) } }
            } onChange: { continuation.yield() }
            await show(jobs)
        }
    }

    static var areShown: Bool { !Shown.activities.isEmpty }

    static func endAll() async { await show([]) }

    private static func show(_ jobs: [(attributes: JobAttributes, state: JobAttributes.ContentState)]) async {
        for activity in Shown.activities {
            if let state = jobs.first(where: { $0.attributes.preset == activity.attributes.preset })?.state {
                if activity.content.state != state { await activity.update(ActivityContent(state: state, staleDate: nil)) }
            } else {
                await activity.end(nil, dismissalPolicy: .immediate)
            }
        }
        started.formIntersection(jobs.map(\.attributes.preset))
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        for job in jobs where !started.contains(job.attributes.preset) {
            // Without a window, macOS refuses. The next change tries again.
            guard (try? Shown.request(attributes: job.attributes, content: ActivityContent(state: job.state, staleDate: nil))) != nil else { continue }
            started.insert(job.attributes.preset)
        }
    }

    private static func state(_ job: Job, _ preset: Preset) -> JobAttributes.ContentState {
        JobAttributes.ContentState(
            phase: job.isStopping ? String(localized: "Stopping…") : Texts.phase(job, of: preset),
            percent: job.share.map { Int($0 * 100) },
            timeLeft: job.bottleneck == nil ? job.estimate.remaining.map(Texts.timeLeft) : nil,
            hold: job.bottleneck.map {
                switch $0 {
                case .paused: "pause.fill"
                case .destination: "externaldrive.fill"
                case .space: "internaldrive.fill"
                case .iCloud: preset.cloudServices == [.iCloud] ? "icloud.fill" : "cloud.fill"
                case .download: "arrow.down.circle.fill"
                }
            })
    }
}
