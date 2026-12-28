import GliderEngine
import GliderState
import SwiftUI

struct MaintenanceSection: View {
    @Environment(AppModel.self) private var app
    @Environment(Navigation.self) private var navigation
    let model: PresetModel

    var body: some View {
        if model.hasBackup {
            Section("Maintenance") {
                if let report = model.integrityReport { IntegrityResult(report: report) }
                if let report = model.cleanupReport { CleanupResult(report: report) }
                LabeledContent {
                    Button("Check Backup") { app.startCheck(of: model) }.disabled(model.isBusy)
                } label: {
                    Text("Read every copy")
                    Text("Finds files that are damaged or missing at the destination.")
                }
                if model.preset.strategy != .versioned {
                    LabeledContent {
                        Button("Remove Deleted Files…") { navigation.sheet = .cleanup(CleanupModel(.deletedFiles, of: model, in: app)) }
                            .disabled(model.isBusy)
                    } label: {
                        Text("Free up space")
                        Text("Removes copies of files that you have deleted on this Mac.")
                    }
                }
            }
        }
    }
}

private struct IntegrityResult: View {
    let report: IntegrityReport

    var body: some View {
        if let failure = report.failure {
            Label("The check ended early. \(Texts.error(failure))", systemImage: "xmark.octagon.fill").symbolRenderingMode(.multicolor)
        } else if report.wasCanceled {
            Label("The check was stopped.", systemImage: "stop.circle")
        } else if report.problems.isEmpty {
            Label("The backup is intact. \(Texts.total(report.intact)) checked.", systemImage: "checkmark.circle.fill").symbolRenderingMode(.multicolor)
        }
        if !report.problems.isEmpty {
            Label("\(report.problems.count) versions cannot be restored.", systemImage: "xmark.octagon.fill").symbolRenderingMode(.multicolor)
            PathGroup("Damaged or missing", report.problems.map { ($0.path, Texts.restoreProblem($0.reason)) })
        }
        PathGroup("Uncertain, check again", report.uncertain.map { ($0.path, Texts.restoreProblem($0.reason)) })
    }
}

private struct CleanupResult: View {
    let report: CleanupReport

    var body: some View {
        if let failure = report.failure {
            Label("Old copies could not be removed. \(Texts.error(failure))", systemImage: "exclamationmark.triangle.fill").symbolRenderingMode(.multicolor)
        }
        if report.removed.count > 0 { LabeledContent("Removed old copies", value: Texts.total(report.removed)) }
        if !report.leftAlone.isEmpty {
            LabeledContent("Left alone, because someone changed them", value: Texts.files(report.leftAlone.count))
        }
    }
}

struct CleanupSheet: View {
    @Environment(\.dismiss) private var dismiss
    let cleanup: CleanupModel

    var body: some View {
        VStack(spacing: 0) {
            Group {
                if let failure = cleanup.failure {
                    ContentUnavailableView("Not Possible Now", systemImage: "exclamationmark.triangle", description: Text(Texts.error(failure)))
                } else if let plan = cleanup.plan {
                    if plan.versions.isEmpty {
                        ContentUnavailableView("Nothing to Remove", systemImage: "checkmark.circle")
                    } else {
                        list(plan)
                    }
                } else {
                    ProgressView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Remove From Backup", role: .destructive) {
                    cleanup.confirm()
                    dismiss()
                }
                .disabled(cleanup.plan?.versions.isEmpty ?? true || cleanup.model.isBusy)
            }
            .padding(16)
        }
        .frame(width: 620, height: 460)
        .task { await cleanup.load() }
    }

    private func list(_ plan: CleanupPlan) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Remove \(Texts.total(plan.total)) from the backup?").font(.headline)
                Text(cleanup.purpose == .excludedFiles
                    ? "Rules exclude these files now. All their versions are deleted at the destination. The files on this Mac stay."
                    : "These files are deleted on this Mac. Their copies are deleted at the destination, too.")
                    .foregroundStyle(.secondary)
                Text("This cannot be undone.").foregroundStyle(.secondary)
            }
            .padding(16)
            List {
                ForEach(cleanup.paths) { row in
                    HStack {
                        Text(row.path.description).lineLimit(1).truncationMode(.middle).help(row.path.description)
                        Spacer()
                        if let size = row.size { Text(Texts.bytes(size)).foregroundStyle(.secondary).monospacedDigit() }
                    }
                }
                if cleanup.paths.count == PreviewModel.maximumRows { Text("And more").foregroundStyle(.secondary) }
            }
        }
    }
}
