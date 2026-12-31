import Foundation
import GliderEngine
import Observation

/// All presets and what is going on with them. The window and the menu bar show the same instance.
@MainActor @Observable public final class AppModel {
    public private(set) var presets: [PresetModel] = []
    /// Presets that Glider cannot read. They are left alone.
    public private(set) var unreadablePresets: [(file: URL, error: PresetError)] = []
    public private(set) var profiles = RuleProfile.builtIn
    private var isLoaded = false
    /// Something with Glider's own files went wrong.
    public var problem: (any Error)?
    /// Whether the Mac may fall asleep while something runs.
    public let sleep = SleepPolicy()

    @ObservationIgnored let files: AppFiles
    @ObservationIgnored let presetFiles: PresetFiles
    @ObservationIgnored let cloud: any CloudAccess
    /// Empty if this version of macOS does not say enough about it.
    @ObservationIgnored let photos: (any PhotoLibrary)?
    @ObservationIgnored private let describe: (any Error) -> String
    @ObservationIgnored private var macID: String?
    @ObservationIgnored private var queue: [BackupRequest] = []
    @ObservationIgnored var running: [PresetModel] = []
    @ObservationIgnored let destinations: any DestinationAccess
    /// For the autopilot: a preset was changed or has nothing to do any more.
    @ObservationIgnored var changed: ((_ byUser: Bool) -> Void)?
    @ObservationIgnored var backupEnded: ((PresetModel, _ isAutomatic: Bool) -> Void)?

    private struct BackupRequest {
        let model: PresetModel
        let approvals: [RelativePath: Approval]
        let acceptingUnclear: Bool
        let isAutomatic: Bool
    }

    public nonisolated static var defaultFolder: URL { URL.applicationSupportDirectory.appending(path: "Glider") }

    /// `describe` turns an error into a text for the user.
    public convenience init(
        folder: URL = defaultFolder, cloud: any CloudAccess = ICloudAccess(), photos: (any PhotoLibrary)? = nil,
        describe: @escaping (any Error) -> String = { "\($0)" }
    ) {
        self.init(folder: folder, cloud: cloud, photos: photos, destinations: Destinations(), describe: describe)
    }

    init(
        folder: URL, cloud: any CloudAccess = ICloudAccess(), photos: (any PhotoLibrary)? = nil, destinations: any DestinationAccess,
        describe: @escaping (any Error) -> String = { "\($0)" }
    ) {
        self.destinations = destinations
        files = AppFiles(folder: folder)
        presetFiles = PresetFiles(files.presets)
        self.cloud = cloud
        self.photos = photos
        self.describe = describe
    }

    /// Checks the local preset directory without decoding presets or opening their destinations.
    public var hasPresetFiles: Bool { (try? files.presets.hasFiles()) ?? true }

    public func load() async {
        do {
            profiles = try ProfileFile(url: files.profiles).load()
            let contents = try presetFiles.load()
            unreadablePresets = contents.problems
            presets = contents.presets.map(PresetModel.init)
        } catch { problem = error }
        for model in presets {
            model.attempt = (try? Data(contentsOf: files.attempt(model.id))).flatMap { try? JSONDecoder().decode(Attempt.self, from: $0) }
            await refresh(model)
        }
        isLoaded = true
    }

    /// Returns once the presets are there, for whoever comes in while Glider is starting.
    public func loaded() async { await wait { $0.isLoaded } }

    public func model(_ id: Preset.ID?) -> PresetModel? { presets.first { $0.id == id } }
    public var isWorking: Bool { presets.contains(where: \.isBusy) }

    /// Returns once nothing runs and nothing waits for its turn.
    public func idle() async { await wait { !$0.isWorking } }

    private func wait(until condition: (AppModel) -> Bool) async {
        while !condition(self) {
            await withCheckedContinuation { continuation in
                withObservationTracking { _ = condition(self) } onChange: { continuation.resume() }
            }
        }
    }

    func writer() throws -> Writer {
        let id = try macID ?? files.macID()
        macID = id
        return Writer(macID: id, macName: Host.current().localizedName ?? "Mac")
    }

    // MARK: Presets

