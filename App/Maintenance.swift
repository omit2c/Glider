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
                if !model.health.hasNews { DamagedCopies(health: model.health) }
                LabeledContent {
                    Button("Check Backup") { app.startCheck(of: model) }.disabled(model.isBusy)
                } label: {
                    Text("Read every copy")
                    if let date = model.health.completedAt {
                        Text("Last done \(Texts.recent(date, inSentence: true)). Finds files that are damaged or missing at the destination.")
                    } else {
                        Text("Finds files that are damaged or missing at the destination.")
                    }
                }
                Toggle(isOn: Binding { model.preset.checksParts != false } set: { isOn in
                    app.change(model) { $0.checksParts = isOn ? nil : false }
                }) {
                    Text("Check a part after each backup")
                    Text(partsText)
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

    private var partsText: String {
        let health = model.health, plain = String(localized: "Reads every copy about once a month.")
        guard model.preset.checksParts != false, let start = health.roundStartedAt, health.share >= 0.01 else { return plain }
        let share = min(health.share, 0.99).formatted(.percent.precision(.fractionLength(0)))
        return plain + " " + String(localized: "\(share) done since \(start.formatted(date: .abbreviated, time: .omitted)).")
    }
}

/// Copies that could not be restored the last time somebody read them. New ones come first on the page.
struct DamageSection: View {
    @Environment(AppModel.self) private var app
    let model: PresetModel

    var body: some View {
        Section {
            Notice("\(model.health.problems.count) versions cannot be restored.", .failure)
            DamagedCopies(health: model.health)
            LabeledContent {
                Button("Stop Warning") { app.markDamageSeen(model) }.disabled(model.isBusy)
            } label: {
                Text("Your files on this Mac are not affected")
                Text("The next backup copies a file again if it still has the same contents. Earlier versions cannot be repaired. If there are many damaged copies, check the drive or server.")
            }
        }
    }
}

private struct DamagedCopies: View {
    let health: BackupHealth

    var body: some View {
        PathGroup("Damaged or missing", health.problems.map { ($0.path, reason($0)) })
    }

    private func reason(_ problem: IntegrityReport.Problem) -> String {
        switch health.obstacles[problem.version.id] {
        case .damagedAgain: String(localized: "Damaged again after Glider had made a new copy")
        case .changedOutside: String(localized: "Changed at the destination by someone else. Glider makes a new copy once you move this one away")
        case nil: Texts.restoreProblem(problem.reason)
        }
    }
}

private struct IntegrityResult: View {
    let report: IntegrityReport

    var body: some View {
        if let failure = report.failure {
            Notice("The check ended early. \(Texts.error(failure))", .failure)
        } else if report.wasCanceled {
            Notice("The check was stopped.", .stopped)
        } else if report.problems.isEmpty {
            Notice("The backup is intact. \(Texts.total(report.intact)) checked.", .success)
        }
        PathGroup("Uncertain, check again", report.uncertain.map { ($0.path, Texts.restoreProblem($0.reason)) })
    }
}

private struct CleanupResult: View {
    let report: CleanupReport

    var body: some View {
        if let failure = report.failure {
            Notice("Old copies could not be removed. \(Texts.error(failure))", .warning)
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
                Text(cleanup.purpose == .excludedFiles && cleanup.model.isPhotos
                    ? "The preset leaves these files out now. All their versions are deleted at the destination. Your Photos library stays as it is, and copies of photos that are not in it any more are kept."
                    : cleanup.purpose == .excludedFiles
                    ? "Rules exclude these files now. All their versions are deleted at the destination. The files on this Mac stay."
                    : "These files are deleted on this Mac. Their copies are deleted at the destination, too.")
                    .foregroundStyle(.secondary)
                Text("This cannot be undone.").foregroundStyle(.secondary)
            }
            .padding(16)
            Divider()
            List {
                ForEach(cleanup.paths) { row in
                    HStack {
                        PathText(path: row.path)
                        Spacer()
                        if let size = row.size { Text(Texts.bytes(size)).foregroundStyle(.secondary).monospacedDigit() }
                    }
                    .listRowSeparator(.hidden)
                }
                if cleanup.paths.count == PreviewModel.maximumRows { Text("And more").foregroundStyle(.secondary).listRowSeparator(.hidden) }
            }
            .listStyle(.inset(alternatesRowBackgrounds: true))
        }
    }
}
