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
                if let photos = result.photos, photos.toCopy > 0 || photos.excluded.files > 0 { PhotosBanner(photos: photos, mode: preview.model.preset.cloudMode) }
                if categories(result).isEmpty {
                    if result.isComplete, result.holds.isEmpty {
                        ContentUnavailableView(
                            "Nothing to Do", systemImage: "checkmark.circle", description: Text("The backup is up to date."))
                    } else {
                        Spacer()
                    }
                } else {
                    CategoryList(categories(result), counts: result.counts, selection: $selection) { ($0.title(isPhotos: isPhotos, cloud), $0.symbol(cloud)) } rows: { category in
                        rows(result, category)
                    }
                }
            }
        } else {
            LookingView(name: preview.model.preset.name, progress: preview.progress)
        }
    }

    private var isPhotos: Bool { preview.model.isPhotos }
    private var cloud: String { Texts.cloud(preview.model.preset) }

    private func categories(_ result: PreviewModel.Result) -> [PreviewModel.Category] {
        PreviewModel.Category.allCases.filter { result.counts[$0, default: 0] > 0 }
    }

    @ViewBuilder private func rows(_ result: PreviewModel.Result, _ category: PreviewModel.Category) -> some View {
        if let rows = result.rows[category] {
            CategoryRows(rows, count: result.counts[category] ?? 0, explanation: category.explanation(isPhotos: isPhotos), total: category.total(result.summary)) { row in
                ItemIcon(symbol: category.hasUnknownKinds && !(isPhotos && category == .excluded) ? category.symbol(cloud) : row.isFolder ? "folder" : isPhotos ? "photo" : "doc")
                PathText(path: row.path)
            }
        }
    }
}

/// What Glider is doing until the preview is there. A large iCloud Drive can take minutes.
struct LookingView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let name: String
    let progress: RunProgress
    /// Empty at first, because most previews are there before anybody gets bored.
    @State private var remark: Int?

    var body: some View {
        VStack(spacing: 0) {
            Text(step).font(.headline).lineLimit(1).truncationMode(.middle)
            // Without an earlier backup, nobody knows how much there is, and the bar only shows that something happens.
            ProgressView(value: progress.scanned).progressViewStyle(.linear).padding(.vertical, 8)
            // The lines keep their places while they are empty, so that nothing jumps.
            VStack(spacing: 4) {
                Text("\(progress.itemsFound) items found").monospacedDigit().opacity(progress.itemsFound > 0 ? 1 : 0)
                Text(verbatim: folder ?? " ").lineLimit(1).truncationMode(.middle)
            }
            .foregroundStyle(.secondary)
            ZStack(alignment: .top) {
                if let remark {
                    Text(Self.remarks[remark % Self.remarks.count]).multilineTextAlignment(.center).id(remark).transition(.opacity)
                }
            }
            .frame(height: 40, alignment: .top)
            .padding(.top, 28)
            .accessibilityHidden(true)
        }
        .frame(width: 440)
        .task {
            var next = Int.random(in: 0..<Self.remarks.count)
            try? await Task.sleep(for: .seconds(4))
            while !Task.isCancelled {
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.4)) { remark = next }
                next += 1
                try? await Task.sleep(for: .seconds(7))
            }
        }
    }

    private var step: LocalizedStringKey {
        if progress.phase != .scanning { return "Checking the destination" }
        return progress.scannedItem == nil && progress.itemsFound > 0 ? "Putting the list together" : "Looking for changes in “\(name)”"
    }

    private var folder: String? { progress.scannedItem.map { ($0.parent ?? $0).description } }

    /// Never about lost or deleted files. That is not funny in a backup app.
    private static let remarks: [LocalizedStringKey] = [
        "Opening every drawer. Even the one with the cables.",
        "Somewhere in here is a PDF you meant to read.",
        "Folders in folders in folders in folders.",
        "No peeking. Glider only looks at names, sizes and dates.",
        "“Final”, “Final 2”, “Final really”. We have all been there.",
        "So many screenshots. They all seemed important at the time.",
        "Still faster than tidying up.",
        "Nothing is copied yet. This is only a look around.",
        "Good moment for a coffee. Glider does not drink any.",
    ]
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