    /// Adds a new preset or replaces a known one. Not while something runs for it.
    @discardableResult
    public func save(_ preset: Preset) throws -> PresetModel {
        try presetFiles.save(preset)
        defer { changed?(true) }
        if let model = model(preset.id) {
            let isOtherSet = model.preset.backupSetID != preset.backupSetID
            model.preset = preset
            sort()
            if isOtherSet {
                forgetResults(of: model)
                Task { await refresh(model) }
            }
            return model
        }
        let model = PresetModel(preset)
        presets.append(model)
        sort()
        if preset.backupSetID != nil { Task { await refresh(model) } }
        return model
    }

    /// Small changes, also while a backup runs. They apply to the next one.
    public func change(_ model: PresetModel, _ body: (inout Preset) -> Void) {
        var preset = model.preset
        body(&preset)
        guard preset != model.preset else { return }
        do {
            try presetFiles.save(preset)
            model.preset = preset
            changed?(false)
        } catch { problem = error }
    }

    /// A new schedule counts from now, so that it has not missed anything yet.
    public func setAutomation(_ automation: Automation, of model: PresetModel) {
        change(model) {
            let isNew = automation.schedule != $0.automation?.schedule
            $0.automation = automation
            if isNew { $0.automation?.since = .now }
        }
        changed?(true)
    }

    /// Starts a backup set of its own.
    @discardableResult
    public func duplicate(_ model: PresetModel, name: String) throws -> PresetModel {
        var copy = Preset(name: name, sources: model.preset.sources, destination: model.preset.destination, strategy: model.preset.strategy)
        let old = model.preset
        copy.takeSettings(from: old)
        copy.destinationShare = old.destinationShare
        return try save(copy)
    }

    /// Backups at the destination stay, and so does the catalog.
    public func remove(_ model: PresetModel) throws {
        guard !model.isBusy else { return }
        try presetFiles.remove(model.id)
        try? FileManager.default.removeItem(at: files.attempt(model.id))
        presets.removeAll { $0.id == model.id }
    }

    private func sort() {
        presets.sort { $0.preset.name.localizedStandardCompare($1.preset.name) == .orderedAscending }
    }

    private func forgetResults(of model: PresetModel) {
        (model.report, model.failure, model.cleanupReport, model.integrityReport) = (nil, nil, nil, nil)
        (model.runs, model.lastComplete, model.omissions, model.found, model.photos, model.missingPhotos, model.foundHiddenPhotos) = ([], nil, [], [], nil, [], nil)
        model.health = BackupHealth()
        (model.space, model.spaceHistory, model.storage) = (nil, SpaceHistory(), nil)
        (model.statistics, model.hasOldStatistics) = (nil, true)
        setAttempt(nil, of: model)
    }

    // MARK: Rules

    public func save(_ profiles: [RuleProfile]) {
        self.profiles = profiles
        do { try ProfileFile(url: files.profiles).save(profiles) } catch { problem = error }
    }

    /// Who is affected by a change of this profile.
    public func presets(using profile: RuleProfile.ID) -> [PresetModel] {
        presets.filter { $0.preset.profileIDs.contains(profile) }
    }

    /// Whoever turns on a profile wants its rules, so all of them start turned on. A choice made before stays, and so
    /// do the rules if another preset uses them, because its backup would change without anybody noticing.
    public func setProfile(_ id: RuleProfile.ID, isOn: Bool, in model: PresetModel) {
        if isOn, presets(using: id).isEmpty, let index = profiles.firstIndex(where: { $0.id == id }),
           !profiles[index].rules.contains(where: \.isEnabled) {
            var new = profiles
            for rule in new[index].rules.indices { new[index].rules[rule].isEnabled = true }
            save(new)
        }
        change(model) {
            $0.profileIDs.removeAll { $0 == id }
            if isOn { $0.profileIDs.append(id) }
        }
    }

    public func exclude(_ path: RelativePath, in model: PresetModel) {
        change(model) { $0.exclude(path) }
    }

    /// The rule belongs to this preset alone, because others may share its profiles.
    public func exclude(_ rule: Rule.Kind, in model: PresetModel) {
        if case .path(let path) = rule { return exclude(path, in: model) }
        change(model) {
            if let index = $0.rules.firstIndex(where: { $0.kind == rule }) {
                $0.rules[index].isEnabled = true
            } else {
                $0.rules.append(Rule(kind: rule))
            }
        }
    }

