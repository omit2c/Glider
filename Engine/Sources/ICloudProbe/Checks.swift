import CryptoKit
import Foundation

struct TestFile: Sendable {
    let name: String
    let path: String
    let head: Data
    let size: Int
    let hash: String

    static func create(_ name: String, size: Int, in folder: URL) throws -> TestFile {
        var data = Data(count: size)
        data.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, size) }
        let url = folder.appending(path: name)
        try data.write(to: url, options: .withoutOverwriting)
        return TestFile(name: name, path: url.path, head: data.prefix(4096), size: size, hash: SHA256.hash(data: data).hex)
    }
}

struct Checks: Sendable {
    let folder: URL
    let timing: Timing
    let report: Reporter
    private let clock = ContinuousClock()

    init(folder: URL, timing: Timing, report: Reporter) {
        self.folder = folder
        self.timing = timing
        self.report = report
    }

    struct Files: Sendable {
        var metadata: [TestFile] = []
        var calls: [TestFile] = []
        var single: [TestFile] = []
        var whole: [TestFile] = []
        var signals: [TestFile] = []
        var setA: [TestFile] = []
        var setB: [TestFile] = []
        var pinned: [TestFile] = []
        var changed: [TestFile] = []

        var all: [TestFile] { metadata + calls + single + whole + signals + setA + setB + pinned + changed }
    }

    static let singleFolder = "evicted-one-by-one"
    static let wholeFolder = "evicted-as-folder"
    static let pinnedName = "CHOOSE-KEEP-DOWNLOADED.bin"

    func runAll() async {
        let files: Files
        do {
            files = try await Blocking.run("creating test files", timeout: timing.call) { try createFiles() }
            report.info(0, "created \(files.all.count) files, \(files.all.reduce(0) { $0 + $1.size }) bytes")
        } catch {
            report.error(0, "could not create the test files: \(describe(error))")
            return
        }

        var inICloud = false
        await check(0, "upload") { inICloud = try await waitForUpload(files.all) }
        await check(1, "metadata") { try await metadata(files.metadata) }
        await check(2, "calls with the setting off") { try await calls(files.calls) }
        await check(3, "listing folders evicted one by one") { try await listing(files.single) }
        await check(3, "listing a folder evicted as a whole") { try await wholeFolder(files.whole) }
        await check(4, "download signals") { try await signals(files.signals) }
        await check(4, "download timing") { try await downloadTiming(files.setA, files.setB) }
        await check(6, "evicting a changed file") { try await changedFile(files.changed[0]) }
        // Last, because it waits for a person.
        let mayAsk = inICloud
        await check(5, "extended attributes") { try await attributes(files.pinned[0], askTester: mayAsk) }
    }

    private func check(_ number: Int, _ name: String, _ body: () async throws -> Void) async {
        guard !Task.isCancelled else { return report.error(number, "\(name): skipped, the run was cancelled") }
        report.info(number, "start: \(name)")
        let start = clock.now
        do {
            try await body()
            report.info(number, "end: \(name), took \(start.duration(to: clock.now).text)")
        } catch {
            report.error(number, "\(name) stopped: \(describe(error))")
        }
    }

    private func createFiles() throws -> Files {
        let kilobyte = 1024, megabyte = 1024 * 1024
        func file(_ name: String, _ size: Int) throws -> TestFile { try TestFile.create(name, size: size, in: folder) }
        for name in [Self.singleFolder, Self.wholeFolder, Self.wholeFolder + "/nested"] {
            try FileManager.default.createDirectory(at: folder.appending(path: name), withIntermediateDirectories: false)
        }
        var files = Files()
        files.metadata = [try file("metadata-16k.bin", 16 * kilobyte), try file("metadata-1m.bin", megabyte)]
        files.calls = [try file("calls-256k.bin", 256 * kilobyte), try file("calls-control-64k.bin", 64 * kilobyte)]
        files.single = try (1...3).map { try file("\(Self.singleFolder)/file-\($0).bin", 32 * kilobyte) }
        files.whole = try (1...3).map { try file("\(Self.wholeFolder)/file-\($0).bin", 32 * kilobyte) }
            + [try file("\(Self.wholeFolder)/nested/file-4.bin", 32 * kilobyte)]
        files.signals = [
            try file("signals-16k.bin", 16 * kilobyte), try file("signals-1m.bin", megabyte), try file("signals-20m.bin", 20 * megabyte),
        ]
        files.setA = try (1...4).map { try file("set-a-\($0).bin", 512 * kilobyte) }
        files.setB = try (1...4).map { try file("set-b-\($0).bin", 512 * kilobyte) }
        files.pinned = [try file(Self.pinnedName, 64 * kilobyte)]
        files.changed = [try file("changed-1m.bin", megabyte)]
        return files
    }

