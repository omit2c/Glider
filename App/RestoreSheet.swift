import GliderEngine
import GliderState
import SwiftUI

struct RestoreSheet: View {
    @Environment(\.dismiss) private var dismiss
    let restore: RestoreModel

    var body: some View {
        VStack(spacing: 0) {
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                Spacer()
                buttons
            }
            .padding(16)
        }
        .frame(width: 640, height: isChoosing ? 250 : 480)
        .interactiveDismissDisabled(isRestoring)
    }

    private var isChoosing: Bool { if case .choosing = restore.step { true } else { false } }
    private var isPhoto: Bool { if case .photo = restore.selection { true } else { false } }
    private var isRestoring: Bool { if case .restoring = restore.step { true } else { false } }

    @ViewBuilder private var content: some View {
        switch restore.step {
        case .choosing:
            Form {
                Section {
                    LabeledContent {
                        Button("Choose…") { Task { await choose() } }.keyboardShortcut(.defaultAction).prominent()
                    } label: {
                        Text("Into a new folder")
                        Text("Recommended. Nothing on this Mac is touched.")
                    }
                    if !restore.model.isPhotos {
                        LabeledContent {
                            Button("Original Location") { restore.planOriginal() }.disabled(restore.model.preset.sources.isEmpty)
                        } label: {
                            Text("Back to where it was")
                            Text("Glider shows what is in the way before anything happens.")
                        }
                    }
                } header: { Text("Restore “\(restore.name)”") } footer: {
                    if restore.model.isPhotos {
                        Text(isPhoto
                            ? "With all files of this photo, such as the edited version or the movie of a Live Photo. Glider does not change your Photos library. To bring the files back, import them in Photos."
                            : "Glider does not change your Photos library. To bring the files back, import them in Photos.")
                    }
                }
            }
            .formStyle(.grouped)
        case .planning:
            VStack(spacing: 12) {
                ProgressView()
                Text("Looking at the destination…").foregroundStyle(.secondary)
            }
        case .confirming(let plan): RestorePlanView(restore: restore, plan: plan)
        case .restoring(let job):
            VStack(spacing: 16) {
                JobView(job: job, preset: restore.model.preset) { job.stop() }
                ActivitySection(log: job.log, preset: restore.model.preset)
            }
            .padding(24)
        case .done(let report): RestoreResult(report: report)
        case .failed(let error):
            ContentUnavailableView("Not Possible Now", systemImage: "exclamationmark.triangle", description: Text(Texts.error(error)))
        }
    }

    @ViewBuilder private var buttons: some View {
        switch restore.step {
        case .choosing: Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
        case .planning: Button("Cancel", role: .cancel) { restore.goBack() }.keyboardShortcut(.cancelAction)
        case .confirming(let plan):
            Button("Back") { restore.goBack() }
            Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
            Button("Restore") { restore.restore() }.keyboardShortcut(.defaultAction).prominent().disabled(plan.total.count == 0)
        case .restoring: EmptyView()
        case .done:
            if let folder = restore.newFolder {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
            }
            Button("Done") { dismiss() }.keyboardShortcut(.defaultAction).prominent()
        case .failed:
            Button("Back") { restore.goBack() }
            Button("Close") { dismiss() }.keyboardShortcut(.defaultAction).prominent()
        }
    }

    private func choose() async {
        let folder = await Panels.folder(
            String(localized: "Restore Here"), message: String(localized: "Glider creates a new folder for the restored files in the folder you choose."))
        if let folder { restore.plan(newFolderIn: folder) }
    }
}

private struct RestorePlanView: View {
    @Bindable var restore: RestoreModel
    let plan: RestorePlan

    private static let maximum = 500