    public func ignore(_ suggestion: FolderSuggestion, in model: PresetModel) {
        change(model) { if !$0.ignoredSuggestions.contains(suggestion.path) { $0.ignoredSuggestions.append(suggestion.path) } }
    }

    /// The file may be missing from now on without making a backup incomplete.
    public func accept(_ item: OmittedItem, in model: PresetModel) {
        guard item.canBeAccepted else { return }
        change(model) { if !$0.acceptedOmissions.contains(item.path) { $0.acceptedOmissions.append(item.path) } }
        guard model.preset.acceptedOmissions.contains(item.path) else { return }
        for index in model.omissions.indices where model.omissions[index].path.isInside(item.path) { model.omissions[index].isAccepted = true }
    }

    // MARK: What the catalog knows

    /// Opens the local catalog only, so the destination may be away.
    func catalog(of preset: Preset) throws -> Catalog {
        guard let id = preset.backupSetID else { throw DestinationError.noBackupSet }
        let file = files.catalogs.appending(path: "\(id.uuidString).sqlite")
        guard FileManager.default.fileExists(atPath: file.path) else { throw RunFailure.missingCatalog }
        return try Catalog(at: file)
    }

    func refresh(_ model: PresetModel) async {
        guard model.hasBackup else { return }
        model.hasOldStatistics = true
        do {
            let catalog = try catalog(of: model.preset)
            model.runs = try await catalog.runsByFolder().values.filter(\.isBackup).sorted { $0.id > $1.id }
            model.lastComplete = try await catalog.lastCompleteRun()
            model.photos = try await catalog.photoProgress()
            model.missingPhotos = model.photos == nil ? [] : try await catalog.missingPhotos(includesShared: model.preset.photos?.includesShared == true)
            // Without a preset for photos, nobody could do anything about the album.
            model.foundHiddenPhotos = model.photos == nil || model.preset.photos == nil ? nil : try await catalog.hiddenPhotos()
            if let id = model.preset.backupSetID {
                model.health = try await BackupHealth(of: id, catalogFolder: files.catalogs, catalog)
                if model.space == nil, let history = SpaceHistory.read(SpaceHistory.file(for: id, in: files.catalogs)) {
                    (model.space, model.spaceHistory) = (history.samples.last, history)
                }
            }
            if let newest = model.runs.first(where: { [.complete, .omissions].contains($0.status) }) {
                let sources = try await Dictionary(uniqueKeysWithValues: catalog.sources().map { ($0.id, $0.folderName) })
                let accepted = model.preset.acceptedOmissions
                model.omissions = try await catalog.omissions(in: newest.id).compactMap { omission in
                    guard var item = OmittedItem(omission, sources: sources) else { return nil }
                    if item.canBeAccepted, accepted.contains(where: { item.path.isInside($0) }) { item.isAccepted = true }
                    return item
                }
            }
            if case RunFailure.missingCatalog? = model.failure { model.failure = nil }
        } catch { model.failure = error }
    }

    // MARK: Backup

    /// One preset backs up at a time, with many files in parallel. Others wait for their turn, but not for a
    /// destination that is away, for space on this Mac, or while another one is checked.
    public func startBackup(
        _ model: PresetModel, approvals: [RelativePath: Approval] = [:], acceptingUnclear: Bool = false, isAutomatic: Bool = false
    ) {
        guard !model.isBusy, !model.preset.sources.isEmpty else { return }
        model.isQueued = true
        queue.append(BackupRequest(model: model, approvals: approvals, acceptingUnclear: acceptingUnclear, isAutomatic: isAutomatic))
        startNext()
    }

    func startNext() {
        // Whoever waits for space leaves the destination alone.
        let busy = running.filter { $0.job?.progress.phase != .waitingForSpace }
        guard busy.allSatisfy({ [.waitingForDestination, .checking].contains($0.job?.progress.phase) }),
              let index = queue.firstIndex(where: { request in !busy.contains { sharesDestination($0, request.model) } }) else { return }
        let request = queue.remove(at: index)
        running.append(request.model)
        request.model.isQueued = false
        request.model.waiting = nil
        Task {
            await backUp(request)
            running.removeAll { $0 === request.model }
            startNext()
            backupEnded?(request.model, request.isAutomatic)
        }
        // Set right away, so that nothing else can start for this preset.
        request.model.job = request.model.job ?? Job(.backup, sleep: sleep)
    }