    // MARK: Check 0

    /// Returns whether macOS treats the files as iCloud files.
    private func waitForUpload(_ files: [TestFile]) async throws -> Bool {
        let start = clock.now
        let probe = files[0].path
        do {
            try await wait("macOS to treat the files as iCloud files", timing.ubiquity) {
                // Any one of these is enough, in case macOS withholds some values from this app.
                let values = try CloudFacts.read(probe).values
                return values[CloudFacts.ubiquitous] == "true" || values[CloudFacts.status] != nil
                    || values[CloudFacts.uploaded] != nil || probe.contains("/Library/Mobile Documents/")
            }
        } catch {
            let raw = (try? await cloud(probe))?.text ?? "unreadable"
            report.error(0, "the folder does not look like iCloud Drive (\(describe(error))). Raw values: \(raw). The checks still run and report their own errors.")
            return false
        }

        if let raw = try? await cloud(probe) { report.info(0, "raw values of \(files[0].name): \(raw.text)") }
        var waiting = files
        var lastError = ""
        while !waiting.isEmpty, start.duration(to: clock.now) < timing.upload {
            var still: [TestFile] = []
            for file in waiting {
                do {
                    let values = try await cloud(file.path).values
                    if values[CloudFacts.uploaded] == "true" {
                        report.info(0, "uploaded after \(start.duration(to: clock.now).text): \(file.name), \(file.size) bytes")
                        continue
                    }
                    if let problem = values["uploadingError"], problem != lastError {
                        lastError = problem
                        report.error(0, "upload of \(file.name): \(problem)")
                    }
                } catch {
                    let problem = describe(error)
                    if problem != lastError { report.error(0, "status of \(file.name): \(problem)") }
                    lastError = problem
                }
                still.append(file)
            }
            waiting = still
            if !waiting.isEmpty { try await Task.sleep(for: .milliseconds(500)) }
        }
        if waiting.isEmpty {
            report.result(0, "all \(files.count) files uploaded after \(start.duration(to: clock.now).text)")
        } else {
            report.error(0, "not uploaded within \(timing.upload.text): \(waiting.map(\.name).joined(separator: ", "))")
            if let raw = try? await cloud(waiting[0].path) { report.info(0, "raw values of \(waiting[0].name): \(raw.text)") }
        }
        return true
    }

    // MARK: Check 1

    private func metadata(_ files: [TestFile]) async throws {
        var changedByEviction: Set<String> = [], changedOverall: Set<String> = [], keys: Set<String> = []
        for file in files {
            let before = try await facts(file.path)
            report.info(1, "\(file.name) before: \(before.text)")
            let time = try await evict(file, check: 1)
            let evicted = try await facts(file.path)
            report.info(1, "\(file.name) evicted in \(time.text): \(evicted.text)")
            try await download(file, check: 1)
            let after = try await facts(file.path)
            report.info(1, "\(file.name) downloaded again: \(after.text)")

            let eviction = before.difference(to: evicted), overall = before.difference(to: after)
            report.result(1, "\(file.name) changed by eviction: \(list(eviction.lines))")
            report.result(1, "\(file.name) changed by download: \(list(evicted.difference(to: after).lines))")
            changedByEviction.formUnion(eviction.changed)
            changedOverall.formUnion(overall.changed)
            keys.formUnion(eviction.same + eviction.changed + overall.same + overall.changed)
        }
        report.result(1, "same in all files after eviction: \(list(keys.subtracting(changedByEviction).sorted()))")
        report.result(1, "same in all files after eviction and download: \(list(keys.subtracting(changedByEviction).subtracting(changedOverall).sorted()))")
    }

    // MARK: Check 2

