import GliderEngine
import GliderState
import SwiftUI

/// Continues a backup that this Mac does not know yet, for example on a new Mac.
struct ConnectSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(Navigation.self) private var navigation
    @Environment(AutomationServices.self) private var services
    @Environment(\.dismiss) private var dismiss
    @State private var found: [FoundBackup]?
    @State private var isWorking = false
    @State private var failure: String?
    @State private var held: (backup: FoundBackup, record: WriterRecord)?
    @State private var connected: (model: PresetModel, report: ImportReport, settings: SavedSettings?)?
    @State private var usesSettings = true
    @State private var draft = PresetDraft()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                if let connected {
                    if connected.settings?.preset.photos != nil || connected.model.isPhotos {
                        Section("Photos") { Text("You can restore these photos to a folder. This Mac cannot continue the backup. To back up its photos, create a new preset.") }
                    } else { folders(connected.model, connected.report, connected.settings) }
                    if let settings = connected.settings { self.settings(settings) }
                    problems(connected.report)
                } else { search }
                if let failure { Notice(verbatim: failure, .warning) }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                if isWorking { ProgressView().controlSize(.small) }
                Spacer()
                if connected == nil {
                    Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction).disabled(isWorking)
                } else {
                    Button("Done", action: finish).keyboardShortcut(.defaultAction).prominent()
                }
            }
            .padding(16)
        }
        .frame(width: 540, height: connected != nil ? 520 : found == nil && failure == nil ? 210 : 420)
        .interactiveDismissDisabled(isWorking || connected != nil)
        .confirmationDialog("Use this backup on this Mac?", isPresented: isPresent($held), presenting: held) { held in
            Button("Take Over") { Task { await connect(held.backup, takingOver: held.record) } }
        } message: { held in
            Text("\(Texts.error(DestinationError.heldByAnotherMac(held.record))) Make sure that no backup is running there. The other Mac cannot write to this backup afterwards.")
        }
    }

    private var search: some View {
        Group {
            Section {
                LabeledContent {
                    Button("Choose…") { Task { await choose() } }.keyboardShortcut(found == nil ? .defaultAction : nil).prominent(found == nil).disabled(isWorking)
                } label: {
                    Text("Folder with the backup")
                    // In the sandbox, Glider cannot look at the folder around the chosen one, where it would find its name.
                    Text(Sandbox.isActive ? "Choose “Glider Backups” or the folder that contains it."
                        : "You can also choose the drive or server folder that contains “Glider Backups”.")
                }
            } header: { Text("Connect an Existing Backup") }
            if let found {
                Section("Found") {
                    if found.isEmpty { Text("There is no backup in this folder that Glider does not know already.").foregroundStyle(.secondary) }
                    ForEach(found) { backup in
                        LabeledContent(backup.name) { Button("Connect") { Task { await connect(backup) } }.disabled(isWorking) }
                    }
                }
            }
        }
    }

    private func folders(_ model: PresetModel, _ report: ImportReport, _ settings: SavedSettings?) -> some View {
        Section {
            ForEach(report.sources) { source in
                LabeledContent {
                    Button("Choose…") { Task { await choose(source.folderName) } }
                } label: {
                    Text(source.folderName)
                    if let folder = draft.preset.sources.first(where: { $0.folderName == source.folderName })?.folder?.lastKnownPath {
                        Text(Texts.place(folder))
                    } else if let path = settings?.path(ofSource: source.folderName) {
                        Text("Not backed up from this Mac. It was \(path) before.")
                    } else {
                        Text("Not backed up from this Mac")
                    }
                }
            }
        } header: {
            Text("Folders in “\(model.preset.name)”")
        } footer: {
            HStack {
                Text("Choose where these folders are on this Mac to continue the backup. You can restore files without that.")
                Spacer()
                if let settings, !sameFolders(report, settings).isEmpty {
                    Button("Use the Same Folders") {
                        Task { await work { try draft.setSources(named: report.sources.map(\.folderName), from: settings) } }
                    }
                    .help("Uses the folders at the same places on this Mac")
                }
            }
        }
    }

    /// The names that have no folder yet although there is one at the same place.
    private func sameFolders(_ report: ImportReport, _ settings: SavedSettings) -> [String] {
        // In the sandbox, each folder has to be chosen in the panel, which opens at the same place.
        guard !Sandbox.isActive else { return [] }
        return report.sources.map(\.folderName).filter { name in
            !draft.preset.sources.contains { $0.folderName == name } && settings.folder(ofSource: name) != nil
        }
    }

    private func settings(_ settings: SavedSettings) -> some View {
        Section("Settings") {
            Toggle(isOn: $usesSettings) {
                Text("Use the settings of this backup")
                Text("As they were at the last backup, with exclusions, automation and speed limit.")
            }
            if usesSettings {
                let rules = Set((settings.preset.rules + settings.profiles.flatMap(\.rules)).filter(\.isEnabled).map(\.kind)).count
                LabeledContent("Exclusions", value: String(localized: "\(rules) rules"))
                LabeledContent("Automation", value: Texts.automation(settings.preset.automation))
                if let limit = settings.preset.speedLimit {
                    LabeledContent("Speed limit", value: String(localized: "\(Texts.bytes(limit.bytesPerSecond))/s"))
                }
            }
        }
    }

    @ViewBuilder private func problems(_ report: ImportReport) -> some View {
        if !report.lost.isEmpty || !report.unknownRuns.isEmpty || !report.damagedCopies.isEmpty {
            Section("Problems") {
                if !report.lost.isEmpty { Text("\(report.lost.count) versions are missing at the destination.") }
                if !report.unknownRuns.isEmpty { Text("\(report.unknownRuns.count) states cannot be shown.") }
                if !report.damagedCopies.isEmpty { Text("The newest record of the backup was damaged, so an older one was used.") }
            }
        }
    }

    private func choose() async {
        guard let folder = await Panels.folder(
            String(localized: "Choose"), message: String(localized: "Where is the backup?")) else { return }
        await work { found = try await app.findBackup(in: folder) }
    }

    private func choose(_ name: String) async {
        guard let folder = await Panels.folder(
            String(localized: "Choose"), message: String(localized: "Where is “\(name)” on this Mac?"),
            from: connected?.settings?.folder(ofSource: name)) else { return }
        await work { try draft.setSource(named: name, to: folder) }
    }

    private func connect(_ backup: FoundBackup, takingOver record: WriterRecord? = nil) async {
        await work {
            do {
                let result = try await app.connect(backup, takingOver: record)
                connected = result
                draft = PresetDraft(result.0.preset)
            } catch DestinationError.heldByAnotherMac(let record) { held = (backup, record) }
        }
    }

    private func work(_ body: () async throws -> Void) async {
        isWorking = true
        failure = nil
        do { try await body() } catch { failure = Texts.error(error) }
        isWorking = false
    }

    private func finish() {
        guard let model = connected?.model else { return }
        if let issue = draft.issues.first { return failure = Texts.issue(issue) }
        do {
            var preset = draft.preset == model.preset ? model.preset : draft.result(besides: app.presets.map(\.preset))
            if usesSettings, let settings = connected?.settings { preset = app.use(settings, in: preset) }
            if preset != model.preset { try app.save(preset) }
            if preset.automation?.hasTrigger == true, !preset.sources.isEmpty { services.notifications.ask() }
            navigation.selection = model.id
            navigation.tab = .restore
            dismiss()
        } catch { failure = Texts.error(error) }
    }
}