    func sharesDestination(_ one: PresetModel, _ other: PresetModel) -> Bool {
        one.preset.destinationVolume == other.preset.destinationVolume
            || one.preset.destination.lastKnownPath == other.preset.destination.lastKnownPath
    }

    private func backUp(_ request: BackupRequest) async {
        let model = request.model
        do {
            let preset = try await upToDate(model, asksForLogin: !request.isAutomatic)
            if let needed = preset.automation?.minimumFreeSpace, let free = await destinations.space(preset)?.free, free < needed {
                throw RunFailure.notEnoughSpace(needed: needed, free: free)
            }
            let coordinator = try coordinator(for: preset, model, approvals: request.approvals, acceptingUnclear: request.acceptingUnclear)
            let wasStopped = model.job?.isStopping == true
            let job = Job(.backup, sleep: sleep) { if $0 { await coordinator.pause() } else { coordinator.resume() } }
            if wasStopped { job.stop() }
            job.phaseChanged = { [weak self] in self?.startNext() }
            model.job = job
            (model.failure, model.cleanupReport) = (nil, nil)
            let report = await job.run(coordinator.progress, coordinator.takeActivity) { await coordinator.run() }
            await finish(model, report, startedAt: job.startedAt)
            job.setPause(nil)
            if [.complete, .omissions].contains(report.status), !job.isStopping {
                await applyRetention(model, job)
                if model.preset.checksParts != false, !job.isStopping { await checkPart(of: model, job) }
                await measureSpace(of: model, isAfterBackup: true)
            }
        } catch {
            model.failure = error
            setAttempt(Attempt(date: .now, outcome: .failed, message: describe(error)), of: model)
        }
        await refresh(model)
        model.job = nil
    }

    /// Connects the server of the destination if that is needed and possible. Fails if it is not there then.
    func connect(_ model: PresetModel, asksForLogin: Bool) async throws {
        guard let folder = try await destinations.connect(model.preset, asksForLogin: asksForLogin) else { return }
        change(model) { $0.destination = folder }
    }

    /// Everything else that is wrong with the destination comes out later, with more to say about it.
    private func connectIfPossible(_ model: PresetModel, asksForLogin: Bool) async throws {
        do { try await connect(model, asksForLogin: asksForLogin) } catch let error as ShareError { throw error } catch {}
    }

    /// Follows folders that were moved, and finds new folders of apps in iCloud Drive.
    func upToDate(_ model: PresetModel, asksForLogin: Bool = true) async throws -> Preset {
        try await connectIfPossible(model, asksForLogin: asksForLogin)
        let old = model.preset
        let new = try await Blocking.run {
            var preset = old
            for index in preset.sources.indices {
                if let folder = preset.sources[index].folder?.refreshed() { preset.sources[index].folder = folder }
            }
            if let folder = preset.destination.refreshed() { preset.destination = folder }
            let folder = preset.destination.locate()
            if preset.destinationVolume != nil, (try? VolumeIdentity(of: folder)) == preset.destinationVolume, let share = ShareAddress(of: folder) {
                preset.destinationShare = share
            }
            if preset.includesCloudApps == true { try preset.addSources(for: CloudFolder.visible()) }
            return preset
        }
        // Changes that would make the preset invalid stay out, and the run says what is wrong.
        guard new != old, new.problems.isEmpty else { return old }
        change(model) {
            $0.sources = new.sources
            $0.destination = new.destination
            $0.destinationShare = new.destinationShare
        }
        return model.preset
    }

    func coordinator(
        for preset: Preset, _ model: PresetModel?, approvals: [RelativePath: Approval] = [:], acceptingUnclear: Bool = false
    ) throws -> RunCoordinator {
        try RunCoordinator(
            preset: preset, profiles: profiles, catalogFolder: files.catalogs, writer: writer(), approvals: approvals,
            acceptingUnclear: acceptingUnclear, cloud: cloud, photos: photos, throttle: model?.throttle,
            connect: { [destinations] in (try? await destinations.connect($0, asksForLogin: false)) ?? nil },
            save: { [presetFiles] preset in
                let saved = try presetFiles.savePlace(from: preset)
                Task { @MainActor in
                    model?.preset.backupSetID = saved.backupSetID
                    model?.preset.destinationVolume = saved.destinationVolume
                    model?.preset.destinationSubfolder = saved.destinationSubfolder
                }
            })
    }

