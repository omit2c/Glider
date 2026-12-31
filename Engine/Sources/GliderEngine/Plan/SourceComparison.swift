/// Compares one source with what `Current` holds of it.
struct SourceComparison: Sendable {
    typealias Item = ChangePlan.Item

    /// What becomes of an entry that the scan did not find.
    private enum Fate {
        /// May leave `Current`: gone at the source now, or already since an earlier run.
        case removable
        case kept
        /// Makes room for an item.
        case cleared
    }

    var plan: ChangePlan.Source
    private let skipsOnline: Bool
    private let isSameFolder: Bool
    private let mayBeEmpty: Bool
    private let damaged: [Catalog.Entry.ID: RestoreProblem]
    private let moves: [RelativePath: Catalog.Entry]
    private let uncounted: Set<RelativePath>
    /// Everything in `Current`, at most one entry per path.
    private let entries: [Catalog.Entry]
    private let positions: [RelativePath: Int]
    private var wasFound: [Bool]
    private var places: [RelativePath: ChangePlan.OutOfScope.Reason] = [:]
    /// Packages that exist only in iCloud, in any spelling. What the catalog knows of their contents counts
    /// as found.
    private var offloadedPackages: Set<[UInt8]> = []
    private var sourceWasFound = false
    private var hasContents = false

    init(_ source: KnownSource, skipsOnline: Bool) {
        plan = ChangePlan.Source(name: source.name)
        self.skipsOnline = skipsOnline
        isSameFolder = source.isSameFolder
        mayBeEmpty = source.mayBeEmpty
        damaged = source.damaged
        moves = source.moves
        uncounted = source.uncounted
        entries = source.retained.isEmpty ? source.open : source.open + source.retained
        positions = Dictionary(entries.enumerated().map { ($1.path, $0) }) { first, _ in first }
        wasFound = Array(repeating: false, count: entries.count)
    }

    // MARK: During the scan

    /// Returns true if the last backup had found something here, too.
    mutating func add(_ path: RelativePath?, _ facts: FileFacts) -> Bool {
        guard let path else {
            sourceWasFound = true
            return false
        }
        hasContents = true
        let position = positions[path]
        if let position { wasFound[position] = true }
        let previous = position.map { entries[$0] }, wasThere = previous.map { $0.endRun == nil } ?? false

        var change: Item.Change? = .new
        if let previous, previous.endRun == nil { change = Self.change(from: previous.version, to: facts) }
        // What may not be downloaded cannot be copied again. The check goes on reporting it.
        if let previous, change == nil && !(skipsOnline && facts.isOffloaded) || change == .verifyAtSource,
           facts.kind != .folder, let problem = damaged[previous.id] {
            change = .repair(isMissing: problem == .missing)
        }
        guard let change else {
            plan.summary.unchanged.add(facts.kind, size: facts.size)
            return wasThere
        }
        let item = Item(path: path, facts: facts, change: change, previous: previous)
        if skipsOnline, item.needsDownload {
            plan.skippedOnline.append(ScannedEntry(path: path, facts: facts))
            plan.summary.onlineOnly.add(facts.kind, size: facts.size)
            if previous?.version.kind == .folder { places[path] = .onlineOnly }
        } else {
            plan.items.append(item)
        }
        return wasThere
    }

    /// The time of the folder has to tell whether anything has changed.
    mutating func addOffloadedPackage(_ path: RelativePath, _ facts: FileFacts) {
        hasContents = true
        offloadedPackages.insert(SearchText.fold(path.bytes))
        let position = positions[path]
        if let position { wasFound[position] = true }
        if let position, entries[position].endRun == nil, Self.change(from: entries[position].version, to: facts) == nil {
            plan.summary.unchanged.add(.folder, size: 0)
            return
        }
        plan.summary.onlineOnly.add(.folder, size: 0)
        let entry = ScannedEntry(path: path, facts: facts)
        if skipsOnline { plan.skippedOnline.append(entry) } else { plan.offloadedPackages.append(entry) }
    }

    mutating func skip(_ path: RelativePath?, _ reason: SkipReason) {
        guard let path else { return }
        plan.skipped.append(.init(path: path, reason: reason))
        places[path] = .skipped(reason)
        if reason == .excluded { plan.summary.excludedItems += 1 }
    }

