import GliderEngine
import GliderState
import SwiftUI

/// Earlier backups. A click shows what one of them has changed.
struct HistorySection: View {
    @Environment(AppModel.self) private var app
    @Environment(Navigation.self) private var navigation
    let model: PresetModel
    @State private var limit = Self.step

    private static let step = 30

    var body: some View {
        Section("History") {
            ForEach(model.runs.prefix(limit)) { run in
                Button { navigation.sheet = .run(RunDetails(run, of: model, in: app)) } label: {
                    LabeledContent {
                        HStack(spacing: 6) {
                            Text(run.status.title)
                            RunIcon(status: run.status)
                            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary).accessibilityHidden(true)
                        }
                    } label: {
                        Text(Texts.recent(run.startedAt))
                    }
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityHint("Shows what this backup changed")
            }
            if model.runs.count > limit { Button("Show Older") { limit += Self.step * 4 } }
        }
    }
}

/// Lets a failure stand out in a long list.
private struct RunIcon: View {
    let status: Catalog.Run.Status

    var body: some View {
        let (symbol, color): (String, Color) = switch status {
        case .complete: ("checkmark.circle.fill", .green)
        case .omissions: ("exclamationmark.triangle.fill", .orange)
        case .failed: ("xmark.octagon.fill", .red)
        case .running, .canceled: ("stop.circle", .secondary)
        }
        ItemIcon(symbol: symbol, color: color)
    }
}

extension Catalog.Run.Status {
    fileprivate var title: LocalizedStringKey {
        switch self {
        case .running: "Interrupted"
        case .complete: "Complete"
        case .omissions: "Files missing"
        case .failed: "Failed"
        case .canceled: "Stopped"
        }
    }
}

struct RunSheet: View {
    @Environment(\.dismiss) private var dismiss
    let details: RunDetails
    @State private var selection: RunDetails.Category?

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text("Backup from \(Texts.recent(details.run.startedAt, inSentence: true))").font(.headline).lineLimit(1)
                Spacer()
                Text(details.run.status.title).foregroundStyle(.secondary)
                RunIcon(status: details.run.status)
            }
            .padding(16)
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction).prominent()
            }
            .padding(16)
        }
        .frame(width: 820, height: 580)
        .task { await details.load() }
        .onExitCommand { dismiss() }
    }

    @ViewBuilder private var content: some View {
        if let failure = details.failure {
            ContentUnavailableView("Not Available", systemImage: "exclamationmark.triangle", description: Text(Texts.error(failure)))
        } else if let result = details.result {
            let categories = RunDetails.Category.allCases.filter { result.counts[$0, default: 0] > 0 }
            if categories.isEmpty {
                ContentUnavailableView(
                    "No Changes", systemImage: details.run.status == .complete ? "checkmark.circle" : "circle.dashed",
                    description: Text(details.run.status == .complete ? "Everything was in the backup already." : "This backup ended before it changed anything."))
            } else {
                CategoryList(categories, counts: result.counts, selection: $selection) { ($0.title, $0.symbol) } rows: { category in
                    CategoryRows(
                        result.rows[category] ?? [], count: result.counts[category] ?? 0, explanation: category.explanation,
                        total: result.totals[category].map(Texts.totalWithFolders) ?? ""
                    ) { row in
                        ItemIcon(symbol: category == .missing ? category.symbol : row.isFolder ? "folder" : "doc")
                        VStack(alignment: .leading, spacing: 2) {
                            PathText(path: row.path)
                            if let code = result.reasons[row.path], category == .missing {
                                Text(Texts.omission(code, details.model.preset.cloudService(of: row.path))).font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                        .showsInFinder(row.path, of: details.model.preset)
                    }
                }
            }
        } else {
            ProgressView()
        }
    }
}

extension RunDetails.Category {
    fileprivate var title: LocalizedStringKey {
        switch self {
        case .new: "New"
        case .changed: "Changed"
        case .deleted: "Deleted on this Mac"
        case .missing: "Missing"
        }
    }

    fileprivate var symbol: String {
        switch self {
        case .new: "plus.circle"
        case .changed: "pencil.circle"
        case .deleted: "minus.circle"
        case .missing: "exclamationmark.triangle"
        }
    }

    fileprivate var explanation: LocalizedStringKey {
        switch self {
        case .new: "This backup copied these items for the first time."
        case .changed: "This backup copied a new version of these files."
        case .deleted: "These items were gone on this Mac when this backup ran."
        case .missing: "This backup could not copy these files."
        }
    }
}