    private func finish(_ model: PresetModel, _ report: RunReport, startedAt: Date) async {
        model.report = report
        model.failure = report.failure
        if !report.suggestions.isEmpty || report.status == .complete { model.found = report.suggestions }
        // The next line of the run may still be on its way to the main thread.
        if let saved = try? presetFiles.load().presets.first(where: { $0.id == model.id }) {
            model.preset.backupSetID = saved.backupSetID
            model.preset.destinationVolume = saved.destinationVolume
            model.preset.destinationSubfolder = saved.destinationSubfolder
        }
        model.omissions = report.omissions.map(OmittedItem.init)
        let outcome: Attempt.Outcome = switch report.status {
        case .complete: .complete
        case .omissions: .omissions
        case .canceled: .canceled
        case .failed, .running: .failed
        }
        setAttempt(Attempt(date: startedAt, outcome: outcome, message: report.failure.map(describe)), of: model)
    }

    /// The preset says how long earlier states stay. The user has seen what that means when choosing it.
    private func applyRetention(_ model: PresetModel, _ job: Job) async {
        do {
            let service = try await cleanupService(model)
            let plan = try await service.plan(.retention(model.preset.retention))
            guard !plan.isEmpty || plan.leftOver > 0 else { return }
            model.cleanupReport = await job.run(service.progress, service.takeActivity) { await service.run(plan) }
        } catch {
            model.cleanupReport = CleanupReport(failure: error)
        }
    }

    /// Reads what is due. The backup itself is complete by now, so if this does not work, the next one tries
    /// again, and nobody has to know.
    private func checkPart(of model: PresetModel, _ job: Job) async {
        guard let check = try? await IntegrityCheck(location(of: model), part: .init(), throttle: model.throttle) else { return }
        job.setPause { if $0 { check.pause() } else { check.resume() } }
        _ = await job.run(check.progress, check.takeActivity) { await check.run() }
    }

    /// Looks at the destination if it is there. Otherwise the last measurement stays.
    private func measureSpace(of model: PresetModel, isAfterBackup: Bool) async {
        guard let id = model.preset.backupSetID, let space = await destinations.space(model.preset), model.preset.backupSetID == id else { return }
        model.space = .init(date: .now, space: space)
        guard isAfterBackup else { return }
        model.spaceHistory.add(space, at: .now)
        do { try model.spaceHistory.write(to: SpaceHistory.file(for: id, in: files.catalogs)) } catch { problem = error }
    }

    /// What the backup takes up, and how much is left. For the page that shows it, because a large catalog takes a
    /// moment.
    public func loadStorage(of model: PresetModel) async {
        guard let id = model.preset.backupSetID else { return }
        if let totals = try? await catalog(of: model.preset).storageTotals(), model.preset.backupSetID == id { model.storage = totals }
        await measureSpace(of: model, isAfterBackup: false)
    }

    /// Reads the whole catalog, so what is known stays until something has changed it.
    public func loadStatistics(of model: PresetModel) async throws {
        guard model.hasOldStatistics, let id = model.preset.backupSetID else { return }
        model.hasOldStatistics = false
        do {
            let new = try await catalog(of: model.preset).statistics().owned(by: model.id)
            if model.preset.backupSetID == id { model.statistics = new }
        } catch {
            model.hasOldStatistics = true
            throw error
        }
    }