    /// The table "Detecting changes" of the implementation plan. Returns nil if nothing changed.
    private static func change(from old: Catalog.Version, to facts: FileFacts) -> Item.Change? {
        guard old.kind == facts.kind else { return .kindChanged }
        let sameTime = FileFacts.isSameSourceTime(old.modifiedNanoseconds, facts.modifiedNanoseconds)
        if facts.kind == .folder { return sameTime && old.mode == facts.mode ? nil : .changed }
        guard sameTime, old.size == facts.size else { return .changed }
        if facts.isOffloaded { return nil }
        let untouched = old.sourceInode == facts.inode
            && old.sourceStatusChangedNanoseconds == facts.statusChangedNanoseconds
        return untouched ? nil : .verifyAtSource
    }

    // MARK: After the scan

    mutating func finish(isComplete: Bool, matcher: RuleMatcher) {
        plan.deletionBlock = deletionBlock(isComplete: isComplete)
        if !offloadedPackages.isEmpty {
            for index in entries.indices where !wasFound[index] {
                guard entries[index].path.andParents.contains(where: { offloadedPackages.contains(SearchText.fold($0.bytes)) })
                else { continue }
                wasFound[index] = true
                if entries[index].endRun == nil { plan.summary.unchanged.add(entries[index].version.kind, size: entries[index].version.size) }
            }
        }
        // Sorted by bytes, everything below a folder is in one piece and behind the folder.
        let missing = entries.indices.filter { !wasFound[$0] }.sorted { entries[$0].path < entries[$1].path }
        var fates = decideFates(of: missing, matcher: matcher)
        resolveItems(missing: missing, fates: &fates)
        keepUnmoved(missing: missing, fates: &fates)
        for index in missing.indices.reversed() where fates[index] == .removable {
            let entry = entries[missing[index]]
            if entry.endRun == nil { plan.deletions.append(entry) }
        }
        count()
    }

    private func deletionBlock(isComplete: Bool) -> ChangePlan.DeletionBlock? {
        if entries.isEmpty { return nil }
        if !sourceWasFound { return .sourceMissing }
        if !isSameFolder { return .sourceReplaced }
        if !isComplete { return .incompleteScan }
        return hasContents || mayBeEmpty ? nil : .sourceEmpty
    }

    private mutating func decideFates(of missing: [Int], matcher: RuleMatcher) -> [Fate] {
        var scope = Scope(source: plan.name, matcher: matcher, places: places)
        var fates = Array(repeating: Fate.removable, count: missing.count)
        var foldersInUse: Set<RelativePath> = []
        // Backwards, so that contents are decided before their folder.
        for index in missing.indices.reversed() {
            let entry = entries[missing[index]]
            guard entry.endRun == nil else { continue }
            if let reason = scope.reasonOutside(entry) {
                plan.outOfScope.append(.init(entry: entry, reason: reason))
            } else if plan.deletionBlock != nil {
                plan.unconfirmed.append(entry)
            } else if foldersInUse.contains(entry.path) {
                plan.outOfScope.append(.init(entry: entry, reason: .holdsOthers))
            } else {
                continue
            }
            fates[index] = .kept
            if let parent = entry.path.parent { foldersInUse.insert(parent) }
        }
        plan.outOfScope.reverse()
        plan.unconfirmed.reverse()
        return fates
    }