    private func calls(_ files: [TestFile]) async throws {
        let file = files[0]
        let path = file.path, head = file.head, size = file.size
        let copies = folder
        func target(_ name: String) -> String { copies.appending(path: name).path }
        let dataCopy = target("copy-data.bin"), fullCopy = target("copy-all.bin"), clone = target("copy-clone.bin")

        let calls: [(String, @Sendable () -> FileCalls.Outcome)] = [
            ("open", { FileCalls.open(path) }),
            ("read", { FileCalls.read(path, expecting: head) }),
            ("pread", { FileCalls.pread(path, expecting: head) }),
            ("mmap", { FileCalls.mmap(path, length: size) }),
            ("xattr listing", { FileCalls.listAttributes(path) }),
            ("copyfile DATA", { FileCalls.copy(path, to: dataCopy, flags: Int32(COPYFILE_DATA)) }),
            ("copyfile ALL", { FileCalls.copy(path, to: fullCopy, flags: Int32(COPYFILE_ALL)) }),
            ("copyfile CLONE", { FileCalls.copy(path, to: clone, flags: Int32(COPYFILE_CLONE)) }),
        ]

        let policy = MaterializePolicy.get(IOPOL_SCOPE_PROCESS)
        guard policy & IOPOL_MATERIALIZE_DATALESS_FILES_BASIC_MASK == MaterializePolicy.off else {
            throw ProbeError.failed("the process setting is \(MaterializePolicy.name(policy)) instead of OFF")
        }
        var fetchedBy: [String] = [], contentFrom: [String] = [], unclear: [String] = []
        for (name, call) in calls {
            try await evict(file, check: 2)
            do {
                let start = clock.now
                let outcome = try await Blocking.run(name, timeout: timing.call, call)
                let offloaded = try await dataless(path)
                report.result(2, "\(name): \(outcome.text). Still offloaded: \(offloaded). Took \(start.duration(to: clock.now).text)")
                if !offloaded { fetchedBy.append(name) }
                if outcome.gotContent { contentFrom.append(name) }
            } catch {
                unclear.append(name)
                report.error(2, "\(name): \(describe(error))")
            }
        }
        try await Task.sleep(for: timing.settle)
        let offloaded = try await dataless(path)
        report.result(2, "\(timing.settle.text) after the last call, still offloaded: \(offloaded)")
        report.result(2, "calls that fetched the file: \(list(fetchedBy)). Calls that got content: \(list(contentFrom)). Without an answer: \(list(unclear))")

        // Without this comparison, a failing read could have another reason than the setting.
        let control = files[1]
        try await evict(control, check: 2)
        let controlPath = control.path, controlHead = control.head
        let outcome = try await Blocking.run("control read", timeout: timing.download, threadPolicy: MaterializePolicy.on) {
            FileCalls.read(controlPath, expecting: controlHead)
        }
        report.result(2, "control, read with the thread setting ON: \(outcome.text). Still offloaded: \(try await dataless(controlPath))")
    }

    // MARK: Check 3

    private func listing(_ files: [TestFile]) async throws {
        for file in files { try await evict(file, check: 3) }
        try await list(Self.singleFolder, expectedFiles: files.count, setting: nil)
        try await list(Self.singleFolder, expectedFiles: files.count, setting: MaterializePolicy.on)
        try await Task.sleep(for: timing.settle)
        var stillOffloaded = 0
        for file in files where try await dataless(file.path) { stillOffloaded += 1 }
        report.result(3, "\(timing.settle.text) after listing, files still offloaded: \(stillOffloaded) of \(files.count)")
    }

    private func wholeFolder(_ files: [TestFile]) async throws {
        let path = folder.appending(path: Self.wholeFolder).path
        report.info(3, "folder before eviction: \(try await facts(path).text)")
        do {
            let time = try await evict(path: path, name: Self.wholeFolder, check: 3)
            report.result(3, "the folder itself became dataless after \(time.text)")
        } catch where isUnsupported(error) {
            throw error
        } catch {
            report.result(3, "the folder itself did not become dataless: \(describe(error))")
        }
        report.info(3, "folder after eviction: \(try await facts(path).text)")

        try await list(Self.wholeFolder, expectedFiles: files.count, setting: nil)
        report.result(3, "folder still dataless after listing with OFF: \(try await dataless(path))")
        try await list(Self.wholeFolder, expectedFiles: files.count, setting: MaterializePolicy.on)
        report.result(3, "folder still dataless after listing with ON: \(try await dataless(path))")
        try await Task.sleep(for: timing.settle)
        try await list(Self.wholeFolder, expectedFiles: files.count, setting: MaterializePolicy.on)
    }

