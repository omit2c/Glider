import GliderEngine
import GliderState
import SwiftUI

struct PreviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    let preview: PreviewModel
    @State private var selection: PreviewModel.Category?

    var body: some View {
        VStack(spacing: 0) {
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
                    Label("Not everything could be read, so nothing is deleted in the backup.", systemImage: "exclamationmark.triangle.fill")
                        .symbolRenderingMode(.multicolor)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding([.horizontal, .top], 16)
                }
                ForEach(result.holds) { HoldBanner(hold: $0, preview: preview) }
                HSplitView {
                    List(categories(result), id: \.self, selection: $selection) { category in
                        LabeledContent {
                            Text(result.counts[category] ?? 0, format: .number).monospacedDigit()
                        } label: {
                            Label(category.title, systemImage: category.symbol)
                        }
                    }
                    .frame(minWidth: 240, idealWidth: 260, maxWidth: 320)
                    rows(result).frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .onAppear { selection = selection ?? categories(result).first }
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

    @ViewBuilder private func rows(_ result: PreviewModel.Result) -> some View {
        if let selection, let rows = result.rows[selection] {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(selection.explanation)
                    Text(selection.total(result.summary)).foregroundStyle(.secondary)
                }
                .padding(12)
                Divider()
                List {
                    ForEach(rows) { row in
                        HStack {
                            Image(systemName: selection.hasUnknownKinds ? selection.symbol : row.isFolder ? "folder" : "doc").foregroundStyle(.secondary).accessibilityHidden(true)
                            Text(row.path.description).lineLimit(1).truncationMode(.middle).help(row.path.description)
                            Spacer()
                            if let size = row.size { Text(Texts.bytes(size)).foregroundStyle(.secondary).monospacedDigit() }
                        }
                    }
                    if let count = result.counts[selection], count > rows.count {
                        Text("And \(count - rows.count) more").foregroundStyle(.secondary)
                    }
                }
            }
        } else {
            ContentUnavailableView(
                "Nothing to Do", systemImage: "checkmark.circle", description: Text("The backup is up to date."))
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
        case .removed: summary.removed
        case .onlineOnly: summary.onlineOnly
        case .outOfScope: summary.outOfScope
        case .unconfirmed: summary.unconfirmed
        case .blocked: summary.blocked
        case .excluded, .unreadable: nil
        }
        return total.map(Texts.total) ?? ""
    }
}