    var body: some View {
        Form {
            Section {
                LabeledContent("Restore", value: Texts.total(plan.total))
                if let folder = restore.newFolder { LabeledContent("To") { Text(Texts.place(folder.path)).lineLimit(1).truncationMode(.middle).help(folder.path) } }
                if plan.isCatalogOutdated {
                    Notice("Another Mac has continued this backup. Newer states are not shown here.", .info)
                }
            }
            if !plan.conflicts.isEmpty {
                Section {
                    Picker("Files that exist already", selection: $restore.choices.others) { ConflictOptions() }
                    if restore.choices.others == .replace || restore.choices.items.values.contains(.replace) {
                        Notice("The replaced files on this Mac are deleted.", .warning)
                    }
                    DisclosureGroup("Decide for each file") {
                        ForEach(plan.conflicts.prefix(Self.maximum)) { conflict in
                            Picker(selection: Binding { restore.choices.items[conflict.id] ?? restore.choices.others } set: {
                                restore.choices.items[conflict.id] = $0
                            }) {
                                ConflictOptions(canReplace: conflict.canBeReplaced)
                            } label: {
                                Text(conflict.url.lastPathComponent).lineLimit(1).truncationMode(.middle).help(conflict.url.path)
                                Text(note(conflict))
                            }
                        }
                        if plan.conflicts.count > Self.maximum { Text("And \(plan.conflicts.count - Self.maximum) more").foregroundStyle(.secondary).fillsRow() }
                    }
                } header: { Text("\(plan.conflicts.count) items exist already") }
            }
            if !plan.substitutes.isEmpty || !plan.omitted.isEmpty || !plan.gone.isEmpty {
                Section("Not as in the Original") {
                    group("Older version instead of the missing one", plan.substitutes.map { ("\($0.version.path)", Texts.recent($0.date)) })
                    group("Not in this state", plan.omitted.map { ("\($0.path)", Texts.omission($0.reason, restore.model.preset.cloudService(of: $0.path))) })
                    group("No longer kept", plan.gone.map { ("\($0.path)", "") })
                }
            }
        }
        .formStyle(.grouped)
    }

    private func note(_ conflict: RestorePlan.Conflict) -> String {
        conflict.looksIdentical
            ? String(localized: "Looks the same")
            : String(localized: "On this Mac: \(Texts.bytes(conflict.existingSize)), \(Texts.recent(conflict.existingModified))")
    }

    @ViewBuilder private func group(_ title: LocalizedStringKey, _ rows: [(String, String)]) -> some View {
        if !rows.isEmpty {
            DisclosureGroup {
                ForEach(Array(rows.prefix(Self.maximum).enumerated()), id: \.offset) { _, row in
                    LabeledContent(row.0, value: row.1)
                }
            } label: { LabeledContent(title) { Text(rows.count, format: .number) } }
        }
    }
}

private struct ConflictOptions: View {
    var canReplace = true

    var body: some View {
        Text("Skip").tag(ConflictChoice.skip)
        Text("Keep both").tag(ConflictChoice.keepBoth)
        if canReplace { Text("Replace").tag(ConflictChoice.replace) }
    }
}

private struct RestoreResult: View {
    let report: RestoreReport

    var body: some View {
        Form {
            Section {
                if let failure = report.failure {
                    Notice("The restore ended early. \(Texts.error(failure))", .failure)
                } else if report.wasCanceled {
                    Notice("The restore was stopped. What is finished is complete.", .stopped)
                } else if report.problems.isEmpty {
                    Notice("Everything was restored and checked.", .success)
                } else {
                    Notice("\(report.problems.count) files could not be restored.", .warning)
                }
                LabeledContent("Restored", value: Texts.total(report.restored))
                if report.identical > 0 { LabeledContent("Already there", value: Texts.files(report.identical)) }
                if !report.skipped.isEmpty { LabeledContent("Skipped", value: Texts.files(report.skipped.count)) }
            }
            Section {
                PathGroup("Not restored", report.problems.map { ($0.path, Texts.restoreProblem($0.reason)) })
                PathGroup("Restored under a new name", notes: report.renamed.map { ($0.path, $0.url.lastPathComponent) })
                PathGroup("Without some of their attributes, such as Finder tags", report.attributeLosses)
                if !report.keptPackages.isEmpty {
                    LabeledContent("Replaced packages that were kept", value: report.keptPackages.map(\.lastPathComponent).formatted(.list(type: .and)))
                }
            }
        }
        .formStyle(.grouped)
    }
}
