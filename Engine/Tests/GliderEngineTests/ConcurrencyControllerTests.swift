import Foundation
import Synchronization
import Testing
@testable import GliderEngine

/// Runs the controller against made-up servers. There is no clock: every sample stands for one second.
@Suite struct ConcurrencyControllerTests {
    /// Repeatable noise.
    private struct Random: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    private struct Server {
        /// Files per second with a number of workers.
        var files: (Int) -> Double
        var fileSize = 18_000.0
        /// Each window of ten seconds is off by up to this share, as measured on the NAS.
        var noise = 0.0
        var random = Random(state: 1)
        private var factor = 1.0, second = 0, rest = 0.0

        init(noise: Double = 0, seed: UInt64 = 1, _ files: @escaping (Int) -> Double) {
            self.files = files
            self.noise = noise
            random = Random(state: seed)
        }

        mutating func sample(_ count: Int) -> ConcurrencyController.Sample {
            if second % 10 == 0 { factor = noise > 0 ? Double.random(in: 1 - noise...1 + noise, using: &random) : 1 }
            second += 1
            rest += files(count) * factor
            let done = Int(rest)
            rest -= Double(done)
            return .init(seconds: 1, files: done, bytes: Int64(Double(done) * fileSize), isSteady: true)
        }
    }

    /// Fits the measured medians for staging and rename: 2.7 files per second with one worker, 7.8 with 4,
    /// 12.4 with 8 and 14.9 with 16.
    private static func measured(_ workers: Int) -> Double { Double(workers) / (0.32 + 0.045 * Double(workers)) }

    private static func small() -> ConcurrencyController { ConcurrencyController(range: 1...16, start: 8) }

    /// Returns the number of workers in every second.
    @discardableResult
    private func run(_ controller: inout ConcurrencyController, _ server: inout Server, minutes: Int) -> [Int] {
        (0..<minutes * 60).map { _ in
            controller.add(server.sample(controller.count))
            return controller.count
        }
    }

    private func changes(_ counts: [Int]) -> Int { zip(counts, counts.dropFirst()).count { $0 != $1 } }

    // MARK: Finding the right number

    @Test func climbsInStepsOfTwoWhileMoreWorkersHelp() {
        var controller = Self.small(), server = Server { Double($0) * 2 }
        let counts = run(&controller, &server, minutes: 40)
        #expect(counts.reduce(into: [8]) { if $0.last != $1 { $0.append($1) } }.prefix(5) == [8, 10, 12, 14, 16])
        #expect(counts.max() == 16)
        // At the limit, it only looks now and then whether fewer would do better.
        #expect(counts.suffix(900).count { $0 == 16 } > 800)
    }

    @Test func goesDownWhereFewerWorkersAreFaster() {
        // A hard disk, for example, that loses time with every jump.
        var controller = Self.small(), server = Server { 40 / Double($0) }
        let counts = run(&controller, &server, minutes: 20)
        #expect(counts.last == 1)
    }

    @Test func staysWhereItIsIfNothingChangesTheSpeed() {
        var controller = Self.small(), server = Server { _ in 12 }
        let counts = run(&controller, &server, minutes: 180)
        #expect(counts.count { $0 == 8 } > counts.count * 9 / 10)
        // The attempts get rare.
        #expect(changes(Array(counts.suffix(3600))) <= 8)
    }

    @Test(arguments: 1...20) func noiseDoesNotMakeItOscillate(_ seed: UInt64) {
        var controller = Self.small(), server = Server(noise: 0.2, seed: seed, Self.measured)
        let counts = run(&controller, &server, minutes: 240)
        #expect(counts.min()! >= 4 && counts.max()! <= 16)
        #expect(changes(counts) < 90)   // out of 1440 windows
        // Never much worse than the best it could have had.
        let average = counts.map(Self.measured).reduce(0, +) / Double(counts.count)
        #expect(average > Self.measured(16) * 0.75)
    }

    @Test(arguments: 1...20) func noiseAloneDoesNotLeadItAstray(_ seed: UInt64) {
        var controller = Self.small(), server = Server(noise: 0.2, seed: seed) { Self.measured(min($0, 8)) }
        let counts = run(&controller, &server, minutes: 240)
        #expect(changes(counts) < 90)
        let average = counts.map { Self.measured(min($0, 8)) }.reduce(0, +) / Double(counts.count)
        #expect(average > Self.measured(8) * 0.85)
    }

    @Test func aSecondLargeFileHasToPayOff() {
        func settled(_ gain: Double) -> Int {
            var controller = ConcurrencyController(range: 1...2, start: 1)
            for _ in 0..<1_800 {
                let speed = controller.count == 2 ? 10e6 * gain : 10e6
                controller.add(.init(seconds: 1, files: 0, bytes: Int64(speed), isSteady: true))
            }
            return controller.count
        }
        #expect(settled(1.02) == 1)   // over the local address
        #expect(settled(1.23) == 2)   // through the VPN tunnel
    }

