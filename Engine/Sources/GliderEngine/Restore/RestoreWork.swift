import Foundation
import Synchronization

/// One restore under way.
final class RestoreWork: Sendable {
    typealias Unit = RestorePlan.Unit

    /// What became of a folder that others are in.
    private enum Place {
        case at(RelativePath)
        case skipped, failed
    }

    private let plan: RestorePlan
    private let choices: RestoreChoices
    private let reader: CopyReader
    private let folders: [RestoreFolder]
    private let meter: ProgressMeter
    private let gate: PauseGate
    private let conflicts: [RestorePlan.Conflict.ID: RestorePlan.Conflict]
    private let result = Mutex(RestoreReport())
    private let counter = Mutex(0)
    private let places = Mutex<[RestorePlan.Conflict.ID: Place]>([:])
    /// Get their dates, permissions and flags once nothing more goes into them.
    private let created = Mutex<[(root: Int, path: RelativePath, facts: Catalog.Version)]>([])

    init(
        _ plan: RestorePlan, _ choices: RestoreChoices, _ reader: CopyReader, _ folders: [RestoreFolder], _ meter: ProgressMeter,
        _ gate: PauseGate
    ) {
        self.plan = plan
        self.choices = choices
        self.reader = reader
        self.folders = folders
        self.meter = meter
        self.gate = gate
        conflicts = Dictionary(plan.conflicts.map { ($0.id, $0) }) { first, _ in first }
    }

    var report: RestoreReport { result.withLock { $0 } }

    func run() async throws {
        var failure: (any Error)?
        do {
            try await onPool { [self] job in
                for unit in plan.folders {
                    try gate.checkpoint(job)
                    try reportingProblems(of: unit) { try makeFolder(unit) }
                }
            }
            _ = try await concurrently(plan.items) { [self] unit in try await restore(unit) }
        } catch { failure = error }
        // On its own, because folders must not stay closed after a cancellation.
        await Task { [self] in try? await onPool { [self] _ in finishFolders() } }.value
        if let failure { throw failure }
    }

    private func onPool<Value: Sendable>(_ work: @escaping @Sendable (IOJob) throws -> Value) async throws -> Value {
        try await reader.pool.run(stallLimit: reader.stallLimit, work)
    }

    // MARK: Results

    private func fullPath(_ entry: Catalog.Entry) -> RelativePath { reader.places.fullPath(of: entry) }

    private func add(_ reason: RestoreProblem, _ path: RelativePath) {
        result.withLock { $0.problems.append(.init(path: path, reason: reason)) }
        meter.change { $0.errors += 1 }
        meter.log(.notRestored(reason), path)
    }

    /// Notes a problem and goes on. Anything else ends the restore.
    private func reportingProblems(of unit: Unit, _ work: () throws -> Void) throws {
        do { try work() } catch let problem as RestoreProblem {
            places.withLock { $0[unit.id] = .failed }
            // Without an entry, the items in the folder tell.
            if let entry = unit.top { add(problem, fullPath(entry)) }
        }
    }

    private func noteRenamed(_ unit: Unit, _ path: RelativePath) {
        let url = folders[unit.id.root].url(of: path)
        let original = unit.top.map(fullPath) ?? unit.path
        result.withLock { $0.renamed.append(.init(path: original, url: url)) }
    }

    private func choice(_ unit: Unit) -> ConflictChoice { choices.items[unit.id] ?? choices.others }

    /// The place of a unit, with the folder above it where it really is. Returns nothing if that was skipped.
    private func target(of unit: Unit) throws -> RelativePath? {
        guard let parent = unit.path.parent else { return unit.path }
        switch places.withLock({ $0[.init(root: unit.id.root, path: parent)] }) {
        case .at(let path): return try path.appending(Array(unit.path.name))
        case .skipped: return nil
        case .failed, nil: throw RestoreProblem.missingFolder
        }
    }

    // MARK: Folders