    /// `setting` nil leaves the thread at its default, so the process setting OFF applies.
    private func list(_ name: String, expectedFiles: Int, setting: Int32?) async throws {
        let path = folder.appending(path: name).path
        let label = "\(name), thread setting \(setting == nil ? "DEFAULT (process OFF)" : "ON")"
        do {
            let start = clock.now
            let names = try await Blocking.run("readdir", timeout: timing.call, threadPolicy: setting) { try Listing.names(path).count }
            report.result(3, "\(label): readdir ok, \(names) names in \(start.duration(to: clock.now).text)")
        } catch {
            report.result(3, "\(label): \(describe(error))")
        }
        do {
            let start = clock.now
            let listing = try await Blocking.run("fts", timeout: timing.call, threadPolicy: setting) { try Listing.walk(path) }
            report.result(3, "\(label): fts and lstat in \(start.duration(to: clock.now).text): \(listing.text), expected files \(expectedFiles)")
        } catch {
            report.result(3, "\(label): fts failed: \(describe(error))")
        }
    }

    // MARK: Check 4

    struct Signals: Sendable {
        var flagCleared: Duration?
        var statusCurrent: Duration?
        var hashAtFlag = "not reached"
        var hashAtStatus = "not reached"
        var trail: [String] = []
    }

    private func signals(_ files: [TestFile]) async throws {
        for file in files {
            try await evict(file, check: 4)
            report.info(4, "\(file.name) before the request: \(try await cloud(file.path).text)")
            let path = file.path, hash = file.hash, limit = timing.download
            let seen: Signals
            do {
                seen = try await Blocking.run("download of \(file.name)", timeout: limit + timing.call) {
                    try Self.watchDownload(path, hash: hash, limit: limit)
                }
            } catch {
                report.error(4, "\(file.name): \(describe(error))")
                continue
            }
            for line in seen.trail { report.info(4, "\(file.name) \(line)") }
            let first = switch (seen.flagCleared, seen.statusCurrent) {
            case (nil, nil): "none"
            case (_?, nil): "SF_DATALESS, the status never reached Current"
            case (nil, _?): "status, SF_DATALESS was never cleared"
            case (let flag?, let status?): flag == status ? "both in the same sample" : flag < status ? "SF_DATALESS" : "status"
            }
            report.result(4, "\(file.name), \(file.size) bytes: SF_DATALESS cleared after \(seen.flagCleared?.text ?? "never"), content then: \(seen.hashAtFlag). Status Current after \(seen.statusCurrent?.text ?? "never"), content then: \(seen.hashAtStatus). First: \(first)")
            if seen.flagCleared == nil { report.error(4, "\(file.name) was not downloaded within \(limit.text)") }
        }
    }

    /// Requests the download and samples both signals. At the first sight of each, it checks the
    /// content at once, because a signal that comes too early is worthless.
    private static func watchDownload(_ path: String, hash: String, limit: Duration) throws -> Signals {
        let clock = ContinuousClock(), start = clock.now
        func content() -> String {
            do { return try sha256(path) == hash ? "SHA-256 correct" : "SHA-256 WRONG" } catch { return describe(error) }
        }
        var seen = Signals()
        try FileManager.default.startDownloadingUbiquitousItem(at: URL(fileURLWithPath: path))
        seen.trail.append("request accepted after \(start.duration(to: clock.now).text)")
        var last = ""
        while start.duration(to: clock.now) < limit {
            let info = try lstatFile(path)
            let flagTime = start.duration(to: clock.now)
            let cloud: String
            do {
                let values = try CloudFacts.read(path).values
                cloud = [CloudFacts.status, "isDownloading", "downloadRequested", "downloadingError"]
                    .map { "\($0)=\(values[$0] ?? "nil")" }.joined(separator: " ")
            } catch {
                cloud = describe(error)
            }
            let statusTime = start.duration(to: clock.now)
            let sample = "dataless=\(isDataless(info)) blocks>0=\(info.st_blocks > 0) \(cloud)"
            if sample != last {
                seen.trail.append("at \(statusTime.text): \(sample)")
                last = sample
            }
            let cleared = !isDataless(info) && seen.flagCleared == nil
            let current = cloud.hasPrefix("\(CloudFacts.status)=Current") && seen.statusCurrent == nil
            // Equal times mark signals that arrived in the same sample.
            if cleared { seen.flagCleared = flagTime }
            if current { seen.statusCurrent = cleared ? flagTime : statusTime }
            if cleared || current {
                let result = content()
                if cleared { seen.hashAtFlag = result }
                if current { seen.hashAtStatus = result }
            }
            if seen.flagCleared != nil, seen.statusCurrent != nil { break }
            usleep(20_000)
        }
        return seen
    }

