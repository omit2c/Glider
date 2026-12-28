import GliderEngine
import Testing
@testable import GliderState

@Suite struct EstimateTests {
    private let start = ContinuousClock.now

    private func progress(_ files: Int, _ bytes: Int64, of filesTotal: Int?, _ bytesTotal: Int64?) -> RunProgress {
        RunProgress(phase: .copying, filesDone: files, bytesDone: bytes, filesTotal: filesTotal, bytesTotal: bytesTotal)
    }

    @Test func nothingIsSaidTooEarly() {
        var estimate = Estimate()
        for second in 0...29 { estimate.add(progress(second * 10, 0, of: 1_000, 0), at: start + .seconds(second)) }
        #expect(estimate.filesPerSecond == 10 && estimate.remaining == nil)
        estimate.add(progress(300, 0, of: 1_000, 0), at: start + .seconds(30))
        #expect(estimate.remaining == .seconds(70))
    }

    @Test func theNumberStaysForAWhile() {
        var estimate = Estimate(), shown: [Duration] = []
        for tick in 0...400 {
            // As often as the engine reports.
            let time = Duration.milliseconds(tick * 250)
            estimate.add(progress(tick / 4 * 10 + tick % 3, 0, of: 5_000, 0), at: start + time)
            if let remaining = estimate.remaining, shown.last != remaining { shown.append(remaining) }
        }
        #expect(shown.count == 5, "\(shown)")
        #expect(zip(shown, shown.dropFirst()).allSatisfy { $0 > $1 })
    }

    @Test func largeAmountsDecide() {
        var estimate = Estimate()
        for second in 0...30 { estimate.add(progress(second * 10, Int64(second) * 1_000, of: 500, 1_030_000), at: start + .seconds(second)) }
        #expect(estimate.remaining == .seconds(1_000))
    }

    /// Seen in a real backup: 7,059 days, because the last minute had only tiny files and 23 GB were left.
    @Test func aMinuteOfTinyFilesDoesNotMeanYears() throws {
        var estimate = Estimate(), files = 0, bytes: Int64 = 0
        for second in 0...600 {
            // A minute with large files at 10 MB/s, then only empty ones.
            if second < 60 { bytes += 10_000_000 } else if second % 5 == 0 { files += 4 }
            estimate.add(progress(files, bytes, of: 13_397, 23_150_000_000), at: start + .seconds(second))
        }
        // 38 minutes for the contents, and 4 hours for the files at the speed they had.
        let hours = try #require(estimate.remaining) / .seconds(3_600)
        #expect(hours > 3 && hours < 6, "\(hours)")
    }

    @Test func aPauseIsNoWork() {
        var estimate = Estimate()
        for second in 0...30 { estimate.add(progress(second, 0, of: 100, 0), at: start + .seconds(second)) }
        var paused = progress(30, 0, of: 100, 0)
        paused.isPaused = true
        estimate.add(paused, at: start + .seconds(31))
        #expect(estimate.remaining == nil && estimate.filesPerSecond == nil)
        // Knows at once how long the rest takes.
        estimate.add(progress(30, 0, of: 100, 0), at: start + .seconds(5_000))
        #expect(estimate.remaining == .seconds(70))
    }

    @Test func aSleepingMacIsNotSlow() {
        var estimate = Estimate()
        for second in 0...35 { estimate.add(progress(second, 0, of: 100, 0), at: start + .seconds(second)) }
        for second in 36...60 { estimate.add(progress(second, 0, of: 100, 0), at: start + .seconds(second + 10_000)) }
        #expect(estimate.remaining! < .seconds(80))
    }
}