/// What the numbers below do not tell: how many photos these files are, and where they come from.
private struct PhotosBanner: View {
    let photos: PhotoCount
    let mode: CloudMode

    var body: some View {
        HStack(alignment: .top) {
            Image(systemName: "photo.on.rectangle").foregroundStyle(.secondary).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("\(photos.toCopy) of \(photos.items) photos and videos are new or changed.")
                Group {
                    if photos.excluded.files > 0 { Text("Left out by the exclusions: \(Texts.total(photos.excluded))") }
                    if photos.toCopy > 0 {
                        Text(mode == .localOnly
                            ? "Photos does not say in advance which of them are only in iCloud. The backup leaves those out and lists them."
                            : "Photos does not say in advance which of them are only in iCloud. The backup downloads those. If this Mac gets full, it waits until macOS has freed up space, or the next backup goes on.")
                    }
                }
                .font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        Divider()
    }
}

private struct HoldBanner: View {
    let hold: PresetModel.Hold
    let preview: PreviewModel
    @State private var isAsking = false

    var body: some View {
        HStack(alignment: .top) {
            Image(systemName: "hand.raised.fill").foregroundStyle(.orange)
            HoldText(hold: hold, isPhotos: preview.model.isPhotos)
            Spacer()
            Button(!hold.needsSecondLook ? "Allow…" : preview.model.isPhotos && hold.reason == .newFolder ? "Same Library" : "This Is Correct") {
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
    func title(isPhotos: Bool, _ cloud: String) -> LocalizedStringKey {
        switch self {
        case .outOfScope where isPhotos: "Not found"
        case .removed where isPhotos: "Deleted in Photos"
        case .new: "New"
        case .changed: "Changed"
        case .moved: "Moved"
        case .toVerify: "To compare"
        case .toRepair: "To repair"
        case .removed: "Deleted on this Mac"
        case .onlineOnly: "Only in \(cloud)"
        case .excluded: "Excluded"
        case .outOfScope: "No longer included"
        case .unconfirmed: "Not found"
        case .blocked: "Cannot be stored"
        case .unreadable: "Cannot be read"
        }
    }

    /// Apple wants its own symbol only for iCloud.
    func symbol(_ cloud: String) -> String {
        switch self {
        case .new: "plus.circle"
        case .changed: "pencil.circle"
        case .moved: "arrow.right.circle"
        case .toVerify: "equal.circle"
        case .toRepair: "bandage"
        case .removed: "minus.circle"
        case .onlineOnly: cloud == CloudService.iCloud.name ? "icloud" : "cloud"
        case .excluded: "nosign"
        case .outOfScope: "tray"
        case .unconfirmed: "questionmark.circle"
        case .blocked, .unreadable: "exclamationmark.triangle"
        }
    }

    /// Nobody looked at these items, so they may be files or folders.
    var hasUnknownKinds: Bool { self == .excluded || self == .unreadable }

    func explanation(isPhotos: Bool) -> LocalizedStringKey {
        switch self {
        case .outOfScope where isPhotos: "These files are not in Photos any more, but Photos has not said that they were deleted. Their copies stay."
        case .removed where isPhotos: "These photos were deleted, or their edits were undone. The strategy of the preset decides what happens to their copies."
        case .excluded where isPhotos: "The preset leaves these files out. If one of them is in the backup already, its copy stays until you remove it under Exclusions."
        case .new: "These items are not in the backup yet."
        case .changed: "The backup has an earlier version of these files."
        case .moved: "These photos were hidden or shown again, or you have chosen another place for hidden photos. Their copies move within the backup."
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
        case .moved: summary.moved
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
