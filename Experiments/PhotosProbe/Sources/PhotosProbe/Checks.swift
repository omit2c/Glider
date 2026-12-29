import Foundation
import Photos

/// What the probe has downloaded, so that a later start can look whether it is still on the Mac. Stays in the
/// folder of the probe and never goes into the log.
struct Memory: Codable {
    var downloaded: [String] = []
    var token: Data?
    var date = Date.now

    private static let url = URL.applicationSupportDirectory.appending(path: "Glider Photos Probe/memory.json")

    static func load() -> Memory? { (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(Memory.self, from: $0) } }

    func save() throws {
        try FileManager.default.createDirectory(at: Self.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: Self.url, options: .atomic)
    }
}

struct Checks: Sendable {
    let log: ProbeLog

    // MARK: Library

    func countLibrary() async {
        guard await authorize() else { return }
        let plain = time("Fetch, default options") { PHAsset.fetchAssets(with: nil) }
        let all = time("Fetch, with hidden, bursts and all sources") { Self.everything() }
        log.write("Assets: \(plain.count) by default, \(all.count) with everything")

        var kinds = Counter(), sources = Counter(), traits = Counter(), resources = Counter(), noSize = Counter(), roles = Counter()
        var bytes: [Int: Int64] = [:], names: [String: Int] = [:], oddAssets = Counter()
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let start = ContinuousClock.now
        for index in 0..<all.count {
            autoreleasepool {
                let asset = all.object(at: index)
                kinds.add(asset.mediaType.rawValue)
                sources.add(Int(asset.sourceType.rawValue))
                if asset.isHidden { traits.add("hidden") }
                if asset.isFavorite { traits.add("favorite") }
                if asset.hasAdjustments { traits.add("edited") }
                if asset.mediaSubtypes.contains(.photoLive) { traits.add("live") }
                if asset.burstIdentifier != nil { traits.add("burst") }
                if asset.location != nil { traits.add("location") }
                if asset.creationDate == nil { traits.add("no date") }
                let found = PHAssetResource.assetResources(for: asset)
                roles.add(found.map(\.type.rawValue).sorted().map(String.init).joined(separator: "+"))
                if Self.original(in: found) == nil { oddAssets.add("no original") }
                for resource in found {
                    resources.add(resource.type.rawValue)
                    if let size = Self.size(of: resource) { bytes[resource.type.rawValue, default: 0] += size } else { noSize.add(resource.type.rawValue) }
                }
                if let original = Self.original(in: found) {
                    let name = Self.name(of: original)
                    if name.isEmpty { oddAssets.add("no name") }
                    if name.contains("/") || name.hasPrefix(".") || name.utf8.count > 200 { oddAssets.add("difficult name") }
                    let month = asset.creationDate.map { calendar.dateComponents([.year, .month], from: $0) }
                    let stem = (name as NSString).deletingPathExtension.lowercased()
                    names["\(month?.year ?? 0)-\(month?.month ?? 0)/\(stem)", default: 0] += 1
                }
            }
            if (index + 1).isMultiple(of: 10_000) { log.write("\(index + 1) assets, \(seconds(since: start)) s, \(memory()) MB of memory") }
        }
        log.write("Resources of all assets: \(seconds(since: start)) s, \(memory()) MB of memory")
        log.write("Kinds (1 photo, 2 video, 3 audio): \(kinds)")
        log.write("Sources (1 library, 2 shared albums, 4 synced): \(sources)")
        log.write("Traits: \(traits)")
        log.write("Resources by type: \(resources)")
        log.write("Resources without a size: \(noSize)")
        log.write("Bytes by type: \(bytes.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value.formatted(.byteCount(style: .file)))" }.joined(separator: ", "))")
        log.write("Combinations: \(roles)")
        log.write("Unusual: \(oddAssets)")
        log.write("Same name in the same month: \(names.values.filter { $0 > 1 }.reduce(0, +)) assets share \(names.values.count { $0 > 1 }) names")
        countAlbums()
        countMetadata(all)
        mapIdentifiers(all)
        log.write("DONE counting")
    }

    private func countAlbums() {
        var albums = 0, folders = 0, members = 0, depth = 0
        func visit(_ list: PHFetchResult<PHCollection>, _ level: Int) {
            depth = max(depth, level)
            for index in 0..<list.count {
                switch list.object(at: index) {
                case let folder as PHCollectionList:
                    folders += 1
                    visit(PHCollection.fetchCollections(in: folder, options: nil), level + 1)
                case let album as PHAssetCollection:
                    albums += 1
                    members += PHAsset.fetchAssets(in: album, options: nil).count
                default: break
                }
            }
        }
        time("Albums") { visit(PHCollection.fetchTopLevelUserCollections(with: nil), 1) }
        log.write("Albums: \(albums) in \(folders) folders, \(depth) levels, \(members) members")
    }

    private func countMetadata(_ all: PHFetchResult<PHAsset>) {
        guard #available(macOS 27, *) else { return log.write("Captions and keywords need macOS 27") }
        var found = Counter()
        let count = min(2_000, all.count)
        time("Captions, keywords and time zones of \(count) assets") {
            for index in 0..<count {
                autoreleasepool {
                    let metadata = all.object(at: index).extendedMetadata
                    if metadata.caption?.isEmpty == false { found.add("caption") }
                    if !metadata.keywords.isEmpty { found.add("keywords") }
                    if #available(macOS 27.3, *), metadata.timeZone != nil { found.add("time zone") }
                }
            }
        }
        log.write("With metadata: \(found)")
    }

    private func mapIdentifiers(_ all: PHFetchResult<PHAsset>) {
        let ids = (0..<min(2_000, all.count)).map { all.object(at: $0).localIdentifier }
        let mapped = time("Cloud identifiers of \(ids.count) assets") { PHPhotoLibrary.shared().cloudIdentifierMappings(forLocalIdentifiers: ids) }
        log.write("Cloud identifiers: \(mapped.values.count { (try? $0.get()) != nil }) found")
    }

    // MARK: Contents

    func testDownloads() async {
        guard await authorize() else { return }
        if Memory.load()?.downloaded.isEmpty == false { return log.write("The downloads were tested before. Use Look Again.") }
        // Only the library itself. Items of shared albums answer without network access allowed, but take seconds, so
        // Photos seems to fetch them anyway, and nothing would count that.
        let all = PHAsset.fetchAssets(with: Self.options(.typeUserLibrary)), free = freeSpaceNow()
        logSpace("before")
        guard free > DownloadLimit.freeSpace + DownloadLimit.bytes else { return log.write("Not enough free space for this test. Nothing was downloaded.") }

        // Which originals are on this Mac? A random sample, because old and new ones differ.
        let sample = (0..<all.count).shuffled().prefix(600).map { all.object(at: $0) }
        let start = ContinuousClock.now
        let looks = await inParallel(4, sample) { asset in
            guard let original = Self.original(of: asset) else { return Look(asset: asset, size: nil, isVideo: false, result: nil) }
            let size = Self.size(of: original), isVideo = original.type == .video
            return Look(asset: asset, size: size, isVideo: isVideo, result: await read(original, network: nil, stopsAtFirstData: true))
        }
        let here = looks.filter { $0.result?.end == .stoppedAtFirstData || $0.result?.end == .complete }
        let away = looks.filter { if case .failed(_, 3164)? = $0.result?.end { true } else { false } }
        log.write("Looked at \(looks.count) originals in \(seconds(since: start)) s: \(here.count) on this Mac, \(away.count) only in iCloud")
        logEnds("Ends", looks.compactMap(\.result))
        logTimes("Until a local original answers", here.compactMap { $0.result?.firstData })
        logTimes("Until a missing original is refused", away.compactMap { $0.result?.seconds })

        // Downloads, planned so that their announced sizes stay within the limit.
        let limit = DownloadLimit()
        var left = DownloadLimit.bytes, photos = away.filter { !$0.isVideo && ($0.size ?? .max) < 10_000_000 }
        let video = away.filter { $0.isVideo && (30_000_000...150_000_000).contains($0.size ?? 0) }.first
        left -= video?.size ?? 0
        var rounds: [(parallel: Int, looks: [Look])] = []
        for parallel in [1, 2, 4, 8] {
            var round: [Look] = []
            while round.count < 10, let next = photos.popLast(), let size = next.size, size <= left {
                round.append(next)
                left -= size
            }
            rounds.append((parallel, round))
        }
        if let video { rounds.append((1, [video])) }
        // Before the first download, so that nothing is forgotten if the probe is stopped.
        let token = try? NSKeyedArchiver.archivedData(withRootObject: PHPhotoLibrary.shared().currentChangeToken, requiringSecureCoding: true)
        do {
            try Memory(downloaded: rounds.flatMap(\.looks).map(\.asset.localIdentifier), token: token).save()
        } catch { return log.write("Cannot remember the downloads, so nothing was downloaded") }
        for (parallel, looks) in rounds where !looks.isEmpty {
            let start = ContinuousClock.now
            let results = await inParallel(parallel, looks) { look -> (ReadResult, Bool) in
                guard let original = Self.original(of: look.asset) else { return (ReadResult(end: .failed("probe", 0)), false) }
                let result = await read(original, network: limit)
                return (result, result.bytes == look.size)
            }
            let total = results.reduce(0) { $0 + $1.0.bytes }, time = (.now - start) / .seconds(1)
            log.write("Downloaded \(results.count) \(looks[0].isVideo ? "video" : "photos"), \(parallel) at once: \(rate([total], [time])), \(results.count { $0.1 }) with the announced size")
            logEnds("Ends", results.map(\.0))
            logTimes("Until the first data", results.compactMap(\.0.firstData))
        }
        log.write("Received \(limit.received.formatted(.byteCount(style: .file))) altogether")
        logSpace("after the downloads")
        await lookAgain()
    }

    /// Whether the downloads have stayed on the Mac, and what has changed in the library since.
    func lookAgain() async {
        guard await authorize() else { return }
        guard let memory = Memory.load() else { return log.write("Nothing was downloaded yet") }
        let found = PHAsset.fetchAssets(withLocalIdentifiers: memory.downloaded, options: Self.options())
        let assets = (0..<found.count).map { found.object(at: $0) }
        let results = await inParallel(4, assets) { asset -> (Bool, Int64, ReadResult?) in
            guard let original = Self.original(of: asset) else { return (false, 0, nil) }
            let result = await read(original, network: nil, stopsAtFirstData: true)
            return (result.end == .stoppedAtFirstData || result.end == .complete, Self.size(of: original) ?? 0, result)
        }
        let stayed = results.filter(\.0)
        let age = Int(Date.now.timeIntervalSince(memory.date) / 60)
        log.write("\(age) min after the downloads: \(stayed.count) of \(memory.downloaded.count) are still on this Mac, \(stayed.reduce(0) { $0 + $1.1 }.formatted(.byteCount(style: .file)))")
        log.write("Found \(assets.count) of them in the library")
        // Error 3164 means that the contents are only in iCloud.
        logEnds("Ends", results.compactMap(\.2))
        // Whether the sizes are right and reading is stable, and how fast it is without the network.
        let reads = await inParallel(1, assets) { asset -> (Bool, Bool, Int64, Double)? in
            guard let original = Self.original(of: asset) else { return nil }
            let first = await read(original, network: nil), second = await read(original, network: nil)
            guard first.end == .complete, second.end == .complete else { return nil }
            return (first.bytes == Self.size(of: original), first.digest == second.digest, first.bytes, first.seconds)
        }.compactMap(\.self)
        log.write("Read \(reads.count) of them twice: \(reads.count { $0.0 }) with the announced size, \(reads.count { $0.1 }) with the same contents, \(rate(reads.map(\.2), reads.map(\.3)))")
        logSpace("now")
        if let token = memory.token { replay(token) }
        log.write("DONE looking at downloads")
    }

    private func replay(_ data: Data) {
        do {
            guard let token = try NSKeyedUnarchiver.unarchivedObject(ofClass: PHPersistentChangeToken.self, from: data) else { return log.write("The token cannot be read") }
            var counts = Counter()
            for change in try PHPhotoLibrary.shared().fetchPersistentChanges(since: token) {
                counts.add("changes")
                guard let details = try? change.changeDetails(for: .asset) else { counts.add("without details"); continue }
                counts.add("inserted", details.insertedLocalIdentifiers.count)
                counts.add("updated", details.updatedLocalIdentifiers.count)
                counts.add("deleted", details.deletedLocalIdentifiers.count)
            }
            log.write("Changes since the token: \(counts)")
        } catch {
            log.write("Changes since the token: error \((error as NSError).domain) \((error as NSError).code)")
        }
    }

    // MARK: Helpers

    private struct Look: Sendable {
        let asset: PHAsset
        let size: Int64?
        let isVideo: Bool
        let result: ReadResult?
    }

    private func authorize() async -> Bool {
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        log.write("Access: \(status.rawValue) (3 is full access, 4 limited), \(ProcessInfo.processInfo.operatingSystemVersionString)")
        return status == .authorized
    }

    private static func options(_ sources: PHAssetSourceType = [.typeUserLibrary, .typeCloudShared, .typeiTunesSynced]) -> PHFetchOptions {
        let options = PHFetchOptions()
        options.includeHiddenAssets = true
        options.includeAllBurstAssets = true
        options.includeAssetSourceTypes = sources
        return options
    }

    private static func everything() -> PHFetchResult<PHAsset> { PHAsset.fetchAssets(with: options()) }

    private static func original(of asset: PHAsset) -> PHAssetResource? { original(in: PHAssetResource.assetResources(for: asset)) }

    private static func original(in resources: [PHAssetResource]) -> PHAssetResource? {
        resources.first { $0.type == .photo } ?? resources.first { $0.type == .video } ?? resources.first { $0.type == .audio }
    }

    private static func size(of resource: PHAssetResource) -> Int64? {
        if #available(macOS 27, *) { resource.dataSize.map(Int64.init) } else { nil }
    }

    private static func name(of resource: PHAssetResource) -> String {
        if #available(macOS 27, *) { resource.filename ?? "" } else { (resource.originalFilename as String?) ?? "" }
    }

    @discardableResult private func time<Value>(_ what: String, _ body: () -> Value) -> Value {
        let start = ContinuousClock.now, value = body()
        log.write("\(what): \(seconds(since: start)) s")
        return value
    }

    private func seconds(since start: ContinuousClock.Instant) -> String { format((.now - start) / .seconds(1)) }
    private func format(_ value: Double) -> String { value.formatted(.number.precision(.fractionLength(2)).grouping(.never).locale(Locale(identifier: "en_US"))) }

    private func logSpace(_ when: String) { log.write("Free space \(when): \(freeSpaceNow() / 1_000_000) MB") }

    private func logEnds(_ title: String, _ results: [ReadResult]) {
        var ends = Counter()
        for result in results { ends.add("\(result.end)") }
        log.write("\(title): \(ends)")
    }

    private func logTimes(_ title: String, _ times: [Double]) {
        guard !times.isEmpty else { return }
        let sorted = times.sorted()
        log.write("\(title): median \(format(sorted[sorted.count / 2])) s, longest \(format(sorted.last!)) s")
    }

    private func rate(_ bytes: [Int64], _ seconds: [Double]) -> String {
        let bytes = bytes.reduce(0, +), seconds = seconds.reduce(0, +)
        return "\(bytes / 1_000_000) MB in \(format(seconds)) s, \(format(seconds > 0 ? Double(bytes) / seconds / 1_000_000 : 0)) MB/s"
    }

    private func memory() -> Int {
        var info = task_vm_info_data_t(), count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? Int(info.phys_footprint / 1_000_000) : 0
    }

    private func inParallel<Input: Sendable, Output: Sendable>(
        _ width: Int, _ inputs: [Input], _ body: @escaping @Sendable (Input) async -> Output
    ) async -> [Output] {
        await withTaskGroup(of: Output.self) { group in
            var waiting = inputs.makeIterator(), outputs: [Output] = []
            for _ in 0..<width { if let next = waiting.next() { group.addTask { await body(next) } } }
            while let output = await group.next() {
                outputs.append(output)
                if let next = waiting.next() { group.addTask { await body(next) } }
            }
            return outputs
        }
    }
}

struct Counter: CustomStringConvertible {
    private var counts: [String: Int] = [:]
    mutating func add(_ key: String, _ count: Int = 1) { counts[key, default: 0] += count }
    mutating func add(_ key: Int) { add(String(key)) }
    var description: String {
        counts.isEmpty ? "none" : counts.sorted { $0.value > $1.value }.map { "\($0.key): \($0.value)" }.joined(separator: ", ")
    }
}
