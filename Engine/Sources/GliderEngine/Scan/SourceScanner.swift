import Foundation

/// Lists folders and reads metadata. It never opens a file and never follows a link.
public struct SourceScanner: Sendable {
    static let threadName = "Glider scan"

    private let sources: [ScanSource]
    private let matcher: RuleMatcher
    private let thresholds: SuggestionThresholds
    private let bufferedEvents: Int
    private let prepareThread: @Sendable () -> Void

    /// `prepareThread` runs on the scan thread before anything is read, for settings that apply to
    /// one thread only.
    public init(
        sources: [ScanSource], matcher: RuleMatcher, thresholds: SuggestionThresholds = SuggestionThresholds(),
        bufferedEvents: Int = 1024, prepareThread: @escaping @Sendable () -> Void = {}
    ) {
        self.sources = sources
        self.matcher = matcher
        self.thresholds = thresholds
        self.bufferedEvents = bufferedEvents
        self.prepareThread = prepareThread
    }

    /// Starts at once on a new thread. After a cancellation the stream ends immediately. The thread
    /// ends as soon as the file system call it is in returns.
    public func scan() -> ScanEvents {
        let channel = ScanChannel(capacity: bufferedEvents)
        let thread = Thread { [self] in
            prepareThread()
            var isComplete = true
            for source in sources {
                var walk = SourceWalk(source: source, matcher: matcher, thresholds: thresholds, channel: channel)
                guard walk.run() else { return }
                isComplete = isComplete && walk.isComplete
            }
            _ = channel.send(.finished(isComplete: isComplete))
            channel.finish()
        }
        thread.name = Self.threadName
        thread.start()
        return ScanEvents(channel)
    }
}
