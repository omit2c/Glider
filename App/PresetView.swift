import GliderEngine
import GliderState
import SwiftUI

struct PresetView: View {
    @Environment(AppModel.self) private var app
    @Environment(Navigation.self) private var navigation
    let model: PresetModel

    var body: some View {
        @Bindable var navigation = navigation
        Group {
            switch navigation.tab {
            case .overview: OverviewTab(model: model)
            case .restore: RestoreTab(model: model)
            case .exclusions: ExclusionsTab(model: model)
            case .automation: AutomationTab(model: model)
            }
        }
        .navigationTitle(model.preset.name)
        .navigationSubtitle(Texts.summary(of: model))
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("View", selection: $navigation.tab) {
                    ForEach(Navigation.Tab.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Button("Edit", systemImage: "slider.horizontal.3") { navigation.sheet = .edit(model) }
                    .help("Edit Preset").disabled(model.isBusy)
                Button("Preview", systemImage: "eye") { navigation.preview(model, in: app) }
                    .help("Show what a backup would do").disabled(model.isBusy || model.preset.sources.isEmpty)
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

// MARK: Overview

struct OverviewTab: View {
    @Environment(AppModel.self) private var app
    @Environment(Navigation.self) private var navigation
    let model: PresetModel

    var body: some View {
        Form {
            Section { StatusSection(model: model) }
            if let job = model.job { Section { JobView(job: job) { app.stop(model) } } }
            FailureSection(model: model)
            if !model.isBusy { HoldsSection(model: model) }
            OmissionsSection(items: model.openOmissions, model: model)
            if !model.suggestions.isEmpty {
                Section("Recommended Exclusions") { SuggestionList(model: model) }
            }
            if let report = model.report, !model.isBusy { ReportSection(report: report) }
            MaintenanceSection(model: model)
            if !model.runs.isEmpty { HistorySection(runs: model.runs) }
        }
        .formStyle(.grouped)
    }
}

private struct StatusSection: View {
    let model: PresetModel

    var body: some View {
        LabeledContent("Back up") { Text(model.preset.sources.isEmpty ? String(localized: "No folders yet") : sources).multilineTextAlignment(.trailing) }
        LabeledContent("To") {
            HStack(spacing: 6) {
                Text(destination).multilineTextAlignment(.trailing)
                Button("Show in Finder", systemImage: "arrow.right.circle") { NSWorkspace.shared.open(folder) }
                    .labelStyle(.iconOnly).buttonStyle(.borderless).help("Show in Finder")
            }
        }
        LabeledContent("Strategy", value: Texts.strategy(model.preset.strategy))
        LabeledContent("Last complete backup") {
            Text(model.lastComplete.map { Texts.recent($0.startedAt) } ?? String(localized: "None yet"))
        }
        if model.preset.automation?.hasTrigger == true { NextBackup(model: model) }
    }

    private var sources: String { model.preset.sources.map(\.folderName).formatted(.list(type: .and)) }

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
    let stop: () -> Void

    var body: some View {
        let progress = job.progress
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(job.isStopping ? String(localized: "Stopping…") : Texts.phase(job)).font(.headline)
                Spacer()
                if job.isPaused {
                    Button("Resume") { job.resume() }
                } else if job.canPause {
                    Button("Pause") { job.pause() }
                }
                Button("Stop", action: stop).disabled(job.isStopping)
            }
            if let share {
                ProgressView(value: share)
            } else {
                ProgressView().progressViewStyle(.linear)
            }
            if !details.isEmpty { Text(details.joined(separator: " · ")).monospacedDigit().foregroundStyle(.secondary) }
            if let remaining = job.estimate.remaining, job.bottleneck == nil {
                Text("About \(Texts.duration(remaining)) left").foregroundStyle(.secondary)
            }
            if progress.phase == .waitingForDestination {
                Text("Glider keeps looking for the destination and goes on by itself.").foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
    }

    private var share: Double? {
        let progress = job.progress
        guard let files = progress.filesTotal, let bytes = progress.bytesTotal, files > 0 else { return nil }
        let done = Double(progress.filesDone) / Double(files)
        // Large files move the bar, too, although they count as one.
        return min(1, bytes > 0 ? (done + Double(progress.bytesDone) / Double(bytes)) / 2 : done)
    }

    private var details: [String] {
        let progress = job.progress
        var parts: [String] = []
        if progress.phase == .scanning { parts.append(String(localized: "\(progress.itemsFound) items found")) }
        if let total = progress.filesTotal {
            parts.append(String(localized: "\(progress.filesDone) of \(total) files"))
            if let bytes = progress.bytesTotal { parts.append(String(localized: "\(Texts.bytes(progress.bytesDone)) of \(Texts.bytes(bytes))")) }
        }
        if !job.isPaused, let rate = job.estimate.filesPerSecond, rate >= 0.1 {
            parts.append(String(localized: "\(rate.formatted(.number.precision(.fractionLength(rate < 10 ? 1 : 0)))) files/s"))
        }
        if !job.isPaused, progress.bytesPerSecond >= 1 { parts.append(String(localized: "\(Texts.bytes(Int64(progress.bytesPerSecond)))/s")) }
        if progress.downloadsRunning > 0 { parts.append(String(localized: "\(progress.downloadsRunning) downloads from iCloud")) }
        if progress.errors > 0 { parts.append(String(localized: "\(progress.errors) problems")) }
        return parts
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
                Label(text, systemImage: "xmark.octagon.fill").symbolRenderingMode(.multicolor).textSelection(.enabled)
                action
            }
        }
    }

    @ViewBuilder private var action: some View {
        switch model.failure {
        case RunFailure.missingCatalog?, RunFailure.outdatedCatalog?:
            Button("Read From Destination") { app.startImport(for: model) }
        case DestinationError.heldByAnotherMac(let record)?:
            Button("Take Over…") { isTakingOver = true }
                .confirmationDialog("Use this backup on this Mac?", isPresented: $isTakingOver) {
                    Button("Take Over") { app.startImport(for: model, takingOver: record) }
                } message: {
                    Text("Make sure that no backup is running on the other Mac. It cannot write to this backup afterwards.")
                }
        case RunFailure.unclearAfterInterruption(let paths)?:
            DisclosureGroup("Affected files") {
                ForEach(paths.prefix(200), id: \.self) { Text($0.description).textSelection(.enabled) }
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
                    HStack {
                        HoldText(hold: hold)
                        Spacer()
                        Button("Review…") { navigation.preview(model, in: app, approving: hold.needsSecondLook ? hold : nil) }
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

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(hold.source.description).bold()
            switch hold.reason {
            case .manyChanges(let extent):
                Text("\(extent.affected) of \(extent.previous.count) items would be replaced or removed in the backup. That is unusually many, so nothing was touched.")
            case .emptySource: Text(Texts.block(.sourceEmpty))
            case .newFolder: Text(Texts.block(.sourceReplaced))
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
                                Text(item.path.description).lineLimit(1).truncationMode(.middle).help(item.path.description)
                                Text(Texts.omission(item.code)).font(.caption).foregroundStyle(.secondary)
                                if item.hasOlderVersion {
                                    Text("The backup has an older version").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if item.canBeAccepted {
                                Button("Accept") { app.accept(item, in: model) }
                                    .help("This file may be missing from now on")
                            }
                        }
                    }
                    if items.count > Self.maximum { Text("And \(items.count - Self.maximum) more").foregroundStyle(.secondary) }
                } label: {
                    Label("\(items.count) files are missing in the last backup", systemImage: "exclamationmark.triangle.fill")
                        .symbolRenderingMode(.multicolor)
                }
            }
        }
    }
}

struct SuggestionList: View {
    @Environment(AppModel.self) private var app
    let model: PresetModel

    var body: some View {
        ForEach(model.suggestions, id: \.path) { suggestion in
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(suggestion.path.description).lineLimit(1).truncationMode(.middle).help(suggestion.path.description)
                    Text("\(Texts.files(suggestion.fileCount)), \(Texts.bytes(suggestion.byteCount)). \(Texts.suggestion(suggestion.reasons)).")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Ignore") { app.ignore(suggestion, in: model) }.help("Keep backing up this folder")
                Button("Exclude") { app.exclude(suggestion.path, in: model) }
            }
        }
    }
}

private struct ReportSection: View {
    let report: RunReport