    private func downloadTiming(_ setA: [TestFile], _ setB: [TestFile]) async throws {
        // The second round swaps the sets, so that a warmed-up connection favors neither side.
        for (round, sets) in [(setA, setB), (setB, setA)].enumerated() {
            for file in setA + setB { try await evict(file, check: 4) }
            var start = clock.now
            for file in sets.0 { try await download(file, check: 4) }
            let serial = start.duration(to: clock.now)

            start = clock.now
            for file in sets.1 { try await requestDownload(file.path) }
            for file in sets.1 { try await waitUntilLocal(file) }
            let parallel = start.duration(to: clock.now)

            var wrong: [String] = []
            for file in setA + setB {
                let path = file.path
                do {
                    let hash = try await Blocking.run("checksum", timeout: timing.call) { try sha256(path) }
                    if hash != file.hash { wrong.append(file.name) }
                } catch {
                    wrong.append("\(file.name) (\(describe(error)))")
                }
            }
            report.result(4, "round \(round + 1), \(sets.0.count) files of \(sets.0[0].size) bytes: one after another \(serial.text), all at once \(parallel.text). Wrong checksums: \(list(wrong))")
        }
    }

    // MARK: Check 5

    private func attributes(_ file: TestFile, askTester: Bool) async throws {
        let path = file.path
        do {
            let before = try await facts(path)
            report.info(5, "attributes before eviction: \(list(before.xattrNames))")
            try await evict(file, check: 5)
            let evicted = try await facts(path)
            report.info(5, "attributes while offloaded: \(list(evicted.xattrNames))")
            try await download(file, check: 5)
            let after = try await facts(path)
            report.info(5, "attributes after download: \(list(after.xattrNames))")
            func attributes(_ lines: [String]) -> String { list(lines.filter { $0.hasPrefix(Facts.xattr) }) }
            report.result(5, "attribute changes by eviction: \(attributes(before.difference(to: evicted).lines)), by download: \(attributes(evicted.difference(to: after).lines))")
        } catch {
            report.error(5, "comparison around eviction: \(describe(error))")
        }
        guard askTester else { return report.error(5, "skipped the Keep Downloaded step, because the folder is not in iCloud") }

        // The file is local here, so that only the marker changes and not the download state too.
        let start = try await watched(path)
        report.info(5, "state before the step: \(start.text)")
        report.info(5, "ACTION NEEDED within \(Int(timing.tester.seconds)) seconds: in Finder, right-click \(folder.lastPathComponent)/\(file.name) and choose Keep Downloaded")
        // Finder and macOS change these on their own, for example when the file is only selected.
        let noise: Set<String> = [Facts.xattr + "com.apple.lastuseddate#PS", "ctime", "isDownloading"]
        var latest = start
        var deadline = clock.now + timing.tester
        var reacted = false
        while clock.now < deadline {
            try await Task.sleep(for: .milliseconds(500))
            let now = try await watched(path)
            guard now != latest else { continue }
            report.info(5, "changed: \(list(latest.difference(to: now).lines))")
            latest = now
            if !reacted, !Set(start.difference(to: now).changed).subtracting(noise).isEmpty {
                reacted = true
                deadline = min(deadline, clock.now + timing.settle)
            }
        }
        if reacted {
            report.result(5, "changes in the Keep Downloaded step: \(list(start.difference(to: latest).lines))")
            report.info(5, "state after the step: \(latest.text)")
        } else {
            report.result(5, "Keep Downloaded step skipped, nothing relevant changed within \(timing.tester.text)")
        }
    }

    private func watched(_ path: String) async throws -> Facts {
        try await Blocking.run("reading metadata", timeout: timing.call) {
            try Facts.read(path, xattrValues: true).merging(CloudFacts.read(path))
        }
    }

    // MARK: Check 6

