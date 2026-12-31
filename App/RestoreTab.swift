import GliderEngine
import GliderState
import QuickLook
import SwiftUI

/// Time travel: choose a state, walk through its folders, search and restore.
struct RestoreTab: View {
    @Environment(AppModel.self) private var app
    let model: PresetModel
    @State private var browser: StateBrowser?
    @State private var look: QuickLookModel?

    var body: some View {
        Group {
            if !model.hasBackup {
                ContentUnavailableView(
                    "No Backup Yet", systemImage: "clock.arrow.circlepath", description: Text("After the first backup, you can restore files here."))
            } else if let browser, let look {
                BrowserView(browser: browser, look: look, model: model)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: model.runs.first) {
            let current = browser ?? StateBrowser(model, in: app)
            await current.load(model)
            look = look ?? QuickLookModel(model, in: app)
            browser = current
        }
        .onDisappear { look?.close() }
    }
}

private struct BrowserView: View {
    @Environment(AppModel.self) private var app
    @Environment(Navigation.self) private var navigation
    let browser: StateBrowser
    let look: QuickLookModel
    let model: PresetModel
    @State private var selection: StateBrowser.Item.ID?
    @State private var search = ""
    @State private var showsMissing = false

    private var shown: [StateBrowser.Item] { browser.results ?? browser.items }
    private var selected: StateBrowser.Item? { shown.first { $0.id == selection } }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let failure = browser.failure {
                ContentUnavailableView("Not Available", systemImage: "exclamationmark.triangle", description: Text(Texts.error(failure)))
            } else if browser.place == nil, browser.results == nil {
                sources
            } else {
                table
            }
            if let selected, !selected.isFolder {
                Divider()
                VersionList(browser: browser, item: selected, show: { look.show($0.entry) }) { version in
                    restore(isPhoto(selected) ? .photo(version.id, run: nil) : .version(version.id), name: selected.name)
                }
                .frame(height: 170)
            }
            Divider()
            footer
        }
        .searchable(text: $search, prompt: "Search all states")
        .task(id: search) {
            // Waits until the user stops typing.
            if !search.isEmpty { try? await Task.sleep(for: .milliseconds(250)) }
            if !Task.isCancelled { await browser.search(search) }
        }
        .task(id: selection) { await browser.loadVersions(of: selected) }
        .quickLookPreview(Binding { look.file } set: { if $0 == nil { look.close() } })
    }

    // MARK: Parts

    private var header: some View {
        HStack {
            if browser.results == nil {
                Button("Back", systemImage: "chevron.up") { Task { await browser.goUp() } }
                    .labelStyle(.iconOnly)
                    .help("Show the enclosing folder")
                    .keyboardShortcut(.upArrow)
                    .disabled(!browser.canGoUp)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(Array(browser.trail.enumerated()), id: \.offset) { index, step in
                            if index > 0 { Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary).accessibilityHidden(true) }
                            let isLast = index == browser.trail.count - 1
                            Button(step.name) { Task { await browser.open(step.place) } }
                                .buttonStyle(.plain)
                                .fontWeight(isLast ? .semibold : .regular)
                                .foregroundStyle(isLast ? .primary : .secondary)
                        }
                    }
                }
            } else {
                Text("Newest version of each match, also from deleted files").foregroundStyle(.secondary)
                Spacer()
            }
            if !browser.missing.isEmpty, browser.results == nil {
                Button { showsMissing = true } label: { Notice("\(browser.missing.count) files missing", .warning) }
                    .popover(isPresented: $showsMissing) { MissingFiles(items: browser.missing, preset: model.preset) }
            }
            if browser.states.count > 1 {
                Picker("State", selection: Binding { browser.run?.id } set: { id in
                    Task { await browser.show(browser.states.first { $0.id == id }) }
                }) {
                    ForEach(browser.states) { run in
                        Text(run.status == .complete ? Texts.recent(run.startedAt) : String(localized: "\(Texts.recent(run.startedAt)), files missing"))
                            .tag(Optional(run.id))
                    }
                }
                .fixedSize()
                .disabled(browser.results != nil)
            } else if let run = browser.run {
                Text(Texts.recent(run.startedAt)).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var sources: some View {
        List(browser.sources) { source in
            HStack {
                Button {
                    Task { await browser.open(.init(source: source, path: nil)) }
                } label: {
                    HStack {
                        ItemIcon(symbol: "folder.fill", color: .accentColor)
                        Text(source.folderName)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
                }
                .buttonStyle(.plain)
                Button("Restore…") {
                    if let run = browser.run { restore(.source(source.id, run: run.id), name: source.folderName) }
                }
            }
        }
    }

    private var table: some View {
        Table(shown, selection: $selection) {
            TableColumn("Name") { item in
                HStack {
                    ItemIcon(symbol: model.isPhotos && item.symbol == "doc" ? "photo" : item.symbol, color: item.isFolder ? .accentColor : .secondary)
                    Text(browser.results == nil ? item.name : item.fullPath).lineLimit(1).truncationMode(.middle)
                    if item.isSubstitute { Text("older version").font(.caption).foregroundStyle(.secondary) }
                    if item.isGone { Text("removed").font(.caption).foregroundStyle(.secondary) }
                    if browser.results != nil, item.entry.endRun != nil { Text("deleted").font(.caption).foregroundStyle(.secondary) }
                }
                .help(item.fullPath)
            }
            .width(min: 220, ideal: 420)
            TableColumn("Size") { item in
                Text(item.isFolder ? "" : Texts.bytes(item.entry.version.size)).foregroundStyle(.secondary).monospacedDigit()
            }
            .width(min: 60, ideal: 90)
            TableColumn("Modified") { item in
                Text(Texts.recent(item.entry.version.modified)).foregroundStyle(.secondary)
            }
            .width(min: 100, ideal: 170)
        }
        .contextMenu(forSelectionType: StateBrowser.Item.ID.self) { ids in
            if let item = shown.first(where: { ids.contains($0.id) }) {
                if item.isFolder, browser.results == nil { Button("Open") { Task { await browser.open(item) } } }
                if !item.isFolder { Button("Quick Look") { look.show(item.entry) }.disabled(!QuickLookModel.canShow(item.entry)) }
                Button("Restore…") { restore(item) }.disabled(item.isGone)
            }
        } primaryAction: { ids in
            guard let item = shown.first(where: { ids.contains($0.id) }), item.isFolder, browser.results == nil else { return }
            Task { await browser.open(item) }
        }
        .onKeyPress(.space) {
            guard let selected, QuickLookModel.canShow(selected.entry) else { return .ignored }
            look.show(selected.entry)
            return .handled
        }
        .overlay {
            if browser.results?.isEmpty == true {
                ContentUnavailableView.search(text: search)
            } else if browser.results == nil, browser.items.isEmpty {
                ContentUnavailableView("Empty Folder", systemImage: "folder")
            }
        }
    }

    private var footer: some View {
        HStack {
            Button("Restore Everything…") {
                if let run = browser.run { restore(.state(run.id), name: Texts.recent(run.startedAt)) }
            }
            .disabled(browser.run == nil || browser.results != nil)
            Spacer()
            if let loading = look.loading {
                LookProgress(loading: loading) { look.close() }
            } else {
                Button("Quick Look") { if let selected { look.show(selected.entry) } }
                    .help("Shows the selected file without restoring it. The space bar does the same.")
                    .disabled(selected.map { !QuickLookModel.canShow($0.entry) } ?? true)
            }
            Button("Restore Selected…") { if let selected { restore(selected) } }
                .keyboardShortcut(.defaultAction)
                .prominent()
                .disabled(selected?.isGone ?? true)
        }
        .padding(12)
    }

    /// The lists of a photo backup are at the top, and everything else in it belongs to a photo.
    private func isPhoto(_ item: StateBrowser.Item) -> Bool { model.isPhotos && !item.isFolder && item.entry.path.parent != nil }

    private func restore(_ item: StateBrowser.Item) {
        if isPhoto(item) {
            restore(.photo(item.entry.id, run: browser.results == nil ? browser.run?.id : nil), name: item.name)
        } else if let run = browser.run, browser.results == nil {
            restore(.item(item.entry.path, source: item.source.id, run: run.id), name: item.name)
        } else {
            restore(.version(item.entry.id), name: item.name)
        }
    }

    private func restore(_ selection: RestoreSelection, name: String) {
        navigation.sheet = .restore(RestoreModel(selection, name: name, of: model, in: app))
    }
}

extension StateBrowser.Item {
    fileprivate var symbol: String {
        switch entry.version.kind {
        case .folder: "folder.fill"
        case .link: "link"
        case .file: "doc"
        }
    }
}

private struct VersionList: View {
    let browser: StateBrowser
    let item: StateBrowser.Item
    let show: (Catalog.PathVersion) -> Void
    let restore: (Catalog.PathVersion) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Versions of “\(item.name)”").font(.headline).padding([.horizontal, .top], 12)
            List(browser.versions) { version in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Modified \(Texts.recent(version.entry.version.modified, inSentence: true))")
                        Text(version.endedAt.map { String(localized: "Replaced or deleted \(Texts.recent($0, inSentence: true))") } ?? String(localized: "Current"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(Texts.bytes(version.entry.version.size)).foregroundStyle(.secondary).monospacedDigit()
                    GlassIcon("Quick Look", symbol: "eye") { show(version) }
                        .help("Show this version").disabled(!QuickLookModel.canShow(version.entry))
                    Button("Restore…") { restore(version) }
                }
            }
        }
    }
}

/// A large file can take a while to arrive. Small ones are there before anybody could read this.
private struct LookProgress: View {
    let loading: QuickLookModel.Loading
    let cancel: () -> Void
    @State private var isVisible = false

    var body: some View {
        HStack(spacing: 8) {
            Text("Getting “\(loading.name)”").lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
            ProgressView(value: loading.share).frame(width: 90)
            Button("Cancel", role: .cancel, action: cancel)
        }
        .opacity(isVisible ? 1 : 0)
        .task {
            try? await Task.sleep(for: .milliseconds(300))
            isVisible = true
        }
    }
}

private struct MissingFiles: View {
    let items: [OmittedItem]
    let preset: Preset

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("These files could not be backed up in this state. If there is an older version, it is shown instead.")
                .fixedSize(horizontal: false, vertical: true)
            List(items.prefix(500)) { item in
                VStack(alignment: .leading, spacing: 2) {
                    PathText(path: item.path)
                    Text(Texts.omission(item.code, preset.cloudService(of: item.path))).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .padding()
        .frame(width: 420, height: 320)
    }
}
