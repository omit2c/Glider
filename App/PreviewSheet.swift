import GliderEngine
import GliderState
import SwiftUI

struct PreviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    let preview: PreviewModel
    @State private var selection: PreviewModel.Category?

    var body: some View {
        VStack(spacing: 0) {
            Text("Preview of “\(preview.model.preset.name)”").font(.headline).lineLimit(1).padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack {
                if preview.result != nil, preview.isRunning {
                    ProgressView().controlSize(.small)
                    Text("Looking again…").foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Back Up Now") {
                    preview.backUpNow()
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .prominent()
                .disabled(preview.result == nil || preview.isRunning || preview.model.isBusy)
            }
            .padding(16)
        }
        .frame(width: 820, height: 580)
        .onAppear { preview.start() }
        .onDisappear { preview.cancel() }
    }

    @ViewBuilder private var content: some View {
        if let failure = preview.failure {
            ContentUnavailableView {
                Label("No Preview", systemImage: "exclamationmark.triangle")
            } description: {
                Text(Texts.error(failure))
            } actions: {
                Button("Try Again") { preview.start() }
            }
        } else if let result = preview.result {
            VStack(spacing: 0) {
                if !result.isComplete {
                    Notice("Not everything could be read, so nothing is deleted in the backup.", .warning)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding([.horizontal, .top], 16)
                }
                ForEach(result.holds) { HoldBanner(hold: $0, preview: preview) }
                if categories(result).isEmpty {
                    if result.isComplete, result.holds.isEmpty {
                        ContentUnavailableView(
                            "Nothing to Do", systemImage: "checkmark.circle", description: Text("The backup is up to date."))
                    } else {
                        Spacer()
                    }
                } else {
                    CategoryList(categories(result), counts: result.counts, selection: $selection) { ($0.title, $0.symbol) } rows: { category in
                        rows(result, category)
                    }
                }
            }
        } else {
            VStack(spacing: 12) {
                ProgressView()
                Text("Looking for changes in “\(preview.model.preset.name)”").foregroundStyle(.secondary)
            }
        }
    }

    private func categories(_ result: PreviewModel.Result) -> [PreviewModel.Category] {
        PreviewModel.Category.allCases.filter { result.counts[$0, default: 0] > 0 }
    }

    @ViewBuilder private func rows(_ result: PreviewModel.Result, _ category: PreviewModel.Category) -> some View {
        if let rows = result.rows[category] {
            CategoryRows(rows, count: result.counts[category] ?? 0, explanation: category.explanation, total: category.total(result.summary)) { row in
                ItemIcon(symbol: category.hasUnknownKinds ? category.symbol : row.isFolder ? "folder" : "doc")
                PathText(path: row.path)
            }
        }
    }
}

/// Categories with their numbers on the left, and what belongs to the selected one on the right.
struct CategoryList<Category: Hashable, Rows: View>: View {
    private let categories: [Category]
    private let counts: [Category: Int]
    @Binding private var selection: Category?
    private let label: (Category) -> (title: LocalizedStringKey, symbol: String)
    private let rows: (Category) -> Rows

    init(
        _ categories: [Category], counts: [Category: Int], selection: Binding<Category?>,
        label: @escaping (Category) -> (title: LocalizedStringKey, symbol: String), @ViewBuilder rows: @escaping (Category) -> Rows
    ) {
        (self.categories, self.counts, _selection, self.label, self.rows) = (categories, counts, selection, label, rows)
    }

    var body: some View {
        HSplitView {
            List(categories, id: \.self, selection: $selection) { category in
                LabeledContent {
                    if let count = counts[category] { Text(count, format: .number).monospacedDigit() }
                } label: {
                    Label(label(category).title, systemImage: label(category).symbol)
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .frame(minWidth: 220, idealWidth: 240, maxWidth: 320)
            Group { if let selection { rows(selection) } }.frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
        }
        .onChange(of: categories, initial: true) { _, categories in
            if !categories.contains(where: { $0 == selection }) { selection = categories.first }
        }
    }
}

struct CategoryRows<Name: View>: View {
    private let rows: [PreviewModel.Row]
    private let count: Int
    private let explanation: LocalizedStringKey
    private let total: String
    private let name: (PreviewModel.Row) -> Name

    init(
        _ rows: [PreviewModel.Row], count: Int, explanation: LocalizedStringKey, total: String,
        @ViewBuilder name: @escaping (PreviewModel.Row) -> Name
    ) {
        (self.rows, self.count, self.explanation, self.total, self.name) = (rows, count, explanation, total, name)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(explanation)
                if !total.isEmpty { Text(total).foregroundStyle(.secondary) }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            Divider()
            List {
                ForEach(rows) { row in
                    HStack {
                        name(row)
                        Spacer()
                        if let size = row.size { Text(Texts.bytes(size)).foregroundStyle(.secondary).monospacedDigit() }
                    }
                    .listRowSeparator(.hidden)
                }
                if count > rows.count {
                    Text("And \(count - rows.count) more").foregroundStyle(.secondary).listRowSeparator(.hidden)
                }
            }
            .listStyle(.inset(alternatesRowBackgrounds: true))
        }
    }
}

private struct HoldBanner: View {
    let hold: PresetModel.Hold
    let preview: PreviewModel
    @State private var isAsking = false