    private func changedFile(_ file: TestFile) async throws {
        struct Attempt: Sendable { var hash: String; var uploaded: String; var refusal: String?; var unsupported: Bool }
        let path = file.path
        // Change and eviction happen on one thread without a pause, to be faster than the upload.
        let attempt = try await Blocking.run("changing and evicting", timeout: timing.call) {
            let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
            var bytes = [UInt8](repeating: 0, count: 4096)
            arc4random_buf(&bytes, bytes.count)
            try handle.write(contentsOf: Data(bytes))
            try handle.close()
            let hash = try sha256(path)
            let uploaded = (try? CloudFacts.read(path).values[CloudFacts.uploaded]) ?? "nil"
            do {
                try FileManager.default.evictUbiquitousItem(at: URL(fileURLWithPath: path))
                return Attempt(hash: hash, uploaded: uploaded, refusal: nil, unsupported: false)
            } catch {
                return Attempt(hash: hash, uploaded: uploaded, refusal: describe(error), unsupported: isUnsupported(error))
            }
        }
        if attempt.unsupported { throw ProbeError.failed("evict is not supported here: \(attempt.refusal ?? "")") }
        let offloaded = try await dataless(path)
        report.result(6, "evict directly after a change (isUploaded reported \(attempt.uploaded)): \(attempt.refusal.map { "refused, \($0)" } ?? "accepted without error"). Offloaded: \(offloaded)")

        do {
            try await wait("upload of the change", timing.download) {
                try CloudFacts.read(path).values[CloudFacts.uploaded] == "true"
            }
            if try await dataless(path) {
                report.info(6, "already offloaded by the first request, no second one needed")
            } else {
                let time = try await evict(file, check: 6)
                report.result(6, "evict after the change was uploaded: accepted, offloaded after \(time.text)")
            }
        } catch {
            report.error(6, "evict after waiting for the upload: \(describe(error))")
        }
        if try await dataless(path) { try await download(file, check: 6) }
        let hash = try await Blocking.run("checksum", timeout: timing.call) { try sha256(path) }
        report.result(6, "the changed content survived: \(hash == attempt.hash)")
    }

    // MARK: Helpers

    @discardableResult
    private func evict(_ file: TestFile, check: Int) async throws -> Duration {
        try await evict(path: file.path, name: file.name, check: check)
    }

    /// Requests eviction, repeats a refused request for a while and waits for SF_DATALESS.
    @discardableResult
    private func evict(path: String, name: String, check: Int) async throws -> Duration {
        let start = clock.now
        if try await dataless(path) { return .zero }
        var lastProblem = ""
        while true {
            do {
                try await Blocking.run("evict", timeout: timing.call) {
                    try FileManager.default.evictUbiquitousItem(at: URL(fileURLWithPath: path))
                }
                break
            } catch {
                let problem = describe(error)
                if problem != lastProblem { report.info(check, "evict of \(name) refused: \(problem)") }
                lastProblem = problem
                if isUnsupported(error) || start.duration(to: clock.now) > timing.evictRetry { throw error }
                try await Task.sleep(for: .seconds(1))
            }
        }
        do {
            try await wait("SF_DATALESS after evict of \(name)", timing.evictFlag) { try isDataless(lstatFile(path)) }
        } catch {
            let raw = (try? await cloud(path))?.text ?? "unreadable"
            report.info(check, "evict of \(name) returned without error, but the flag is missing. Raw values: \(raw)")
            throw error
        }
        return start.duration(to: clock.now)
    }

    private func requestDownload(_ path: String) async throws {
        try await Blocking.run("download request", timeout: timing.call) {
            try FileManager.default.startDownloadingUbiquitousItem(at: URL(fileURLWithPath: path))
        }
    }

    private func waitUntilLocal(_ file: TestFile) async throws {
        let path = file.path
        try await wait("download of \(file.name)", timing.download) { try !isDataless(lstatFile(path)) }
    }

    private func download(_ file: TestFile, check: Int) async throws {
        let start = clock.now
        try await requestDownload(file.path)
        try await waitUntilLocal(file)
        report.info(check, "\(file.name) downloaded in \(start.duration(to: clock.now).text)")
    }

    private func wait(_ what: String, _ limit: Duration, _ condition: @escaping @Sendable () throws -> Bool) async throws {
        let start = clock.now
        while true {
            if try await Blocking.run(what, timeout: timing.call, condition) { return }
            guard start.duration(to: clock.now) < limit else { throw ProbeError.timedOut(what) }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func facts(_ path: String) async throws -> Facts {
        try await Blocking.run("reading metadata", timeout: timing.call) { try Facts.read(path) }
    }

    private func cloud(_ path: String) async throws -> Facts {
        try await Blocking.run("reading resource values", timeout: timing.call) { try CloudFacts.read(path) }
    }

    private func dataless(_ path: String) async throws -> Bool {
        try await Blocking.run("lstat", timeout: timing.call) { try isDataless(lstatFile(path)) }
    }

    private func list(_ items: [String]) -> String { items.isEmpty ? "none" : items.joined(separator: ", ") }
}