    private func setAttempt(_ attempt: Attempt?, of model: PresetModel) {
        model.attempt = attempt
        let file = files.attempt(model.id)
        guard let attempt else {
            try? FileManager.default.removeItem(at: file)
            return
        }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(attempt).write(to: file, options: .atomic)
        } catch { problem = error }
    }

    // MARK: Stopping

    /// Also takes a waiting backup out of the queue.
    public func stop(_ model: PresetModel) {
        if model.isQueued {
            queue.removeAll { $0.model === model }
            model.isQueued = false
        }
        model.job?.stop()
    }

    /// Before Glider quits. Returns once everything has ended, or after the limit. The next run then sorts out
    /// what is left, as after a crash.
    public func stopAll(within limit: Duration = .seconds(30)) async {
        for model in presets { stop(model) }
        let end = ContinuousClock.now + limit
        while presets.contains(where: { $0.job != nil }), ContinuousClock.now < end { try? await Task.sleep(for: .milliseconds(50)) }
    }

    // MARK: Cleanup and check

    func location(of model: PresetModel) async throws -> BackupSetLocation {
        try await connectIfPossible(model, asksForLogin: true)
        return try await Blocking.run { [folder = files.catalogs, preset = model.preset] in try BackupSetLocation(preset, catalogFolder: folder) }
    }

    private func cleanupService(_ model: PresetModel) async throws -> CleanupService {
        try await CleanupService(location(of: model), writer: writer())
    }

    /// What a cleanup would delete. Shown before the user confirms it.
    public func planCleanup(_ action: CleanupAction, of model: PresetModel) async throws -> CleanupPlan {
        try await cleanupService(model).plan(action)
    }

    /// What a shorter period would delete with the next backup.
    public func planRetention(_ retention: Retention, of model: PresetModel) async throws -> CleanupPlan {
        try await planCleanup(.retention(retention), of: model)
    }

    /// Folders that Finder shows in iCloud Drive. The first call makes macOS ask for access.
    public func cloudFolders() async throws -> [CloudFolder] { try await Blocking.run { try CloudFolder.visible() } }

    /// The folders of all OneDrive accounts on this Mac. Does not ask for access yet.
    public func oneDriveFolders() async -> [CloudFolder] { (try? await Blocking.run { CloudFolder.oneDrives() }) ?? [] }
    /// The first call for a service makes macOS ask for access.
    public func check(_ folder: CloudFolder) async throws -> CloudFolder { try await Blocking.run { folder.checked() } }

    /// For the user, who may have to sign in there.
    public func openApp(for service: CloudService) { cloud.openApp(for: service, visibly: true) }

    /// Everything that the preset leaves out now.
    public func excludedFiles(of model: PresetModel) -> CleanupAction { model.preset.excludedFiles(profiles: profiles) }

    /// Photos that are not in the library any more, although Photos has never said that they were deleted. From now on,
    /// the strategy of the preset decides about their copies.
    public func treatMissingAsDeleted(in model: PresetModel) {
        startBackup(model, approvals: [Preset.Source.photosFolder: Approval(deletedPhotos: Set(model.missingPhotos))])
    }

    public func startCleanup(_ plan: CleanupPlan, of model: PresetModel) {
        start(.cleanup, for: model) { [self] in
            let service = try await cleanupService(model), job = model.job!
            let report = await job.run(service.progress, service.takeActivity) { await service.run(plan) }
            model.cleanupReport = report
        }
    }

    public func startCheck(of model: PresetModel) {
        start(.check, for: model) { [self] in
            let check = try await IntegrityCheck(location(of: model), throttle: model.throttle)
            let job = Job(.check, sleep: sleep) { if $0 { check.pause() } else { check.resume() } }
            if model.job?.isStopping == true { job.stop() }
            model.job = job
            model.integrityReport = await job.run(check.progress, check.takeActivity) { await check.run() }
        }
    }

    /// The preset does not warn about the damaged copies any more that are known by now.
    public func markDamageSeen(_ model: PresetModel) {
        guard let id = model.preset.backupSetID else { return }
        do {
            try BackupHealth.markSeen(of: id, catalogFolder: files.catalogs)
            Task { await refresh(model) }
        } catch { problem = error }
    }

    private func start(_ kind: Job.Kind, for model: PresetModel, _ work: @escaping @MainActor () async throws -> Void) {
        guard !model.isBusy else { return }
        model.job = Job(kind, sleep: sleep)
        model.failure = nil
        Task {
            do { try await work() } catch { model.failure = error }
            await refresh(model)
            model.job = nil
            changed?(false)
        }
    }

    // MARK: Catalog from the destination

    /// Brings this Mac up to date, for example after the catalog was lost. `takingOver` is what the user has
    /// seen about the other Mac.
    public func startImport(for model: PresetModel, takingOver seen: WriterRecord? = nil) {
        start(.catalogImport, for: model) { [self] in
            let location = try await location(of: model), writer = try writer()
            _ = try await CatalogImport(location, writer: writer, takingOver: seen, replacingCatalog: true).run()
        }
    }

    /// Continues a backup that this Mac has no preset for. The preset has no sources yet, and `use` gives it the
    /// settings that lie next to the backup.
    public func connect(_ found: FoundBackup, takingOver seen: WriterRecord? = nil) async throws -> (PresetModel, ImportReport, SavedSettings?) {
        let hasCatalog = FileManager.default.fileExists(atPath: files.catalogs.appending(path: "\(found.location.id.uuidString).sqlite").path)
        let report = try await CatalogImport(found.location, writer: writer(), takingOver: seen, replacingCatalog: hasCatalog).run()
        let settings = try? await Blocking.run { try found.location.savedSettings() }
        var preset = found.preset
        if let strategy = report.newestState?.strategy ?? settings?.preset.strategy { preset.strategy = strategy }
        return (try save(preset), report, settings)
    }

    /// Gives a preset the settings of another Mac. Profiles belong to all presets, so one that is different here
    /// does not change. Its rules go into the preset instead.
    public func use(_ settings: SavedSettings, in preset: Preset, now: Date = .now) -> Preset {
        var preset = preset, profiles = profiles
        preset.name = settings.preset.name
        preset.takeSettings(from: settings.preset)
        // Nothing before this was missed on this Mac.
        if preset.automation?.schedule != nil { preset.automation?.since = now }
        let cloud = CloudFolder.container.resolvingSymlinksInPath().path + "/"
        // In the sandbox, Glider only sees the folders of apps that the user has chosen.
        if Sandbox.isActive || !preset.sources.contains(where: { $0.folder?.lastKnownPath.hasPrefix(cloud) == true }) {
            preset.includesCloudApps = nil
        }
        for saved in settings.profiles {
            guard let index = profiles.firstIndex(where: { $0.id == saved.id }) else {
                profiles.append(saved)
                continue
            }
            if profiles[index].activeRules == saved.activeRules { continue }
            if RuleProfile.builtIn.contains(profiles[index]), presets(using: saved.id).isEmpty {
                profiles[index] = profiles[index].withChoices(from: saved)
            } else {
                preset.profileIDs.removeAll { $0 == saved.id }
                let known = Set(preset.rules.map(\.kind))
                preset.rules += saved.rules.filter { $0.isEnabled && !known.contains($0.kind) }.map { Rule(kind: $0.kind) }
            }
        }
        if profiles != self.profiles { save(profiles) }
        return preset
    }

    /// Looks for a backup in the folder the user has chosen: the folder of the backup itself, or one above it.
    public func findBackup(in folder: URL) async throws -> [FoundBackup] {
        let known = Set(presets.compactMap(\.preset.backupSetID))
        return try await Blocking.run { [catalogs = files.catalogs] in
            try FoundBackup.find(in: folder, catalogs: catalogs)
        }.filter { !known.contains($0.location.id) }
    }
}

