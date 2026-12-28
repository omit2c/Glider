import Foundation
import GliderEngine
import Synchronization
import Testing
@testable import ICloudProbe

/// Runs the check against `FakeCloud` in a temporary folder.
@Suite(.timeLimit(.minutes(3))) struct ICloudCheckTests {
    private func check(_ prepare: (FakeCloud) -> Void) async throws -> (passed: Bool, lines: [String], isClean: Bool) {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: "check-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let source = base.appending(path: "a/Glider Test"), target = base.appending(path: "b/Glider Test")
        for folder in [source, target] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let cloud = FakeCloud(storage: base.appending(path: "cloud")), lines = Mutex<[String]>([])
        prepare(cloud)
        let passed = try await ICloudCheck.run(in: TestFolder(source), destination: TestFolder(target), cloud: cloud) { line in
            lines.withLock { $0.append(line) }
        }
        let left = try [source, target].flatMap { try FileManager.default.contentsOfDirectory(atPath: $0.path) }
        return (passed, lines.withLock { $0 }, left.isEmpty)
    }

    @Test func passesIfEverythingWorks() async throws {
        let (passed, lines, isClean) = try await check { $0.change { $0.timeShift = 0 } }
        #expect(passed, "\(lines.joined(separator: "\n"))")
        #expect(lines.last?.hasPrefix("RESULT PASS") == true)
        #expect(isClean)
        #expect(!lines.contains { $0.contains(NSTemporaryDirectory()) || $0.contains("/Users/") })
    }

    @Test func failsIfADownloadDoes() async throws {
        let (passed, lines, isClean) = try await check { $0.change { $0.failing = ["online-3.bin"] } }
        #expect(!passed)
        #expect(lines.contains { $0.hasPrefix("FAIL") && $0.contains("downloadFailed") })
        #expect(lines.last?.hasPrefix("RESULT FAIL") == true)
        #expect(isClean)
    }
}
