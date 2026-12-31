import Foundation

/// Photos that are only in iCloud.
///
/// Photos keeps what it has downloaded, and nobody but macOS can free that space again, which takes about an hour. So
/// this stops while there is still enough space, and goes on as soon as there is more. If that takes too long, the next
/// backup goes on there.
extension CopyPhase {
    /// More were slower.
    private static let downloadsAtOnce = 4
    /// Has to be free for a file whose size Photos does not tell.
    private static let unknownSize: Int64 = 1_000_000_000

    /// Call this once everything else is copied.
    func backUpPhotos(_ jobs: [CloudJob]) async throws {
        guard !jobs.isEmpty else { return }
        meter.change {
            $0.downloadsTotal = $0.downloadsDone + jobs.reduce(0) { $0 + $1.downloads }
            $0.downloadBytesTotal = $0.downloadedBytes + jobs.reduce(0) { $0 + $1.downloadBytes }
        }
        let work = jobs.compactMap { if case .file(let work) = $0.work { work } else { nil } }
        for case (let work, false) in zip(work, jobs.map { $0.downloads > 0 }) { cloud.session.photoIsHere(work.path) }
        // The smallest first, so that most photos are safe early. But what failed the last time comes after everything
        // else. Otherwise a few photos that iCloud never delivers could keep all others waiting in every backup.
        let failed = cloud.session.failedBefore
        let sorted = work.sorted {
            (failed.contains($0.path) ? 1 : 0, $0.item.contentSize, $0.path) < (failed.contains($1.path) ? 1 : 0, $1.item.contentSize, $1.path)
        }
        // No photo is empty, so these are the ones without a known size.
        let unknown = sorted.filter { $0.item.contentSize == 0 }, known = sorted.filter { $0.item.contentSize > 0 }
        try await committingMeanwhile {
            let budget = DownloadBudget(limit: .max, reserve: cloud.reserve)
            var left = try await start(known, atOnce: min(Self.downloadsAtOnce, cloud.downloads.threads), budget)
            left += left.isEmpty ? try await start(unknown, atOnce: 1, budget) : unknown
            for work in left { ProgressPortion(files: 1, bytes: work.item.contentSize, of: meter).finish() }
            await ledger.omit(left.map { .init(item: $0.reportItem, reason: .waitsForLocalSpace) })
        }
    }

    /// Returns what does not fit on this Mac any more.
    private func start(_ all: [Work], atOnce maximum: Int, _ budget: DownloadBudget) async throws -> [Work] {
        try await withThrowingTaskGroup(of: Void.self) { group in
            var running = 0
            func waitForOne() async throws {
                try await group.next()
                running -= 1
            }
            // The system may take a moment to give back the space of temporary files.
            var delays = retryDelays[...], waited = Duration.zero
            for (index, work) in all.enumerated() {
                if running == maximum { try await waitForOne() }
                let size = work.item.contentSize
                // The temporary copy, and the one that Photos keeps.
                let needed = size > 0 ? 2 * min(size, .max / 4) : Self.unknownSize
                while true {
                    try await gate.wait()
                    // Before looking at the disk. So whatever arrives in between counts, at worst twice.
                    let arrived = budget.arrived
                    let free = try await freeSpace(at: work.source.access.downloadPlace)
                    if case .granted(let share) = budget.take(needed, missing: needed, free: free, arrived: arrived) {
                        let limit = size > 0 ? size : (free - cloud.reserve) / 2
                        if waited > .zero { meter.change { $0.phase = .copying } }
                        waited = .zero
                        running += 1
                        group.addTask {
                            defer { share.giveBack() }
                            try await backUp(work, share, needed, limit)
                        }
                        break
                    }
                    if running > 0 { try await waitForOne() } else if let delay = delays.popFirst() {
                        try await Task.sleep(for: delay)
                    } else if waited < cloud.spacePatience {
                        if waited == .zero {
                            // This can take hours, and what is copied should be safe until then.
                            try await ledger.commitAll()
                            meter.change { $0.phase = .waitingForSpace }
                        }
                        try await Task.sleep(for: cloud.spaceChecks)
                        // Only naps count, so a sleeping Mac does not use up the time.
                        waited += cloud.spaceChecks
                    } else {
                        meter.change { $0.phase = .copying }
                        return Array(all[index...])
                    }
                }
            }
            while try await group.next() != nil {}
            return []
        }
    }

    private func backUp(_ work: Work, _ share: DownloadShare, _ needed: Int64, _ limit: Int64) async throws {
        let portion = ProgressPortion(files: 1, bytes: work.item.contentSize, of: meter)
        let room = CopyRoom(bytes: limit, isDownload: cloudMode != .localOnly)
        var attempts = 0
        try await backUp(work, share, portion) {
            guard let round = try await ask(.iCloud) else { throw CloudError.unavailable }
            defer { cloud.session.finished(.iCloud, round: round) }
            attempts += 1
            do {
                let copy = try await stage(work, portion, room)
                // From now on, the free space knows of the copy that Photos keeps.
                share.arrived(needed)
                return copy
            } catch let error as CloudError {
                switch error {
                // Only the last attempt counts, or three bad files would look like an iCloud that is gone.
                case .failed where attempts <= retryDelays.count: break
                case .failed, .stalled, .busy: cloud.session.failed(work.reportItem, error, round: round, isFinal: true)
                case .noSpace, .unavailable, .appClosed: break
                }
                throw error
            }
        }
    }

    /// Contents that are on this Mac only need space for the temporary copy. Small ones do not count, because they are gone
    /// in no time. Returns nothing for them, and for a folder, where no copy is made. Throws `CloudError.noSpace`.
    func spaceForCopy(of work: Work) async throws -> DownloadShare? {
        guard work.isLarge, work.source.access.folder == nil else { return nil }
        while true {
            try await gate.wait()
            let size = work.item.contentSize, arrived = copySpace.arrived
            let free = try await freeSpace(at: work.source.access.downloadPlace)
            if case .granted(let share) = copySpace.take(size, missing: size, free: free, arrived: arrived) { return share }
            guard copySpace.isInUse else { throw CloudError.noSpace }
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    /// Belongs on a thread for downloads.
    func download(_ work: Work, _ room: CopyRoom, _ watch: SourceWatch, _ checkpoint: () throws -> Void) throws -> SourceFile {
        let path = work.path, start = ContinuousClock.now
        meter.log(.downloading(work.item.contentSize), path)
        meter.change { $0.downloadsRunning += 1 }
        defer { meter.change { $0.downloadsRunning -= 1 } }
        let file = try work.source.access.open(path, watch: watch, room) {
            try watch.waiting { try hook(.downloading(path)) }
            try checkpoint()
        }
        let size = file.facts.size
        guard cloud.session.photoArrived(path, size: size) else { return file }
        meter.log(.downloaded(size, .now - start), path)
        meter.change {
            $0.downloadsDone += 1
            $0.downloadedBytes += size
        }
        return file
    }
}
