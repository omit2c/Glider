import GliderEngine
import GliderState
import SwiftUI

struct PresetView: View {
    @Environment(AppModel.self) private var app
    @Environment(Navigation.self) private var navigation
    let model: PresetModel

    var body: some View {
        let tabs = Navigation.Tab.all(for: model), tab = tabs.contains(navigation.tab) ? navigation.tab : .overview
        Group {
            switch tab {
            case .overview: OverviewTab(model: model)
            case .restore: RestoreTab(model: model)
            case .exclusions: ExclusionsTab(model: model)
            case .automation: AutomationTab(model: model)
            }
        }
        .glassButtons()
        .navigationTitle(model.preset.name)
        .toolbar {
            ToolbarItem(placement: .principal) {
                TabPicker(tabs: tabs, selection: Binding { tab } set: { navigation.tab = $0 }).id(tabs)
            }
            .staysVisible()
            ToolbarItem(placement: .primaryAction) {
                Button("Edit", systemImage: "slider.horizontal.3") { navigation.sheet = .edit(model) }
                    .help("Edit Preset").disabled(model.isBusy)
            }
            .leavesFirst()
            ToolbarItem(placement: .primaryAction) {
                Button("Preview", systemImage: "eye") { navigation.preview(model, in: app) }
                    .help("Show what a backup would do").disabled(model.isBusy || model.preset.sources.isEmpty)
            }
            .leavesFirst()
            ToolbarItem(placement: .primaryAction) {
                if model.isBusy {
                    Button("Stop", systemImage: "stop.fill") { app.stop(model) }
                        .help("Stop").disabled(model.job?.isStopping == true)
                } else {
                    Button("Back Up Now", systemImage: "play.fill") { navigation.backUp(model, in: app) }
                        .help("Back Up Now").disabled(model.preset.sources.isEmpty)
                }
            }
        }
    }
}

/// The segmented picker of SwiftUI lays out its labels again with every click in macOS 27, so they jump and get cut
/// off for a moment. The control of AppKit stays calm.
private struct TabPicker: NSViewRepresentable {
    let tabs: [Navigation.Tab]
    @Binding var selection: Navigation.Tab

    @MainActor final class Coordinator: NSObject {
        var select: (Int) -> Void = { _ in }

        @objc func change(_ control: NSSegmentedControl) { select(control.selectedSegment) }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl(
            labels: tabs.map { String(localized: $0.title) }, trackingMode: .selectOne,
            target: context.coordinator, action: #selector(Coordinator.change))
        control.setAccessibilityLabel(String(localized: "View"))
        return control
    }

    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.select = { selection = tabs[$0] }
        // The menu bar can change the tab, too.
        let index = tabs.firstIndex(of: selection) ?? 0
        if control.selectedSegment != index { control.selectedSegment = index }
    }
}

// MARK: Overview

struct OverviewTab: View {
    @Environment(AppModel.self) private var app
    @Environment(Navigation.self) private var navigation
    let model: PresetModel

    var body: some View {
        Form {
            // First how the backup is doing, then what is wrong with it, and only then how it is set up.
            Section {
                if let job = model.job { JobView(job: job, preset: model.preset, limit: model.preset.speedLimit) { app.stop(model) } } else { StatusHeader(model: model) }
                if let log = model.log { ActivitySection(log: log, preset: model.preset) }
                if !model.isBusy, model.preset.automation?.hasTrigger == true { NextBackup(model: model) }
            }
            if model.preset.photos != nil { PhotosAccessSection() }
            FailureSection(model: model)
            if !model.isBusy { HoldsSection(model: model) }
            if model.health.hasNews { DamageSection(model: model) }
            OmissionsSection(items: model.problems, model: model)
            if !model.isBusy {
                WaitingPhotos(model: model)
                HiddenAlbumSection(model: model)
                MissingPhotos(model: model)
            }
            SpaceWarning(model: model)
            Section { SetupSection(model: model) }
            if !model.suggestions.isEmpty {
                Section("Recommended Exclusions") { SuggestionList(model: model) }
            }
            StorageSection(model: model)
            if let report = model.report, !model.isBusy { ReportSection(report: report, model: model) }
            MaintenanceSection(model: model)
            if !model.runs.isEmpty { HistorySection(model: model) }
        }
        .formStyle(.grouped)
    }
}

/// A backup without access would end with nothing.
private struct PhotosAccessSection: View {
    @Environment(PhotosAccess.self) private var access