    private func makeFolder(_ unit: Unit) throws {
        let root = folders[unit.id.root]
        func note(_ place: Place) { places.withLock { $0[unit.id] = place } }
        guard var path = try target(of: unit) else { return note(.skipped) }
        // Only this user can enter a folder until its contents are complete.
        let mode: mode_t = unit.entries.isEmpty ? 0o755 : 0o700
        if let found = try RestoreFolder.writing({ try root.facts(at: path) }) {
            // Folders that are there keep their time and permissions.
            if found.kind == .folder { return note(.at(path)) }
            guard let conflict = conflicts[unit.id] else { throw RestoreProblem.placeTaken }
            switch choice(unit) {
            case .skip:
                result.withLock { $0.skipped.append(root.url(of: path)) }
                return note(.skipped)
            case .keepBoth:
                path = try root.publishNextTo(path) { try root.makeFolder($0, mode) }
                noteRenamed(unit, path)
            case .replace:
                try root.replaceWithFolder(conflict.existing, at: path, mode, aside: nextName())
            }
        } else {
            try root.makeFolder(path, mode)
        }
        note(.at(path))
        guard let entry = unit.entries.first else { return }
        created.withLock { $0.append((unit.id.root, path, entry.version)) }
        result.withLock { $0.restored.add(.folder, size: 0) }
    }

    /// Contents before their folder, or a read-only folder would keep its contents out.
    private func finishFolders() {
        for (root, path, version) in created.withLock({ $0 }).reversed() { finishFolder(folders[root].folder, path, version) }
    }

    private func finishFolder(_ folder: OpenFolder, _ path: RelativePath, _ version: Catalog.Version) {
        setAttributes(folder, path, version, mode: version.restoredMode)
        setFinderFlags(folder, path, version)
    }

    private func setAttributes(_ folder: OpenFolder, _ path: RelativePath, _ version: Catalog.Version, mode: mode_t?) {
        _ = folder.setAttributes(
            of: path, modifiedNanoseconds: version.modifiedNanoseconds, createdNanoseconds: version.createdNanoseconds, mode: mode)
    }

    private func setFinderFlags(_ folder: OpenFolder, _ path: RelativePath, _ version: Catalog.Version) {
        if let flags = version.finderFlags, !flags.isEmpty { _ = folder.setFinderFlags(of: path, flags) }
    }

    // MARK: Files, links and packages

    private func restore(_ unit: Unit) async throws {
        let files = unit.entries.filter { $0.version.kind != .folder && !$0.isGone }
        let portion = ProgressPortion(
            files: files.count, bytes: files.reduce(0) { $0 + ($1.version.kind == .file ? $1.version.size : 0) }, of: meter)
        defer { portion.giveUp() }
        do {
            try await restore(unit, portion)
        } catch let problem as RestoreProblem {
            add(problem, unit.isPackage ? packagePath(unit) : fullPath(unit.entries[0]))
        }
        portion.finish()
    }

    private func restore(_ unit: Unit, _ portion: ProgressPortion) async throws {
        let root = folders[unit.id.root]
        guard let path = try target(of: unit) else { return }
        let existing = try await onPool { _ in try RestoreFolder.writing { try root.facts(at: path) } }
        guard existing != nil else {
            guard let staged = try await stage(unit, portion) else { return }
            _ = try await publish(unit, staged) { name in
                try root.publish(name, at: path)
                return path
            }
            return
        }
        guard let conflict = conflicts[unit.id] else { throw RestoreProblem.placeTaken }
        let choice = choice(unit)
        let isSame = try await onPool { [self] job in try isIdentical(unit, at: path, root, withMetadata: choice == .replace, job) }
        if isSame {
            result.withLock { $0.identical += 1 }
            return
        }
        switch choice {
        case .skip: result.withLock { $0.skipped.append(root.url(of: path)) }
        case .keepBoth:
            guard let staged = try await stage(unit, portion) else { return }
            let new = try await publish(unit, staged) { name in
                try root.publishNextTo(path) { try root.publish(name, at: $0) }
            }
            noteRenamed(unit, new)
        case .replace:
            guard conflict.canBeReplaced else { throw RestoreProblem.folderInTheWay }
            guard let staged = try await stage(unit, portion) else { return }
            // What is there may be better than a part of the backup.
            guard staged.isComplete else { throw RestoreProblem.incompletePackage }
            _ = try await publish(unit, staged) { [self] name in
                let old = try root.replace(conflict.existing, at: path, with: name)
                try keepUnknownFiles(old, of: unit, at: path, in: root)
                return path
            }
        }
    }

