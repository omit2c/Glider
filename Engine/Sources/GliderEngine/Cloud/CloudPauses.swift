import Foundation

/// iCloud wants fewer requests for a while.
///
/// Apple documents such answers for CloudKit only. Nobody knows whether Photos and iCloud Drive pass them on, so whatever
/// else fails many times in a row leads to a pause, too.
public struct CloudBusy: Error, Hashable, Sendable {
    /// How long iCloud wants to be left alone, if it says so.
    public let retryAfter: Duration?
    /// Domains and codes only.
    public let answer: String

    public init(retryAfter: Duration?, answer: String) {
        self.retryAfter = retryAfter
        self.answer = answer
    }

    /// Looks at the errors behind this one as well. Returns nothing if none of them is about too many requests.
    public init?(_ error: any Error) {
        // As in CloudKit, which is not needed for anything else: `CKErrorRetryAfterKey`, and unavailable, limited or busy.
        let causes = Self.causes(of: error)
        let seconds = causes.compactMap { ($0.userInfo["CKRetryAfter"] as? NSNumber)?.doubleValue }.filter { $0 > 0 }.max()
        guard seconds != nil || causes.contains(where: { $0.domain == "CKErrorDomain" && [6, 7, 23].contains($0.code) }) else { return nil }
        self.init(retryAfter: seconds.map { .seconds(min($0, 86_400)) }, answer: Self.describe(error))
    }

    /// Domains and codes only, because the messages contain paths and names.
    public static func describe(_ error: any Error) -> String {
        causes(of: error).map { "\($0.domain) \($0.code)" }.joined(separator: ", ")
    }

    /// The error itself first.
    private static func causes(of error: any Error) -> [NSError] {
        var found: [NSError] = [], next: NSError? = error as NSError
        while let current = next, found.count < 4 {
            found.append(current)
            next = current.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return found
    }
}

/// When a run may ask iCloud for files.
///
/// If too many files fail in a row, or if iCloud says that it is busy, nobody asks for a while. Then one file at a time
/// finds out whether it works again. The pauses get longer, and only if nothing arrives after the last one, the run stops
/// asking.
struct CloudPauses: Sendable {
    enum Answer: Equatable {
        /// Until the next pause, which gives the round another number.
        case go(round: Int)
        case pause(left: Duration)
        /// Another file is finding out whether iCloud is back.
        case wait(Duration)
        case unavailable
    }

    struct Failure {
        var busy: CloudBusy?
        /// The file was tried several times or for a long time.
        var isFinal = false
        /// It failed in the last backup as well, so it says little about iCloud.
        var isKnown = false
    }

    /// No matter what iCloud says.
    static let longest = Duration.seconds(30 * 60)
    /// So many attempts, and iCloud is still not back.
    private static let attempts = 4

    let delays: [Duration]
    private(set) var round = 0
    private(set) var isGivenUp = false
    private var next = 0
    private var end: ContinuousClock.Instant?
    /// In a row, and since the last pause.
    private var failures = 0
    private var arrivals = 0
    /// From the end of a pause until enough files have arrived.
    private var isRecovering = false
    /// How many are asking in this round.
    private var running = 0

    init(_ delays: [Duration]) { self.delays = delays }

    mutating func ask(at now: ContinuousClock.Instant = .now) -> Answer {
        if isGivenUp { return .unavailable }
        if let end, now < end { return .pause(left: end - now) }
        if isRecovering, running > 0 { return .wait(min(.seconds(1), delays[0] / 30)) }
        running += 1
        return .go(round: round)
    }

    /// The app of the service was away, so nothing before that says anything.
    mutating func reset() {
        round += 1
        (isGivenUp, isRecovering, next, end, failures, arrivals, running) = (false, false, 0, nil, 0, 0, 0)
    }

    /// Whoever got `go` calls this in the end.
    mutating func finished(round: Int) { if round == self.round { running -= 1 } }

    /// `limit` is how many files say something about iCloud and not only about themselves.
    mutating func arrived(limit: Int) {
        failures = 0
        isGivenUp = false
        guard isRecovering else { return }
        arrivals += 1
        if arrivals >= limit { (isRecovering, next) = (false, 0) }
    }

    mutating func failed(_ failure: Failure, round: Int, limit: Int, at now: ContinuousClock.Instant = .now) {
        // It began before the pause, which is the answer to it already.
        guard round == self.round, !isGivenUp else { return }
        failures += 1
        if failure.isKnown, failure.busy == nil {
            if failures >= limit { isGivenUp = true }
            return
        }
        let isStillAway = isRecovering && arrivals == 0 && (failure.isFinal || failures >= Self.attempts)
        guard failure.busy != nil || failures >= limit || isStillAway else { return }
        // As long as something arrives after each pause, it is worth going on.
        guard let delay = next < delays.count ? delays[next] : arrivals > 0 ? delays.last : nil else { return isGivenUp = true }
        next = min(next + 1, delays.count)
        end = now + max(delay, min(failure.busy?.retryAfter ?? .zero, Self.longest))
        self.round += 1
        (failures, arrivals, running, isRecovering) = (0, 0, 0, true)
    }
}