    var body: some View {
        if access.status != .full { Section { PhotosAccessNotice() } }
    }
}

/// No list, because there can be thousands and all of them have the same reason.
private struct WaitingPhotos: View {
    let model: PresetModel

    var body: some View {
        let count = model.openOmissions.count - model.problems.count
        if count > 0 {
            Section {
                Notice("This Mac had no space for \(count) more files. The next backup goes on with them.", .info)
            }
        }
    }
}

/// Answers the question people open Glider for: is my backup fine?
private struct StatusHeader: View {
    @Environment(AppModel.self) private var app
    @Environment(Navigation.self) private var navigation
    let model: PresetModel

    var body: some View {
        HStack(spacing: 12) {
            StatusIcon(status: model.status).font(.system(size: 28)).frame(width: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text(Texts.summary(of: model)).font(.title3.weight(.semibold))
                if let detail { Text(detail).foregroundStyle(.secondary) }
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 12)
            if model.isQueued {
                Button("Stop") { app.stop(model) }.controlSize(.large)
            } else {
                Button(model.hasBackup ? "Back Up Now" : "Back Up…") { navigation.backUp(model, in: app) }
                    // Something else on this page comes first if Glider needs an answer.
                    .prominent(model.holds.isEmpty && model.status != .failed)
                    .controlSize(.large)
                    .disabled(model.preset.sources.isEmpty)
            }
        }
        .padding(.vertical, 6)
    }

    private var detail: String? {
        switch model.status {
        case .working, .queued, .complete: nil
        case .neverRun: model.hasBackup ? nil : String(localized: "Glider shows a preview before it copies anything.")
        case .needsAttention, .failed, .stopped:
            // The summary above says it already if this is all there is to say.
            if let photos = model.photos, photos.left > 0, !(model.status == .needsAttention && model.isWaitingForSpace) { Texts.progress(photos) } else {
                lastComplete
            }
        }
    }

    private var lastComplete: String {
        model.lastComplete.map { String(localized: "Last complete backup: \(Texts.recent($0.startedAt, inSentence: true))") }
            ?? String(localized: "There is no complete backup yet.")
    }
}

private struct SetupSection: View {
    @Environment(AppModel.self) private var app
    let model: PresetModel

    var body: some View {
        LabeledContent("Back up") { Text(sources).multilineTextAlignment(.trailing) }
        LabeledContent("To") {
            HStack(spacing: 6) {
                Text(destination).multilineTextAlignment(.trailing)
                GlassIcon("Show in Finder", symbol: "arrow.right") { show() }.help("Show in Finder")
            }
        }
        LabeledContent("Strategy", value: Texts.strategy(model.preset.strategy))
    }

    /// Before the first backup, its folder does not exist yet.
    private func show() {
        let destination = URL(filePath: model.preset.destination.lastKnownPath)
        if !NSWorkspace.shared.open(folder), !NSWorkspace.shared.open(destination) { app.problem = DestinationError.missingDestination }
    }

    private var sources: String {
        if model.isPhotos { return String(localized: "Photos library") }
        return model.preset.sources.isEmpty ? String(localized: "No folders yet") : model.preset.sources.map(\.folderName).formatted(.list(type: .and))
    }

    private var folder: URL {
        URL(filePath: model.preset.destination.lastKnownPath).appending(path: model.preset.destinationSubfolder ?? "")
    }

    private var destination: String {
        let parts = model.preset.destination.lastKnownPath.split(separator: "/")
        let shown = parts.first == "Volumes" ? parts.dropFirst() : parts.suffix(2)
        return (shown.map(String.init) + [model.preset.destinationSubfolder ?? model.preset.suggestedSubfolder]).joined(separator: " › ")
            .replacingOccurrences(of: "/", with: " › ")
    }
}

/// Progress of anything long, also used by the restore sheet.
struct JobView: View {
    let job: Job
    let preset: Preset
    var limit: SpeedLimit?
    let stop: () -> Void

