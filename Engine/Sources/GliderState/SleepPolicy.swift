import Foundation
import Observation

/// Whether jobs keep an idle Mac from falling asleep. A change also counts for the jobs that are running.
@MainActor @Observable public final class SleepPolicy {
    public enum Mode: String, CaseIterable, Sendable { case always, mainsPower, never }

    public var mode = Mode.always { didSet { update() } }
    /// Whoever watches the power source keeps this up to date.
    public var hasMainsPower = true { didSet { update() } }

    var keepsAwake: Bool {
        switch mode {
        case .always: true
        case .mainsPower: hasMainsPower
        case .never: false
        }
    }

    /// Only those with work to do.
    @ObservationIgnored private var jobs: [Job.ID: Job] = [:]

    public init() {}

    func add(_ job: Job) { jobs[job.id] = job }
    func remove(_ job: Job) { jobs[job.id] = nil }

    private func update() { for job in jobs.values { job.stayAwake() } }
}