    /// `move` brings a finished item to its place and returns that.
    private func publish(
        _ unit: Unit, _ staged: Staged, _ move: @escaping @Sendable (RelativePath) throws -> RelativePath
    ) async throws -> RelativePath {
        let path = try await onPool { [self] _ in
            let path = try move(staged.name)
            // Only now, because a locked file or a read-only folder could not be moved.
            for entry in unit.entries where entry.version.kind != .folder {
                setFinderFlags(folders[unit.id.root].folder, unit.pathInPackage(of: entry).map(path.appending) ?? path, entry.version)
            }
            if unit.isPackage, let top = unit.entries.first(where: { packagePath(unit) == fullPath($0) }) {
                finishFolder(folders[unit.id.root].folder, path, top.version)
            }
            return path
        }
        result.withLock { result in
            result.restored += staged.total
            result.attributeLosses += staged.attributeLosses
        }
        for entry in unit.entries where entry.version.kind != .folder && !entry.isGone { meter.log(.restored(entry.version.size), fullPath(entry)) }
        return path
    }

    private func packagePath(_ unit: Unit) -> RelativePath {
        // Entries of one package share the path up to its name.
        let full = fullPath(unit.entries[0]), depth = unit.path.components.count + unit.strip
        return full.andParents.first { $0.components.count == depth } ?? full
    }

    /// A replaced package may contain files that were never backed up. Then it stays, under another name.
    private func keepUnknownFiles(_ old: RelativePath, of unit: Unit, at path: RelativePath, in root: RestoreFolder) throws {
        guard unit.isPackage, try root.temporary.find(old)?.kind == .folder else { return }
        let known = Set(unit.entries.compactMap { unit.pathInPackage(of: $0)?.looselySpelled })
        guard try root.contents(ofTemporary: old).contains(where: { !known.contains($0.looselySpelled) }) else { return }
        let kept = try root.publishNextTo(path, label: "previous") { try root.publish(old, at: $0) }
        result.withLock { $0.keptPackages.append(root.url(of: kept)) }
    }

    // MARK: Comparing

    /// Reads what is there. A file that is only in iCloud is not downloaded for that and counts as different.
    private func isIdentical(
        _ unit: Unit, at path: RelativePath, _ root: RestoreFolder, withMetadata: Bool, _ job: IOJob
    ) throws -> Bool {
        do {
            return try unit.entries.allSatisfy { entry in
                let path = unit.pathInPackage(of: entry).map(path.appending) ?? path
                guard let (kind, facts) = try root.facts(at: path), kind == entry.version.kind else { return false }
                if withMetadata, kind != .folder {
                    guard FileFacts.isSameSourceTime(facts.modifiedNanoseconds, entry.version.modifiedNanoseconds),
                          kind == .link || facts.mode & 0o777 == entry.version.restoredMode else { return false }
                }
                switch entry.version.kind {
                case .folder: return true
                case .link: return try root.folder.readLink(path) == entry.version.linkTarget
                case .file:
                    guard facts.size == entry.version.size else { return false }
                    let file = try root.folder.openFile(path)
                    defer { close(file) }
                    return try Checksum.sha256(checkpoint: { try gate.checkpoint(job) }) { buffer in
                        let count = Darwin.read(file, buffer.baseAddress, buffer.count)
                        guard count >= 0 else { throw root.folder.error(errno) }
                        return count
                    } == entry.version.sha256
                }
            }
        } catch DestinationError.failed { return false }
    }

    // MARK: Building up

    /// A complete and checked item in the temporary folder.
    private struct Staged {
        let name: RelativePath
        var total = ChangePlan.Total()
        var attributeLosses: [RelativePath] = []
        /// False if something in a package could not be restored.
        var isComplete = true
    }

    private func nextName() -> RelativePath {
        let number = counter.withLock { counter in
            counter += 1
            return counter
        }
        return try! RelativePath("\(number)")
    }

    /// Returns nothing if not a single file of a package could be restored.
    private func stage(_ unit: Unit, _ portion: ProgressPortion) async throws -> Staged? {
        let temporary = folders[unit.id.root].temporary
        guard unit.isPackage else { return try await stage(unit.entries[0], in: temporary, portion) }

        var package = Staged(name: nextName())
        let entries = unit.entries.sorted { $0.path < $1.path }
        let inside = entries.compactMap { entry in unit.pathInPackage(of: entry).map { (entry, package.name.appending($0)) } }
        try await onPool { [package] _ in
            let needed = Set(inside.flatMap { entry, path in entry.version.kind == .folder ? path.andParents : Array(path.andParents.dropFirst()) })
            for path in needed.union([package.name]).sorted() {
                let parent = try path.parent.map { try temporary.folder($0) } ?? temporary
                guard temporary.makeFolder(path, in: parent) == 0 else { throw RestoreFolder.problem(errno) }
            }
        }
        let results = try await concurrently(inside.filter { $0.0.version.kind != .folder }) { [self] entry, path in
            do {
                let staged = try await stage(entry, in: temporary, portion)
                try await onPool { _ in try RestoreFolder.writing { try temporary.renameToFreeName(staged.name, path) } }
                return Optional(staged)
            } catch let problem as RestoreProblem {
                add(problem, fullPath(entry))
                return nil
            }
        }
        for staged in results {
            guard let staged else {
                package.isComplete = false
                continue
            }
            package.total += staged.total
            package.attributeLosses += staged.attributeLosses
        }
        guard results.isEmpty || results.contains(where: { $0 != nil }) else { return nil }
        let folders = entries.filter { $0.version.kind == .folder }
        for folder in folders { package.total.add(.folder, size: folder.version.size) }
        try await onPool { [self] _ in
            for (entry, path) in inside.reversed() where entry.version.kind == .folder { finishFolder(temporary, path, entry.version) }
        }
        return package
    }