    var body: some View {
        let progress = job.progress
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(job.isStopping ? String(localized: "Stopping…") : Texts.phase(job, of: preset)).font(.headline)
                // The bar below stands still while Glider keeps looking.
                if job.bottleneck == .iCloud, !job.isStopping { ProgressView().controlSize(.small).accessibilityHidden(true) }
                Spacer()
                if job.isPaused {
                    Button("Resume") { job.resume() }
                } else if job.canPause {
                    Button("Pause") { job.pause() }
                }
                Button("Stop", action: stop).disabled(job.isStopping)
            }
            if let share = job.share {
                ProgressView(value: share)
            } else {
                ProgressView().progressViewStyle(.linear)
            }
            HStack(alignment: .firstTextBaseline) {
                if !details.isEmpty { Text(details.joined(separator: " · ")) }
                Spacer()
                if let remaining = job.estimate.remaining, job.bottleneck == nil {
                    Text(Texts.timeLeft(remaining)).layoutPriority(1)
                }
            }
            .monospacedDigit()
            .foregroundStyle(.secondary)
            if let app = progress.closedApp, !job.isStopping {
                ClosedAppNotice(app: app)
            } else if progress.phase == .waitingForDestination {
                Text("Glider keeps looking for the destination and goes on by itself.").foregroundStyle(.secondary)
            } else if progress.phase == .waitingForSpace {
                Text("macOS frees the space of downloaded photos after a while. Glider goes on by itself then.").foregroundStyle(.secondary)
            } else if progress.phase == .waitingForICloud {
                Text("\(Texts.cloud(preset)) delivers nothing right now. Glider asks again after a pause and goes on by itself.").foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
    }

    private var details: [String] {
        let progress = job.progress
        var parts: [String] = []
        if progress.phase == .scanning { parts.append(String(localized: "\(progress.itemsFound) items found")) }
        if progress.phase == .creatingFolders, let total = progress.foldersTotal {
            parts.append(String(localized: "\(progress.foldersDone) of \(total) folders"))
        } else if let total = progress.filesTotal {
            parts.append(String(localized: "\(progress.filesDone) of \(total) files"))
            if let bytes = progress.bytesTotal { parts.append(String(localized: "\(Texts.bytes(progress.bytesDone)) of \(Texts.bytes(bytes))")) }
        }
        if !job.isPaused, let rate = job.estimate.filesPerSecond, rate >= 0.1 {
            parts.append(String(localized: "\(rate.formatted(.number.precision(.fractionLength(rate < 10 ? 1 : 0)))) files/s"))
        }
        if !job.isPaused, progress.bytesPerSecond >= 1 { parts.append(String(localized: "\(Texts.bytes(Int64(progress.bytesPerSecond)))/s")) }
        if [.copying, .makingAlbums, .checking].contains(progress.phase), let rate = limit?.rate(at: .now) {
            parts.append(String(localized: "limited to \(Texts.bytes(rate))/s"))
        }
        if progress.downloadsRunning > 0 { parts.append(String(localized: "\(progress.downloadsRunning) downloads from \(Texts.cloud(preset))")) }
        if progress.errors > 0 { parts.append(String(localized: "\(progress.errors) problems")) }
        return parts
    }
}

extension Job {
    /// How much is done, from 0 to 1. Unknown until the scan has finished. Folders have the bar to themselves, because
    /// they come before all files and say nothing about how long those will take.
    var share: Double? {
        if progress.phase == .creatingFolders {
            return progress.foldersTotal.map { $0 > 0 ? Double(progress.foldersDone) / Double($0) : 1 }
        }
        guard let files = progress.filesTotal, let bytes = progress.bytesTotal, files > 0 else { return nil }
        let done = Double(progress.filesDone) / Double(files)
        // Large files move the bar, too, although they count as one.
        return min(1, bytes > 0 ? (done + Double(progress.bytesDone) / Double(bytes)) / 2 : done)
    }
}

/// The last failure, with the action that solves it if there is one.
private struct FailureSection: View {
    @Environment(AppModel.self) private var app
    let model: PresetModel
    @State private var isTakingOver = false
    @State private var isGivingUp = false

    var body: some View {
        if !model.isBusy, let text = model.failure.map(Texts.error) ?? (model.status == .failed ? model.attempt?.message : nil) {
            Section {
                Notice(verbatim: text, .failure).textSelection(.enabled)
                action
            }
        }
    }