    var body: some View {
        HStack(alignment: .top) {
            Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
            HoldText(hold: hold)
            Spacer()
            Button(hold.needsSecondLook ? "This Is Correct" : "Allow…") {
                if hold.needsSecondLook { allow() } else { isAsking = true }
            }
            .disabled(preview.isRunning)
        }
        .padding(12)
        .background(.orange.opacity(0.12), in: .rect(cornerRadius: 8))
        .padding([.horizontal, .top], 16)
        .padding(.bottom, hold == preview.result?.holds.last ? 16 : 0)
        .confirmationDialog("Allow these changes in the backup?", isPresented: $isAsking) {
            Button("Allow", role: .destructive, action: allow)
        } message: {
            if case .manyChanges(let extent) = hold.reason {
                Text("""
                    Removed: \(Texts.total(extent.removals))
                    Replaced: \(Texts.total(extent.replacements))
                    \(preview.model.preset.strategy == .versioned
                        ? String(localized: "Earlier versions stay in the backup.")
                        : String(localized: "Replaced versions are gone for good."))
                    """)
            }
        }
    }

    private func allow() {
        preview.approve(hold)
        preview.start()
    }
}

extension PreviewModel.Category {
    var title: LocalizedStringKey {
        switch self {
        case .new: "New"
        case .changed: "Changed"
        case .toVerify: "To compare"
        case .toRepair: "To repair"
        case .removed: "Deleted on this Mac"
        case .onlineOnly: "Only in iCloud"
        case .excluded: "Excluded"
        case .outOfScope: "No longer included"
        case .unconfirmed: "Not found"
        case .blocked: "Cannot be stored"
        case .unreadable: "Cannot be read"
        }
    }

    var symbol: String {
        switch self {
        case .new: "plus.circle"
        case .changed: "pencil.circle"
        case .toVerify: "equal.circle"
        case .toRepair: "bandage"
        case .removed: "minus.circle"
        case .onlineOnly: "icloud"
        case .excluded: "nosign"
        case .outOfScope: "tray"
        case .unconfirmed: "questionmark.circle"
        case .blocked, .unreadable: "exclamationmark.triangle"
        }
    }

    /// Nobody looked at these items, so they may be files or folders.
    var hasUnknownKinds: Bool { self == .excluded || self == .unreadable }

    var explanation: LocalizedStringKey {
        switch self {
        case .new: "These items are not in the backup yet."
        case .changed: "The backup has an earlier version of these files."
        case .toVerify: "These files look unchanged but may have been replaced. Glider compares their contents and copies only what differs."
        case .toRepair: "The last check found their copies damaged or missing. Glider copies these files again."
        case .removed: "These items are gone on this Mac. The strategy of the preset decides what happens to their copies."
        case .onlineOnly: "The contents of these files are not on this Mac."
        case .excluded: "Rules leave these items out. Nothing inside them was looked at, so their size is unknown."
        case .outOfScope: "These items are in the backup, but the preset does not include them any more. Their copies stay."
        case .unconfirmed: "These items were not found, but it is not certain that they were deleted. Their copies stay."
        case .blocked: "Something at the destination or a similar name is in the way."
        case .unreadable: "Glider has no access to these items."
        }
    }

    func total(_ summary: ChangePlan.Summary) -> String {
        let total: ChangePlan.Total? = switch self {
        case .new: summary.new
        case .changed: summary.changed
        case .toVerify: summary.toVerify
        case .toRepair: summary.toRepair
        case .removed: summary.removed
        case .onlineOnly: summary.onlineOnly
        case .outOfScope: summary.outOfScope
        case .unconfirmed: summary.unconfirmed
        case .blocked: summary.blocked
        case .excluded, .unreadable: nil
        }
        return total.map(Texts.totalWithFolders) ?? ""
    }
}