    @Test func aFasterConnectionIsNoticed() {
        var controller = Self.small(), slow = Server { _ in 12 }, fast = Server { Double($0) * 4 }
        run(&controller, &slow, minutes: 120)
        #expect(run(&controller, &fast, minutes: 5).max() == 16)
        // It may be trying fewer again.
        #expect(controller.count >= 14)
    }

    @Test func aFallIsAnsweredWithFewerWorkers() {
        var controller = Self.small(), good = Server { _ in 12 }, overloaded = Server { 24 / Double($0) }
        run(&controller, &good, minutes: 120)
        #expect(controller.count == 8)
        let counts = run(&controller, &overloaded, minutes: 5)
        #expect(counts.max() == 8)
        #expect(controller.count <= 2)
    }

    // MARK: Limits and errors

    @Test func errorsHalveTheNumberAndItRecovers() {
        var controller = Self.small(), server = Server { Double($0) * 2 }
        controller.connectionFailed()
        #expect(controller.count == 4)
        controller.connectionFailed()
        controller.connectionFailed()
        controller.connectionFailed()
        #expect(controller.count == 1)
        // Not at once, because whatever caused it may still be there.
        #expect(run(&controller, &server, minutes: 1).max() == 1)
        #expect(run(&controller, &server, minutes: 30).max() == 16)
    }

    @Test func whatWasMeasuredBeforeAnErrorDoesNotCount() {
        var controller = Self.small(), server = Server { _ in 12 }
        run(&controller, &server, minutes: 2)
        controller.connectionFailed()
        let after = controller.count
        // Half a window from before and half from now would look like a change.
        #expect(run(&controller, &server, minutes: 1).allSatisfy { $0 == after })
    }

    @Test func aRangeOfOneNeverChanges() {
        var controller = ConcurrencyController(range: 3...3, start: 3), server = Server(noise: 0.5, Self.measured)
        controller.connectionFailed()
        #expect(run(&controller, &server, minutes: 60).allSatisfy { $0 == 3 })
    }

    @Test func theStartIsMovedIntoTheRange() {
        #expect(ConcurrencyController(range: 1...4, start: 8).count == 4)
        #expect(ConcurrencyController(range: 2...4, start: 1).count == 2)
    }

    // MARK: Windows that say nothing

    @Test func timeWithoutEnoughWorkOrInAPauseDoesNotCount() {
        var controller = Self.small(), server = Server { _ in 12 }
        run(&controller, &server, minutes: 60)
        let before = controller
        for second in 0..<3_600 {
            controller.add(.init(seconds: 1, files: second % 5, bytes: 100, isSteady: false))
        }
        #expect(controller.count == before.count)
        // It goes on as if nothing had happened.
        var other = before, copy = server
        #expect(run(&controller, &server, minutes: 60) == run(&other, &copy, minutes: 60))
    }

    @Test func aFewFilesAreNoMeasurement() {
        var controller = Self.small()
        // One file every ten seconds. A window with a single file would be all noise.
        for second in 0..<500 { controller.add(.init(seconds: 1, files: second % 10 == 0 ? 1 : 0, bytes: 0, isSteady: true)) }
        #expect(controller.count == 8)
    }

    @Test(arguments: [500_000.0, 2e6, 10e6, 50e6]) func largerFilesAreNoSlowerServer(_ size: Double) {
        // The link takes 10 MB/s, so far fewer large files arrive, however many workers there are.
        for minute in 50..<60 {
            var controller = Self.small(), small = Server { _ in 12 }, large = Server { _ in min(12, 10e6 / size) }
            large.fileSize = size
            run(&controller, &small, minutes: minute)
            let before = controller.count
            let counts = run(&controller, &large, minutes: 10)
            // One attempt in either direction may be under way, but nothing is kept.
            #expect(counts.allSatisfy { abs($0 - before) <= 2 }, "\(size), \(minute)")
            #expect(controller.count <= 10 && controller.count >= 6, "\(size), \(minute)")
        }
    }

    @Test func aMixThatChangesDuringAnAttemptEndsItWithoutAResult() {
        var controller = Self.small(), small = Server { _ in 12 }
        while controller.count == 8 { controller.add(small.sample(controller.count)) }
        #expect(controller.count == 10)
        // Much more data per second, but only because the files are larger now.
        var large = Server { _ in 3 }
        large.fileSize = 20e6
        while controller.count == 10 { controller.add(large.sample(controller.count)) }
        #expect(controller.count == 8)
    }
}