    /// Finds out what has to make room for each item, and takes out the items that cannot be published.
    private mutating func resolveItems(missing: [Int], fates: inout [Fate]) {
        let sameNames = entriesWithSpellingsOfNewItems()
        var published: [[UInt8]: RelativePath] = [:]
        var blockedFolders: Set<RelativePath> = []
        var reasons: [Int: ChangePlan.Blocked.Reason] = [:]

        for index in plan.items.indices {
            let item = plan.items[index]
            let spelling = item.previous == nil ? SearchText.fold(item.path.bytes) : nil
            let reason: ChangePlan.Blocked.Reason?
            if let parent = item.path.parent, blockedFolders.contains(parent) {
                reason = .insideBlockedFolder
            } else if let spelling, let other = published[spelling] {
                reason = .sameName(as: other)
            } else if let spelling, let other = sameNames[spelling] {
                if wasFound[other] {
                    reason = .sameName(as: entries[other].path)
                } else {
                    reason = clear(entries[other].path, for: index, missing: missing, fates: &fates)
                }
            } else if let previous = item.previous, (previous.version.kind == .folder) != (item.facts.kind == .folder) {
                reason = clear(previous.path, for: index, missing: missing, fates: &fates)
                if reason == nil { plan.items[index].clearFirst.append(previous) }
            } else if item.change == .new, let old = moves[item.path] {
                reason = clear(old.path, for: index, missing: missing, fates: &fates)
                if plan.items[index].clearFirst.contains(where: { $0.id == old.id }), damaged[old.id] == nil, item.facts.hasSizeAndTime(of: old.version) {
                    plan.items[index].movedFrom = old
                }
            } else {
                reason = nil
            }
            if let reason {
                reasons[index] = reason
                if item.facts.kind == .folder { blockedFolders.insert(item.path) }
            } else if let spelling {
                published[spelling] = item.path
            }
        }

        guard !reasons.isEmpty else { return }
        plan.blocked = plan.items.indices.compactMap { index in
            reasons[index].map { .init(item: plan.items[index], reason: $0) }
        }
        plan.items = plan.items.indices.filter { reasons[$0] == nil }.map { plan.items[$0] }
    }

    /// If nothing takes the new place, the copy in the old one is still needed, with the folders around it.
    private mutating func keepUnmoved(missing: [Int], fates: inout [Fate]) {
        for old in moves.values.sorted(by: { $0.path < $1.path }) {
            for path in old.path.andParents {
                let position = missing.firstIndexInSorted { !(entries[$0].path < path) }
                guard position < missing.count, entries[missing[position]].path == path, fates[position] == .removable else { continue }
                // The folders only matter if the copy itself stays.
                if path != old.path, !plan.outOfScope.contains(where: { $0.entry.id == old.id }) { continue }
                fates[position] = .kept
                plan.outOfScope.append(.init(entry: entries[missing[position]], reason: path == old.path ? .skipped(.notConfirmed) : .holdsOthers))
            }
        }
    }

    /// Looks only for names the scan found for the first time. Everything else has its place in
    /// `Current` already.
    private func entriesWithSpellingsOfNewItems() -> [[UInt8]: Int] {
        guard !entries.isEmpty else { return [:] }
        let new = Set(plan.items.lazy.filter { $0.previous == nil }.map { SearchText.fold($0.path.bytes) })
        guard !new.isEmpty else { return [:] }
        var found: [[UInt8]: Int] = [:]
        for index in entries.indices {
            let spelling = SearchText.fold(entries[index].path.bytes)
            // A spelling that still exists at the source matters more than one that is gone.
            if new.contains(spelling), found[spelling] == nil || wasFound[index] { found[spelling] = index }
        }
        return found
    }

    /// Lets the missing entries at and below a path make room for an item, contents before their
    /// folder. Changes nothing if that is not allowed.
    private mutating func clear(
        _ path: RelativePath, for item: Int, missing: [Int], fates: inout [Fate]
    ) -> ChangePlan.Blocked.Reason? {
        func position(of bytes: [UInt8]) -> Int {
            missing.firstIndexInSorted { !entries[$0].path.bytes.lexicographicallyPrecedes(bytes) }
        }
        let prefix = path.bytes + [RelativePath.slash]
        var affected: [Int] = []
        var next = position(of: prefix)
        while next < missing.count, entries[missing[next]].path.bytes.starts(with: prefix) {
            affected.append(next)
            next += 1
        }
        affected.reverse()
        let own = position(of: path.bytes)
        if own < missing.count, entries[missing[own]].path == path { affected.append(own) }
        affected.removeAll { fates[$0] == .cleared }

        // An old spelling may have left already, together with the folder above it.
        if affected.isEmpty, path != plan.items[item].path { return nil }
        if let block = plan.deletionBlock { return .needsDeletion(block) }
        guard affected.allSatisfy({ fates[$0] == .removable }) else { return .outOfScopeInTheWay }
        for index in affected { fates[index] = .cleared }
        plan.items[item].clearFirst = affected.map { entries[missing[$0]] }
        return nil
    }

    // MARK: Numbers

