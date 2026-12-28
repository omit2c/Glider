import CryptoKit
import Foundation
import GliderEngine
import Synchronization

/// Whole backup runs with real files from iCloud: download, backup and release, in all three modes.
public enum ICloudCheck {
    /// Works in a new subfolder of `folder` and removes it at the end. The backup goes to a temporary folder,
    /// or to a new subfolder of `destination`, for example on a network share. Returns whether everything
    /// passed. Logs names of its own test files, but no other path.
    public static func run(
        in folder: TestFolder, destination: TestFolder? = nil, log: @escaping @Sendable (String) -> Void
    ) async -> Bool {
        await run(in: folder, destination: destination, cloud: ICloudAccess(), log: log)
    }

    static func run(
        in folder: TestFolder, destination: TestFolder?, cloud: any CloudAccess, log: @escaping @Sendable (String) -> Void
    ) async -> Bool {
        log("INFO macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        let results = Results(log: log)
        let local = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appending(path: "icloud-check-\(UUID().uuidString)")
        var folders: [RunFolder] = []
        do {
            let source = try RunFolder(in: folder)
            folders.append(source)
            log("INFO test files are in \(TestFolder.requiredName)/\(source.url.lastPathComponent)")
            try FileManager.default.createDirectory(at: local.appending(path: "destination"), withIntermediateDirectories: true)
            var target = local.appending(path: "destination")
            if let destination {
                let made = try RunFolder(in: destination)
                folders.append(made)
                target = made.url
            }
            try await Runs(source: source.url, target: target, catalogs: local, cloud: cloud, results: results).all()
        } catch {
            results.fail("check stopped", describe(error))
        }

        for folder in folders {
            do {
                // Emptying an offloaded folder needs its listing, so this thread may fetch it.
                try await Blocking.run("cleanup", timeout: .seconds(120), threadPolicy: MaterializePolicy.on) { try folder.remove() }
            } catch {
                results.fail("cleanup", "please delete \(folder.url.lastPathComponent) by hand: \(describe(error))")
            }
        }
        try? FileManager.default.removeItem(at: local)
        log(results.failed == 0 ? "RESULT PASS, \(results.passed) checks" : "RESULT FAIL, \(results.failed) of \(results.failed + results.passed) checks failed")
        return results.failed == 0
    }

    private final class Results: Sendable {
        private let counts = Mutex((passed: 0, failed: 0))
        let log: @Sendable (String) -> Void
        init(log: @escaping @Sendable (String) -> Void) { self.log = log }

        var passed: Int { counts.withLock { $0.passed } }
        var failed: Int { counts.withLock { $0.failed } }

        func expect(_ isTrue: Bool, _ name: String, _ detail: @autoclosure () -> String = "") {
            if !isTrue { return fail(name, detail()) }
            counts.withLock { $0.passed += 1 }
            log("PASS \(name)")
        }

        func fail(_ name: String, _ detail: String) {
            counts.withLock { $0.failed += 1 }
            log("FAIL \(name)\(detail.isEmpty ? "" : ": \(detail)")")
        }
    }

    private struct Runs {
        let source: URL
        let target: URL
        let catalogs: URL
        let cloud: any CloudAccess
        let results: Results
        private let preset: Preset

        private static let small = (1...6).map { "online-\($0).bin" }
        private static let large = "online-large.bin"
        private static let package = "Package.rtfd"
        private static let local = "local.bin"
        private static let edited = "edited.bin"
        private static let late = "late.bin"
        private static let largeSize = 8 << 20, smallSize = 200 << 10

        init(source: URL, target: URL, catalogs: URL, cloud: any CloudAccess, results: Results) throws {
            self.source = source
            self.target = target
            self.catalogs = catalogs
            self.cloud = cloud
            self.results = results
            func reference(_ url: URL) -> FolderReference { FolderReference(bookmark: Data(), lastKnownPath: url.path) }
            var preset = Preset(
                name: "Check", sources: [.init(folderName: "Source", folder: reference(source))], destination: reference(target),
                strategy: .versioned)
            // Less than all files need together, so the run has to release some before it can fetch the rest.
            preset.downloadBudget = Int64(Self.largeSize + Self.smallSize)
            preset.freeSpaceReserve = 1_000_000_000
            // Decided now, so that every run finds the same backup set.
            preset.destinationSubfolder = preset.suggestedSubfolder
            self.preset = preset
        }

        func all() async throws {
            let online = Self.small + [Self.large]
            var hashes = try await create(online + [Self.local]) { $0 == Self.large ? Self.largeSize : Self.smallSize }
            try await offload(online)
            let store = Mutex(preset)

            // Saving space
            let untouched = try state(Self.local)
            let first = await run(store)
            report("first run", first)
            results.expect(first.downloaded.files == online.count, "every online file was downloaded", "\(first.downloaded.files) of \(online.count)")
            results.expect(first.released.files == online.count, "every downloaded file was released", "\(first.released.files) of \(online.count)")
            // Released too early, macOS would fetch them again within two seconds.
            if cloud is ICloudAccess { try await Task.sleep(for: .seconds(6)) }
            try expectOffloaded(online, true, "downloaded files are only in iCloud again")
            results.expect(try state(Self.local) == untouched, "a file that was local is untouched")
            try expectCopies(hashes, "the backup has the right contents")
            // Every later step would fail for the same reason.
            guard first.status == .complete else { throw ProbeError.failed("the other steps need a complete first run") }

            let second = await run(store)
            report("second run", second)
            results.expect(second.copied.count == 0 && second.downloaded.files == 0, "the second run copies and downloads nothing")
            results.expect(second.planned.toVerify.count == 0, "the second run compares no contents", "\(second.planned.toVerify.count) files")

            // An edit right before the release
            hashes.merge(try await create([Self.edited]) { _ in Self.smallSize }) { $1 }
            try await offload([Self.edited])
            let edited = source.appending(path: Self.edited)
            let third = await run(store) { point in
                guard case .releasing = point else { return }
                let file = try FileHandle(forWritingTo: edited)
                try file.seekToEnd()
                try file.write(contentsOf: Data("edited".utf8))
                try file.close()
            }
            report("run with an edit", third)
            try expectOffloaded([Self.edited], false, "a file edited after its backup stays on this Mac")
            let size = try state(Self.edited).size
            results.expect(size == Self.smallSize + 6, "the edit is still there", "\(size) bytes")
            results.expect(third.keptDownloads.values.contains(.sourceChanged), "the report names the file", "\(third.keptDownloads.values)")

            // The other modes
            hashes.merge(try await create([Self.late]) { _ in Self.smallSize }) { $1 }
            hashes[Self.edited] = nil
            try await offload([Self.late])
            store.withLock { $0.cloudMode = .localOnly }
            let fourth = await run(store)
            results.expect(fourth.downloaded.files == 0 && fourth.omissions.map(\.reason) == [.onlineOnly], "local files only: the online file is left out")
            try expectOffloaded([Self.late], true, "local files only: nothing was downloaded")
            store.withLock { $0.cloudMode = .keepLocal }
            let fifth = await run(store)
            report("keep local", fifth)
            try expectOffloaded([Self.late], false, "keep local: the downloaded file stays")
            try expectCopies(hashes, "the backup has the right contents at the end")

            store.withLock { $0.cloudMode = .saveSpace }
            do { try await packageRuns(store) } catch { results.fail("package", describe(error)) }
        }

        /// iCloud treats a package as one item, which it fetches and releases as a whole.
        private func packageRuns(_ store: borrowing Mutex<Preset>) async throws {
            let package = source.appending(path: Self.package), isReal = cloud is ICloudAccess
            func add(_ names: [String]) async throws -> [String: String] {
                var hashes: [String: String] = [:]
                for name in names.map({ "\(Self.package)/\($0)" }) {
                    let folder = source.appending(path: name).deletingLastPathComponent()
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    hashes[name] = try TestFile.create(name, size: Self.smallSize, in: source).hash
                }
                // Only the folder of a package ever counts as uploaded, and at first with its old contents.
                if isReal { try await Task.sleep(for: .seconds(3)) }
                try await waitForUpload(of: [Self.package])
                try await offload([Self.package])
                return hashes
            }

            var hashes = try await add(["a.bin", "sub/b.bin"])
            if isReal { await logSize(of: package) }
            let first = await run(store)
            report("package run", first)
            results.expect(first.downloaded.files == 1 && first.released.files == 1, "the package was downloaded and released as a whole")
            if isReal { try await Task.sleep(for: .seconds(6)) }
            try expectOffloaded([Self.package], true, "the package is only in iCloud again")
            try expectCopies(hashes, "the package was backed up whole")

            let second = await run(store)
            report("second package run", second)
            results.expect(second.copied.count == 0 && second.downloaded.files == 0, "an unchanged package is not downloaded again")
            try expectOffloaded([Self.package], true, "the unchanged package is still only in iCloud")

            // A change, made while the package is on this Mac
            try cloud.requestDownload(of: package)
            let start = ContinuousClock.now
            while try state(Self.package).isOffloaded {
                guard ContinuousClock.now - start < .seconds(60) else { throw ProbeError.timedOut("download of the package") }
                try await Task.sleep(for: .milliseconds(100))
            }
            if isReal { try await Task.sleep(for: .seconds(3)) }
            hashes.merge(try await add(["c.bin"])) { $1 }
            store.withLock { $0.cloudMode = .localOnly }
            let third = await run(store)
            results.expect(third.downloaded.files == 0 && third.omissions.map(\.reason) == [.onlineOnly], "local files only: the package is left out")
            try expectOffloaded([Self.package], true, "local files only: the package was not downloaded")
            store.withLock { $0.cloudMode = .saveSpace }
            let fourth = await run(store)
            report("run with a changed package", fourth)
            if isReal { try await Task.sleep(for: .seconds(6)) }
            try expectOffloaded([Self.package], true, "the changed package is only in iCloud again")
            try expectCopies(hashes, "the changed package was backed up whole")
        }

        /// Only to find out whether macOS knows the size of a package without its contents.
        private func logSize(of package: URL) async {
            let text: String
            do {
                text = try await Blocking.run("size", timeout: .seconds(30), threadPolicy: MaterializePolicy.off) {
                    let values = try package.resourceValues(forKeys: [.fileSizeKey, .totalFileSizeKey])
                    return "size=\(values.fileSize.map(String.init) ?? "none") total=\(values.totalFileSize.map(String.init) ?? "none")"
                }
            } catch { text = describe(error) }
            let isOffloaded = (try? state(Self.package).isOffloaded).map(String.init) ?? "unknown"
            results.log("INFO offloaded package with \(2 * Self.smallSize) bytes: \(text), still offloaded: \(isOffloaded)")
        }

        // MARK: Steps

        private func run(_ store: borrowing Mutex<Preset>, hook: @escaping @Sendable (RunPoint) throws -> Void = { _ in }) async -> RunReport {
            let saved = Saved(store.withLock { $0 })
            let report = await RunCoordinator(
                preset: saved.preset, profiles: [], catalogFolder: catalogs.appending(path: "catalogs"),
                writer: Writer(macID: "icloud-check", macName: "iCloud check"), patience: .init(), batchSize: 256, cloud: cloud,
                save: { saved.preset = $0 }, hook: hook
            ).run()
            store.withLock { $0 = saved.preset }
            return report
        }

        private final class Saved: Sendable {
            private let value: Mutex<Preset>
            init(_ preset: Preset) { value = Mutex(preset) }
            var preset: Preset {
                get { value.withLock { $0 } }
                set { value.withLock { $0 = newValue } }
            }
        }

        private func report(_ name: String, _ report: RunReport) {
            let omissions = report.omissions.map { "\($0.item.fullPath) \($0.reason.code)" }
            results.expect(
                report.status == .complete, "\(name) is complete",
                "\(report.status), \(report.failure.map { describe($0) } ?? "no error"), omissions \(omissions)")
            for (item, reason) in report.keptDownloads { results.log("INFO kept: \(item.fullPath) (\(reason))") }
        }

        /// Creates files and waits until iCloud has them. Returns their checksums.
        private func create(_ names: [String], size: (String) -> Int) async throws -> [String: String] {
            var hashes: [String: String] = [:]
            for name in names {
                let url = source.appending(path: name)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                hashes[name] = try TestFile.create(name, size: size(name), in: source).hash
            }
            try await waitForUpload(of: names)
            return hashes
        }

        private func waitForUpload(of names: [String]) async throws {
            let start = ContinuousClock.now
            for name in names {
                let url = source.appending(path: name)
                while try await !Blocking.run("state", timeout: .seconds(30), { try cloud.state(of: url).isUploaded }) {
                    guard ContinuousClock.now - start < .seconds(300) else { throw ProbeError.timedOut("upload of \(name)") }
                    try await Task.sleep(for: .milliseconds(500))
                }
            }
            results.log("INFO \(names.count) items uploaded after \((ContinuousClock.now - start).text)")
        }

        /// Refused requests are repeated, because iCloud may need a moment after the upload.
        private func offload(_ names: [String], within limit: Duration = .seconds(60)) async throws {
            for name in names {
                let url = source.appending(path: name), start = ContinuousClock.now
                while try !state(name).isOffloaded {
                    guard ContinuousClock.now - start < limit else { throw ProbeError.timedOut("offloading \(name)") }
                    do {
                        try await Blocking.run("release", timeout: .seconds(30)) { try cloud.release(url) }
                        if try state(name).isOffloaded { break }
                    } catch where !isUnsupported(error) {
                        results.log("INFO offloading \(name) refused, trying again: \(describe(error))")
                    }
                    try await Task.sleep(for: .seconds(1))
                }
            }
        }

        // MARK: Looking

        private struct State: Equatable {
            var size: Int
            var isOffloaded: Bool
            var inode: ino_t
            var seconds: Int
        }

        private func state(_ name: String) throws -> State {
            let info = try lstatFile(source.appending(path: name).path)
            return State(
                size: Int(info.st_size), isOffloaded: info.st_flags & FileFacts.offloadedFlags != 0, inode: info.st_ino,
                seconds: info.st_mtimespec.tv_sec)
        }

        private func expectOffloaded(_ names: [String], _ expected: Bool, _ text: String) throws {
            let wrong = try names.filter { try state($0).isOffloaded != expected }
            results.expect(wrong.isEmpty, text, "not so: \(wrong.joined(separator: ", "))")
        }

        private func expectCopies(_ hashes: [String: String], _ text: String) throws {
            let current = target.appending(path: preset.suggestedSubfolder).appending(path: "Current/Source")
            let wrong = hashes.filter { (try? sha256(current.appending(path: $0.key).path)) != $0.value }.keys.sorted()
            results.expect(wrong.isEmpty, text, "wrong or missing: \(wrong.joined(separator: ", "))")
        }
    }
}