    var body: some View {
        Section("Last Backup") {
            LabeledContent("Copied", value: Texts.total(report.copied))
            if report.replaced.count > 0 { LabeledContent("Of these, changed files", value: Texts.total(report.replaced)) }
            if report.deleted.count > 0 { LabeledContent("Deleted on this Mac", value: Texts.total(report.deleted)) }
            LabeledContent("Unchanged", value: Texts.total(report.planned.unchanged))
            if report.downloaded.files > 0 {
                LabeledContent("Downloaded from iCloud", value: Texts.total(report.downloaded))
                LabeledContent("Space freed again", value: Texts.total(report.released))
            }
            if !report.times.isEmpty {
                LabeledContent("Duration", value: Texts.duration(report.times.values.reduce(.zero, +)))
            }
            ForEach(report.deletionBlocks.sorted { $0.key < $1.key }, id: \.key) { source, block in
                if block == .sourceMissing || block == .incompleteScan {
                    Label("\(source.description): \(Texts.block(block))", systemImage: "exclamationmark.triangle")
                }
            }
            if let failure = report.catalogExportFailure {
                Label("Other Macs cannot see this backup yet. The next one tries again. \(Texts.error(failure))", systemImage: "info.circle")
            }
            PathGroup("Kept on this Mac after the download", report.keptDownloads.map { ($0.key.fullPath, Texts.kept($0.value)) })
            PathGroup("Missing copies that were made again", report.missingCopies.map { ($0.fullPath, "") })
            PathGroup("Still in the backup, but not part of it any more", report.outOfScope.map { ($0.fullPath, "") })
            PathGroup("Not found, but not deleted for certain", report.unconfirmed.map { ($0.fullPath, "") })
            if !report.metadataLosses.isEmpty || report.losesPermissions {
                DisclosureGroup("What the destination does not store") {
                    if report.losesPermissions { Text("Permissions. Glider remembers them and restores them.") }
                    ForEach(report.metadataLosses.sorted { $0.value.count > $1.value.count }, id: \.key) { loss, affected in
                        LabeledContent(Texts.loss(loss), value: Texts.files(affected.count))
                    }
                }
            }
        }
    }
}

/// A list of paths that opens on demand. Shows nothing if it is empty.
struct PathGroup: View {
    private let title: LocalizedStringKey
    private let rows: [(path: RelativePath, note: String)]
    private static let maximum = 500