    private mutating func count() {
        for item in plan.items {
            let kind = item.facts.kind, size = item.facts.size
            switch item.change {
            case .new where item.movedFrom != nil: plan.summary.moved.add(kind, size: size)
            case .new: plan.summary.new.add(kind, size: size)
            case .changed, .kindChanged: plan.summary.changed.add(kind, size: size)
            case .verifyAtSource: plan.summary.toVerify.add(kind, size: size)
            case .repair: plan.summary.toRepair.add(kind, size: size)
            }
            if item.needsDownload { plan.summary.onlineOnly.add(kind, size: size) }
            // Nothing is lost if a copy gets another place, so that needs no protection.
            for entry in item.clearFirst where entry.path != item.path && entry.id != item.movedFrom?.id {
                countRemoval(entry)
                if !uncounted.contains(entry.path) { plan.extent.clearances.add(entry) }
            }
            if let previous = item.previous, !item.isPresumedUnchanged, !uncounted.contains(item.path) {
                if previous.version.kind != kind {
                    plan.extent.kindChanges.add(previous)
                } else if kind != .folder {
                    plan.extent.replacements.add(previous)
                }
            }
        }
        for entry in plan.deletions { countRemoval(entry) }
        for blocked in plan.blocked { plan.summary.blocked.add(blocked.item.facts.kind, size: blocked.item.facts.size) }
        for entry in plan.unconfirmed { plan.summary.unconfirmed.add(entry) }
        for kept in plan.outOfScope { plan.summary.outOfScope.add(kept.entry) }
        for entry in entries where entry.endRun == nil && !uncounted.contains(entry.path) { plan.extent.previous.add(entry) }
        var outOfScope = ChangePlan.Total()
        for kept in plan.outOfScope where !uncounted.contains(kept.entry.path) { outOfScope.add(kept.entry) }
        plan.extent.previous.files -= outOfScope.files
        plan.extent.previous.folders -= outOfScope.folders
        plan.extent.previous.bytes -= outOfScope.bytes
    }

    private mutating func countRemoval(_ entry: Catalog.Entry) {
        if !uncounted.contains(entry.path) { plan.extent.removals.add(entry) }
        if entry.endRun == nil { plan.summary.removed.add(entry) }
    }
}

/// Tells whether a path that the scan did not find is still meant to be backed up. Remembers the
/// answers for folders, so that a large tree does not check its upper folders again and again.
private struct Scope {
    private enum Answer {
        case inside(RuleDecision)
        case outside(ChangePlan.OutOfScope.Reason)
    }

    let source: RelativePath
    let matcher: RuleMatcher
    let places: [RelativePath: ChangePlan.OutOfScope.Reason]
    private var folders: [RelativePath: Answer] = [:]

    init(source: RelativePath, matcher: RuleMatcher, places: [RelativePath: ChangePlan.OutOfScope.Reason]) {
        self.source = source
        self.matcher = matcher
        self.places = places
    }

    mutating func reasonOutside(_ entry: Catalog.Entry) -> ChangePlan.OutOfScope.Reason? {
        if case .outside(let reason) = answer(for: entry.path, isFolder: entry.version.kind == .folder) { reason } else { nil }
    }

    private mutating func answer(for path: RelativePath, isFolder: Bool) -> Answer {
        if isFolder, let known = folders[path] { return known }
        let answer = decide(path, isFolder: isFolder)
        if isFolder { folders[path] = answer }
        return answer
    }

    private mutating func decide(_ path: RelativePath, isFolder: Bool) -> Answer {
        if let reason = places[path] { return .outside(reason) }
        var above = RuleDecision.include
        if let parent = path.parent {
            switch answer(for: parent, isFolder: true) {
            case .inside(let decision): above = decision
            case .outside(let reason): return .outside(reason)
            }
        }
        let decision = matcher.decision(for: source.appending(path), isFolder: isFolder, parent: above)
        return decision == .exclude ? .outside(.skipped(.excluded)) : .inside(decision)
    }
}

extension Array {
    /// The first position for which the condition holds, if it holds for all later ones too.
    fileprivate func firstIndexInSorted(where condition: (Element) -> Bool) -> Int {
        var low = 0, high = count
        while low < high {
            let middle = (low + high) / 2
            if condition(self[middle]) { high = middle } else { low = middle + 1 }
        }
        return low
    }
}