    @ViewBuilder private var action: some View {
        switch model.failure {
        case RunFailure.missingCatalog?, RunFailure.outdatedCatalog?:
            Button("Read From Destination") { app.startImport(for: model) }.prominent()
        case DestinationError.heldByAnotherMac(let record)?:
            Button("Take Over…") { isTakingOver = true }
                .confirmationDialog("Use this backup on this Mac?", isPresented: $isTakingOver) {
                    Button("Take Over") { app.startImport(for: model, takingOver: record) }
                } message: {
                    Text("Make sure that no backup is running on the other Mac. It cannot write to this backup afterwards.")
                }
        case RunFailure.unclearAfterInterruption(let paths)?:
            DisclosureGroup("Affected files") {
                ForEach(paths.prefix(200), id: \.self) { Text($0.description).textSelection(.enabled).fillsRow() }
            }
            Button("Continue Without These Files…") { isGivingUp = true }
                .confirmationDialog("Continue without these files?", isPresented: $isGivingUp) {
                    Button("Continue") { app.startBackup(model, acceptingUnclear: true) }
                } message: {
                    Text("Glider forgets the unclear copies and backs up the current files again. Earlier versions of these files may be lost.")
                }
        default:
            EmptyView()
        }
    }
}

/// What only the user can decide.
private struct HoldsSection: View {
    @Environment(AppModel.self) private var app
    @Environment(Navigation.self) private var navigation
    let model: PresetModel

    var body: some View {
        if !model.holds.isEmpty {
            Section("Waiting for Your Decision") {
                ForEach(model.holds) { hold in
                    HStack(alignment: .top) {
                        ItemIcon(symbol: "hand.raised.fill", color: .orange)
                        HoldText(hold: hold, isPhotos: model.isPhotos)
                        Spacer()
                        Button("Review…") { navigation.preview(model, in: app, approving: hold.needsSecondLook ? hold : nil) }
                            .prominent(hold == model.holds.first)
                    }
                }
            }
        }
    }
}

extension PresetModel.Hold {
    /// Accepting the folder as it is shows how much would change in the backup, which is a decision of its own.
    var needsSecondLook: Bool { if case .manyChanges = reason { false } else { true } }
}

struct HoldText: View {
    let hold: PresetModel.Hold
    let isPhotos: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(hold.source.description).font(.headline)
            switch hold.reason {
            case .manyChanges(let extent):
                Text("\(extent.affected) of \(extent.previous.count) items would be replaced or removed in the backup. That is unusually many, so nothing was touched.")
            case .emptySource: Text(Texts.block(.sourceEmpty, isPhotos: isPhotos))
            case .newFolder: Text(Texts.block(.sourceReplaced, isPhotos: isPhotos))
            }
        }
    }
}

struct OmissionsSection: View {
    @Environment(AppModel.self) private var app
    let items: [OmittedItem]
    let model: PresetModel
    @State private var isExpanded = false

    private static let maximum = 500

    var body: some View {
        if !items.isEmpty {
            Section {
                DisclosureGroup(isExpanded: $isExpanded) {
                    ForEach(items.prefix(Self.maximum)) { item in
                        HStack(alignment: .firstTextBaseline) {
                            VStack(alignment: .leading, spacing: 2) {
                                PathText(path: item.path)
                                Text(Texts.omission(item.code, model.preset.cloudService(of: item.path))).font(.subheadline).foregroundStyle(.secondary)
                                if item.hasOlderVersion {
                                    Text("The backup has an older version").font(.subheadline).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if item.canBeAccepted {
                                Button("Accept") { app.accept(item, in: model) }
                                    .help("This file may be missing from now on")
                            }
                        }
                        .showsInFinder(item.path, of: model.preset)
                    }
                    if items.count > Self.maximum { Text("And \(items.count - Self.maximum) more").foregroundStyle(.secondary).fillsRow() }
                } label: {
                    Notice("\(items.count) files are missing in the last backup", .warning)
                }
            }
        }
    }
}

struct SuggestionList: View {
    @Environment(AppModel.self) private var app
    @Environment(Navigation.self) private var navigation
    let model: PresetModel

    var body: some View {
        ForEach(model.suggestions, id: \.path) { suggestion in
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    PathText(path: suggestion.path)
                    Text("\(Texts.files(suggestion.fileCount)), \(Texts.bytes(suggestion.byteCount)). \(Texts.suggestion(suggestion.reasons)).")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Show Details…") { navigation.sheet = .folder(FolderDetails(suggestion, of: model, in: app)) }
                Button("Ignore") { app.ignore(suggestion, in: model) }.help("Keep backing up this folder")
                Button("Exclude") { app.exclude(suggestion.path, in: model) }
            }
            .showsInFinder(suggestion.path, of: model.preset)
        }
    }
}

private struct ReportSection: View {
    let report: RunReport
    let model: PresetModel

    private var preset: Preset { model.preset }