/// A backup set at a destination that no preset uses.
public struct FoundBackup: Sendable, Identifiable {
    public let name: String
    let location: BackupSetLocation
    let preset: Preset

    public var id: UUID { location.id }

    static func find(in folder: URL, catalogs: URL) throws -> [FoundBackup] {
        var places: [(folder: URL, subfolder: String)] = []
        let parent = folder.deletingLastPathComponent()
        // The user may have chosen the backup itself, "Glider Backups", or the folder with it.
        places.append((parent, folder.lastPathComponent))
        for container in [folder, folder.appending(path: "Glider Backups")] {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: container.path)) ?? []
            let prefix = container == folder ? "" : "Glider Backups/"
            places += names.sorted().filter { !$0.hasPrefix(".") }.map { (folder, prefix + $0) }
        }
        var found: [UUID: FoundBackup] = [:], order: [UUID] = []
        for (folder, subfolder) in places {
            guard let path = try? RelativePath(subfolder), let volume = try? VolumeIdentity(of: folder) else { continue }
            let address = DestinationAddress(folder: folder, subfolder: path, volume: volume)
            guard let location = try? BackupSetLocation.find(at: address, catalogFolder: catalogs), found[location.id] == nil else { continue }
            let name = URL(filePath: subfolder).lastPathComponent
            var preset = Preset(name: name, sources: [], destination: try FolderReference(to: folder), strategy: .versioned)
            preset.backupSetID = location.id
            preset.destinationVolume = volume
            preset.destinationSubfolder = subfolder
            preset.destinationShare = ShareAddress(of: folder)
            found[location.id] = FoundBackup(name: name, location: location, preset: preset)
            order.append(location.id)
        }
        return order.map { found[$0]! }
    }
}