    private func stage(_ entry: Catalog.Entry, in temporary: OpenFolder, _ portion: ProgressPortion) async throws -> Staged {
        var staged = Staged(name: nextName())
        staged.total.add(entry.version.kind, size: entry.version.size)
        let version = entry.version
        if version.kind == .link {
            // The catalog has everything a link consists of.
            try await onPool { [self, staged] _ in
                guard symlinkat(version.linkTarget!.map(CChar.init(bitPattern:)) + [0], temporary.descriptor, staged.name.cString) == 0 else {
                    throw RestoreFolder.problem(errno)
                }
                setAttributes(temporary, staged.name, version, mode: nil)
            }
            return staged
        }
        let hasAttributes = try await reader.find(entry) { [self, staged] place, job in
            try copy(entry, from: place, to: staged.name, in: temporary, portion, job)
        }
        if !hasAttributes { staged.attributeLosses = [fullPath(entry)] }
        return staged
    }

    /// Returns false if some extended attributes are missing.
    private func copy(
        _ entry: Catalog.Entry, from place: DestinationPlace, to name: RelativePath, in temporary: OpenFolder,
        _ portion: ProgressPortion, _ job: IOJob
    ) throws -> Bool {
        let file = try RestoreFolder.writing { try temporary.createFile(name) }
        var isOpen = true, count: Int64 = 0, hasAttributes = true
        do {
            // The order matters on a share, see `DestinationStore.stage`.
            if temporary.isNetwork { temporary.uncache(file, at: name) }
            try reader.read(entry, at: place, checkpoint: { try gate.checkpoint(job) }) { block in
                var written = 0
                while written < block.count {
                    let result = write(file, block.baseAddress! + written, block.count - written)
                    if result >= 0 { written += result } else if errno != EINTR { throw RestoreFolder.problem(errno) }
                }
                count += Int64(block.count)
                portion.read(block.count)
            } attributes: { attributes in
                // Attributes the original did not have were added by someone else.
                guard let expected = entry.version.attributesSHA256 else { return }
                hasAttributes = attributes.checksum() == expected
                for name in attributes.names ?? [] {
                    if let value = attributes.value(of: name), fsetxattr(file, name, value, value.count, 0, 0) == 0 { continue }
                    hasAttributes = false
                }
            }
            guard fsync(file) == 0 else { throw RestoreFolder.problem(errno) }
            isOpen = false
            guard close(file) == 0 else { throw RestoreFolder.problem(errno) }
            setAttributes(temporary, name, entry.version, mode: entry.version.restoredMode)
            return hasAttributes
        } catch {
            if isOpen { close(file) }
            try? temporary.remove(name)
            portion.takeBack(count)
            throw error
        }
    }
}

extension RestorePlan.Unit {
    /// Relative to the package. Empty for the package itself and for anything that is not in one.
    func pathInPackage(of entry: Catalog.Entry) -> RelativePath? {
        isPackage ? entry.path.dropping(path.components.count + strip - 1) : nil
    }

    /// Where an entry of this unit goes, below the root.
    func target(of entry: Catalog.Entry) -> RelativePath { pathInPackage(of: entry).map(path.appending) ?? path }
}

extension Catalog.Entry {
    /// Links are complete in the catalog.
    var isGone: Bool { location == .removed && version.kind == .file }
}

extension Catalog.Version {
    /// Set-user-ID and similar bits are left out, because a backup on a share is not trustworthy enough.
    var restoredMode: mode_t { mode_t(mode & 0o777) }
}