    var body: some View {
        Section("Last Backup") {
            if let photos = report.photos {
                LabeledContent("In the backup", value: String(localized: "\(photos.backedUp) of \(photos.items) photos and videos"))
            }
            LabeledContent("Copied", value: Texts.total(report.copied))
            if report.replaced.count > 0 { LabeledContent("Of these, changed files", value: Texts.total(report.replaced)) }
            if report.moved.count > 0 { LabeledContent("Moved within the backup", value: Texts.total(report.moved)) }
            if report.deleted.count > 0 { LabeledContent("Deleted on this Mac", value: Texts.total(report.deleted)) }
            LabeledContent("Unchanged", value: Texts.total(report.planned.unchanged))
            if report.downloaded.files > 0 { LabeledContent("Downloaded from \(Texts.cloud(preset))", value: Texts.total(report.downloaded)) }
            // Also without a download, if an earlier backup was stopped before it got there.
            if report.photos == nil, report.downloaded.files + report.released.files > 0 { LabeledContent("Space freed again", value: Texts.total(report.released)) }
            if !report.times.isEmpty {
                LabeledContent("Duration", value: Texts.duration(report.times.values.reduce(.zero, +)))
            }
            ForEach(report.deletionBlocks.sorted { $0.key < $1.key }, id: \.key) { source, block in
                // One library fills several folders.
                if block == .sourceMissing || block == .incompleteScan, !model.isPhotos || source == Preset.Source.photosFolder {
                    Notice("\(source.description): \(Texts.block(block, isPhotos: model.isPhotos))", .warning)
                }
            }
            if let albums = report.albums, albums.albums > 0 { LabeledContent("Folders for albums", value: albums.albums.formatted()) }
            if let problem = report.albums.flatMap(Texts.albumProblem) { Notice(verbatim: problem, .warning) }
            if let failure = report.catalogExportFailure {
                Notice("Other Macs cannot see this backup yet. The next one tries again. \(Texts.error(failure))", .info)
            }
            PathGroup("Kept on this Mac after the download", report.keptDownloads.map { ($0.key.fullPath, Texts.kept($0.value, preset.cloudService(of: $0.key.fullPath))) }, of: preset)
            PathGroup("Damaged copies that were made again", report.repairedCopies.map(\.fullPath), of: preset)
            PathGroup("Missing copies that were made again", report.missingCopies.map(\.fullPath), of: preset)
            let missing = Set(model.missingPhotos)
            PathGroup(
                "Still in the backup, but not part of it any more",
                report.outOfScope.map(\.fullPath).filter { !missing.contains($0) }, of: preset)
            PathGroup("Not found, but not deleted for certain", report.unconfirmed.map(\.fullPath), of: preset)
            if !report.metadataLosses.isEmpty || report.losesPermissions {
                DisclosureGroup("What the copies do not have") {
                    if report.losesPermissions { Text("Permissions. Glider remembers them and restores them.").fillsRow() }
                    ForEach(report.metadataLosses.sorted { $0.value.count > $1.value.count }, id: \.key) { loss, affected in
                        LabeledContent(Texts.loss(loss), value: String(localized: "\(affected.count) items"))
                    }
                }
            }
        }
    }
}

/// Photos that are gone, and only the user knows why.
private struct MissingPhotos: View {
    @Environment(AppModel.self) private var app
    let model: PresetModel
    @State private var isAsking = false

    var body: some View {
        if !model.missingPhotos.isEmpty { Section { rows } }
    }

    @ViewBuilder private var rows: some View {
        PathGroup("Not in Photos any more, but not deleted for certain", model.missingPhotos)
        LabeledContent {
            Button("Treat as Deleted…") { isAsking = true }
                .confirmationDialog("Did you delete these photos?", isPresented: $isAsking) {
                    Button("Treat as Deleted", role: .destructive) { app.treatMissingAsDeleted(in: model) }
                } message: {
                    if model.hiddenPhotos == .disappeared { Text("Hidden photos are among them. If you have not deleted those, unlock the Hidden album first.") }
                    Text(model.preset.strategy == .incremental
                        ? "Glider starts a backup and stops listing them. Their copies stay in the backup."
                        : "Glider starts a backup and moves their copies out of the current state, like those of other deleted photos.")
                }
        } label: {
            Text("Photos has not said why they are gone. They may also be in the locked Hidden album. Their copies stay until you decide.")
        }
    }
}

/// A list of paths that opens on demand, under the reasons they share. Shows nothing if it is empty.
struct PathGroup: View {
    private struct Row {
        let path: RelativePath
        var note = ""
    }

    private struct Part {
        let reason: String
        let count: Int
        let rows: ArraySlice<Row>
    }