    init(_ title: LocalizedStringKey, _ rows: [(RelativePath, String)]) {
        self.title = title
        self.rows = rows.sorted { $0.0 < $1.0 }
    }

    var body: some View {
        if !rows.isEmpty {
            DisclosureGroup {
                ForEach(rows.prefix(Self.maximum), id: \.path) { row in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.path.description).lineLimit(1).truncationMode(.middle).help(row.path.description)
                        if !row.note.isEmpty { Text(row.note).font(.caption).foregroundStyle(.secondary) }
                    }
                }
                if rows.count > Self.maximum { Text("And \(rows.count - Self.maximum) more").foregroundStyle(.secondary) }
            } label: {
                LabeledContent(title) { Text(rows.count, format: .number) }
            }
        }
    }
}

private struct HistorySection: View {
    let runs: [Catalog.Run]

    var body: some View {
        Section("History") {
            ForEach(runs.prefix(30)) { run in
                LabeledContent {
                    Text(text(run.status))
                } label: {
                    Text(Texts.recent(run.startedAt))
                }
            }
        }
    }

    private func text(_ status: Catalog.Run.Status) -> LocalizedStringKey {
        switch status {
        case .running: "Interrupted"
        case .complete: "Complete"
        case .omissions: "Files missing"
        case .failed: "Failed"
        case .canceled: "Stopped"
        }
    }
}
