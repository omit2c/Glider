import GliderEngine
import GliderState
import SwiftUI

/// Continues a backup that this Mac does not know yet, for example on a new Mac.
struct ConnectSheet: View {
    @Environment(AppModel.self) private var app
    @Environment(Navigation.self) private var navigation
    @Environment(\.dismiss) private var dismiss
    @State private var found: [FoundBackup]?
    @State private var isWorking = false
    @State private var failure: String?
    @State private var held: (backup: FoundBackup, record: WriterRecord)?
    @State private var connected: (model: PresetModel, report: ImportReport)?
    @State private var draft = PresetDraft()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                if let connected { folders(connected.model, connected.report) } else { search }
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
        .frame(width: 540, height: connected == nil && found == nil && failure == nil ? 210 : 420)
        .interactiveDismissDisabled(isWorking)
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
                    Text("You can also choose the drive or server folder that contains “Glider Backups”.")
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

    private func folders(_ model: PresetModel, _ report: ImportReport) -> some View {
        Group {
            Section {
                ForEach(report.sources) { source in
                    LabeledContent {
                        Button("Choose…") { Task { await choose(source.folderName) } }
                    } label: {
                        Text(source.folderName)
                        Text(draft.preset.sources.first { $0.folderName == source.folderName }?.folder.lastKnownPath ?? String(localized: "Not backed up from this Mac"))
                    }
                }
            } header: {
                Text("Folders in “\(model.preset.name)”")
            } footer: {
                Text("Choose where these folders are on this Mac to continue the backup. You can restore files without that.")
            }
            if !report.lost.isEmpty || !report.unknownRuns.isEmpty || !report.damagedCopies.isEmpty {
                Section("Problems") {
                    if !report.lost.isEmpty { Text("\(report.lost.count) versions are missing at the destination.") }
                    if !report.unknownRuns.isEmpty { Text("\(report.unknownRuns.count) states cannot be shown.") }
                    if !report.damagedCopies.isEmpty { Text("The newest record of the backup was damaged, so an older one was used.") }
                }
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
            String(localized: "Choose"), message: String(localized: "Where is “\(name)” on this Mac?")) else { return }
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
            if draft.preset != model.preset { try app.save(draft.result(besides: app.presets.map(\.preset))) }
            navigation.selection = model.id
            navigation.tab = .restore
            dismiss()
        } catch { failure = Texts.error(error) }
    }
}