    private let title: LocalizedStringKey
    private let count: Int
    /// Set if the paths name files on this Mac, which Finder can show then.
    private let preset: Preset?
    private var parts: [Part] = []
    private static let maximum = 500

    init(_ title: LocalizedStringKey, _ rows: [(path: RelativePath, reason: String)], of preset: Preset? = nil) {
        (self.title, count, self.preset) = (title, rows.count, preset)
        // The rare reasons first, because the long list of a common one would hide them.
        let sorted = Dictionary(grouping: rows, by: \.reason).sorted { ($0.value.count, $0.key) < ($1.value.count, $1.key) }
        var left = Self.maximum
        for (reason, rows) in sorted where left > 0 {
            let shown = rows.map { Row(path: $0.path) }.sorted { $0.path < $1.path }.prefix(left)
            parts.append(Part(reason: reason, count: rows.count, rows: shown))
            left -= shown.count
        }
    }

    /// For notes that differ from file to file.
    init(_ title: LocalizedStringKey, notes: [(path: RelativePath, note: String)]) {
        (self.title, count, preset) = (title, notes.count, nil)
        let rows = notes.map { Row(path: $0.path, note: $0.note) }.sorted { $0.path < $1.path }
        parts = [Part(reason: "", count: count, rows: rows.prefix(Self.maximum))]
    }

    init(_ title: LocalizedStringKey, _ paths: [RelativePath], of preset: Preset? = nil) {
        self.init(title, paths.map { ($0, "") }, of: preset)
    }

    var body: some View {
        if count > 0 {
            DisclosureGroup {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(parts, id: \.reason) { part in
                        if !part.reason.isEmpty { heading(part).padding(.top, part.reason == parts[0].reason ? 2 : 10) }
                        ForEach(Array(part.rows.enumerated()), id: \.offset) { _, row in
                            if let preset {
                                PathText(path: row.path).fillsRow().showsInFinder(row.path, of: preset)
                            } else {
                                PathText(path: row.path)
                            }
                            if !row.note.isEmpty { Text(row.note).font(.subheadline).foregroundStyle(.secondary).padding(.bottom, 6) }
                        }
                    }
                    if count > Self.maximum { Text("And \(count - Self.maximum) more").foregroundStyle(.secondary) }
                }
                .padding(.leading, 12)   // below the title and not below its triangle
                .fillsRow()
            } label: {
                LabeledContent(title) { Text(count, format: .number) }
            }
        }
    }

    private func heading(_ part: Part) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(part.reason)
            Spacer()
            // With a single reason, the number is in the line above already.
            if parts.count > 1 { Text(part.count, format: .number) }
        }
        .font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
        .padding(.trailing, 4)   // in line with the number above
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

// MARK: The app of a service

/// Says what the backup waits for, as long as OneDrive for example is closed.
private struct ClosedAppNotice: View {
    @Environment(AppModel.self) private var model
    let app: ClosedApp

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Notice("\(app.service.name) is not running. Glider tries to open it, checks every few seconds whether it is back, and goes on by itself then.", .warning)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button("Open \(app.service.name)") { model.openApp(for: app.service) }
        }
    }
}

/// Comes up if the app is still closed after Glider has tried to open it, and goes away once it is back.
struct ClosedAppAlert: ViewModifier {
    @Environment(AppModel.self) private var model
    @State private var isShown = false

    /// Otherwise it would flash up each time, because the app usually needs a few seconds.
    private static let delay = Duration.seconds(15)

    private var waiting: (name: String, app: ClosedApp)? {
        model.presets.lazy.compactMap { preset in preset.job?.progress.closedApp.map { (preset.preset.name, $0) } }.first
    }

    func body(content: Content) -> some View {
        let name = waiting?.app.service.name ?? ""
        content
            .task(id: waiting?.app) {
                isShown = false
                guard waiting != nil, (try? await Task.sleep(for: Self.delay)) != nil else { return }
                isShown = true
            }
            .alert("\(name) is not running", isPresented: $isShown, presenting: waiting) { waiting in
                Button("Open \(waiting.app.service.name)") { model.openApp(for: waiting.app.service) }
                Button(role: .cancel) {} label: { Text(verbatim: "OK") }
            } message: { waiting in
                Text("The backup “\(waiting.name)” waits for files from \(waiting.app.service.name). It goes on by itself as soon as the app is open. After 20 minutes, it ends without these files, and the next backup tries again.")
            }
    }
}
