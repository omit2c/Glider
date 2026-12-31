import GliderEngine
import GliderState
import SwiftUI

struct PresetEditor: View {
    @Environment(AppModel.self) private var app
    @Environment(Navigation.self) private var navigation
    @Environment(PhotosAccess.self) private var photosAccess
    @Environment(\.dismiss) private var dismiss
    private let model: PresetModel?
    @State private var draft: PresetDraft
    @State private var failure: String?
    @State private var showsIssues = false
    @State private var isLoadingCloud = false
    @State private var oneDrives: [CloudFolder] = []
    @State private var retentionPlan: CleanupPlan?
    @State private var asksAboutNewSet = false

    init(model: PresetModel?, startsWithPhotos: Bool = false) {
        self.model = model
        var draft = model.map { PresetDraft($0.preset) } ?? PresetDraft()
        if model == nil, startsWithPhotos { draft.isPhotos = true }
        draft.hasVersions = model?.runs.contains { $0.strategy == .versioned && [.complete, .omissions].contains($0.status) } ?? false
        _draft = State(initialValue: draft)
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                if draft.isNew, photosAccess.status != .notSupported {
                    Section {
                        Picker("Back up", selection: $draft.isPhotos) {
                            Text("Files and Folders").tag(false)
                            Text("Photos").tag(true)
                        }
                        .pickerStyle(.segmented)
                    }
                }
                Section { TextField("Name", text: $draft.preset.name, prompt: Text(draft.isPhotos ? "My Photos" : "My Files")) }
                if draft.isPhotos { photos } else if model?.isPhotos == true {
                    Section("Photos") { Text("You can restore these photos to a folder. This Mac cannot continue the backup. To back up its photos, create a new preset.") }
                } else { sources }
                destination
                strategy
                cloud
                AdvancedSection(preset: $draft.preset, isPhotos: draft.isPhotos)
            }
            .formStyle(.grouped)
            Divider()
            footer
        }
        .frame(width: 580, height: 640)
        .task { oneDrives = await app.oneDriveFolders() }
        .confirmationDialog("Start a new backup?", isPresented: $asksAboutNewSet) {
            Button("Save and Start New") { save() }
        } message: {
            Text(draft.consequences.contains(.newStrategy)
                ? "Earlier states can only be kept with the versioned strategy. The existing backup stays where it is, and the next one copies everything into a new folder."
                : "The existing backup stays where it is. The next one copies everything to the new destination.")
        }
        .confirmationDialog("Keep earlier versions for a shorter time?", isPresented: isPresent($retentionPlan), presenting: retentionPlan) { _ in
            Button("Save", role: .destructive) { save() }
        } message: { plan in
            Text("After the next complete backup, Glider deletes \(Texts.total(plan.total)) in earlier versions. \(plan.droppedRuns.count) earlier states can then no longer be restored.")
        }
    }

    // MARK: Parts

    private var sources: some View {
        Section {
            ForEach(draft.preset.sources) { source in
                HStack {
                    ItemIcon(symbol: "folder")
                    VStack(alignment: .leading, spacing: 2) {
                        Text(source.folderName)
                        if let folder = source.folder {
                            Text(Texts.place(folder.lastKnownPath)).font(.subheadline).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle).help(folder.lastKnownPath)
                        }
                    }
                    Spacer()
                    GlassIcon("Choose Another Folder", symbol: "folder.badge.gearshape") { Task { await move(source) } }
                        .help("The folder is somewhere else now")
                        .accessibilityLabel(Text("Choose another folder for \(source.folderName)"))
                    GlassIcon("Remove", symbol: "minus") { draft.removeSource(source.id) }
                        .help("Remove. Its files stay in the backup")
                        .accessibilityLabel(Text("Remove \(source.folderName)"))
                }
            }
            HStack {
                GlassMenu("Add Folder") {
                    Button("Choose…") { Task { await choose() } }
                    Divider()
                    if Sandbox.isActive {
                        // Glider can only open what is chosen in the panel, so each of these opens it at the right place.
                        Button("iCloud Drive…") { Task { await choose(from: CloudFolder.driveURL) } }
                        Button("App Folders in iCloud Drive…") { Task { await chooseAppFolders() } }
                        Button("OneDrive…") { Task { await choose(from: CloudFolder.storage) } }
                        Divider()
                        Button("Desktop…") { Task { await choose(from: Sandbox.home.appending(path: "Desktop")) } }
                        Button("Documents…") { Task { await choose(from: Sandbox.home.appending(path: "Documents")) } }
                    } else {
                        Button("iCloud Drive") { Task { await addCloud(withApps: false) } }
                        Button("iCloud Drive With App Folders") { Task { await addCloud(withApps: true) } }
                        ForEach(oneDrives) { folder in Button { Task { await add(folder) } } label: { Text(verbatim: folder.displayName) } }
                        Divider()
                        Button("Desktop") { add([.desktopDirectory]) }
                        Button("Documents") { add([.documentDirectory]) }
                    }
                }
                .fixedSize()
                if isLoadingCloud { ProgressView().controlSize(.small) }
            }
            if draft.preset.includesCloudApps == true {
                Toggle("Add folders of new apps in iCloud Drive automatically", isOn: Binding {
                    draft.preset.includesCloudApps == true
                } set: { draft.preset.includesCloudApps = $0 ? true : nil })
            }
        } header: {
            Text("Back Up")
        }
    }

    private var photos: some View {
        Section {
            HStack {
                ItemIcon(symbol: "photo.on.rectangle")
                VStack(alignment: .leading, spacing: 2) {
                    Text("Photos library")
                    Text("Originals and edited versions").font(.subheadline).foregroundStyle(.secondary)
                }
            }
            Picker(selection: $draft.photos.folders) {
                ForEach(PhotoSettings.Folders.allCases, id: \.self) { Text(Texts.folders($0)).tag($0) }
            } label: {
                Text("Folders")
                Text(verbatim: Texts.example(draft.photos.folders))
                if draft.preset.backupSetID != nil, draft.consequences.isEmpty {
                    Text("If you change this, it only applies to new photos. Those in the backup stay in their folders.")
                }
            }
            Picker(selection: $draft.photos.albums) {
                ForEach([PhotoSettings.Albums.list, .folders, .none], id: \.self) { Text(Texts.albums($0)).tag($0) }
            } label: {
                Text("Albums")
                Text(Texts.explanation(draft.photos.albums))
            }
            Toggle(isOn: $draft.photos.writesSidecars) {
                Text("Information for other apps")
                Text("Adds a small XMP file to each photo and video, with the date, place, caption, keywords and favorites from Photos. Immich, digiKam and darktable can read it. The photos themselves stay as they are.")
                if #unavailable(macOS 27.3) { Text("The date is only included on macOS 27.3 or later.") }
            }
            Toggle(isOn: $draft.photos.includesShared) {
                Text("Include shared albums")
                Text("Your own ones and those of others, in a folder of their own. If you turn this off later, their copies stay.")
            }
            Picker(selection: $draft.photos.hidden) {
                ForEach(PhotoSettings.Hidden.allCases, id: \.self) { Text(Texts.hidden($0)).tag($0) }
            } label: {
                Text("Hidden photos")
                Text(Texts.explanation(draft.photos.hidden))
            }
            if draft.photos.hidden != .excluded { HiddenAlbumHint() }
            PhotosAccessNotice(beforeAsking: false)
        } header: {
            Text("Back Up")
        } footer: {
            Text("A Shared Library is included. Under Exclusions, you can leave out videos, screenshots and more before you start the first backup.")
        }
    }

    private var destination: some View {
        Section("Destination") {
            LabeledContent {
                Button(draft.hasDestination ? "Change…" : "Choose…") { Task { await chooseDestination() } }
            } label: {
                if draft.hasDestination {
                    Text(URL(filePath: draft.preset.destination.lastKnownPath).lastPathComponent)
                    let path = draft.preset.destination.lastKnownPath + "/" + (draft.preset.destinationSubfolder ?? draft.preset.suggestedSubfolder)
                    Text(Texts.place(path)).lineLimit(1).truncationMode(.middle).help(path)
                } else {
                    Text("A folder on an external drive or a server")
                }
            }
            if draft.consequences.contains(.newDestination) {
                Notice("The existing backup stays where it is, and a new one starts here.", .info)
            }
        }
    }

    private var strategy: some View {
        Section("Strategy") {
            Picker("Strategy", selection: $draft.preset.strategy) {
                ForEach(draft.isPhotos ? [Strategy.incremental, .versioned, .mirror] : [.versioned, .mirror, .incremental], id: \.self) { strategy in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(Texts.strategy(strategy))
                        Text(Texts.explanation(strategy, isPhotos: draft.isPhotos)).font(.subheadline).foregroundStyle(.secondary)
                    }
                    .tag(strategy)
                }
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
            if draft.isPhotos, draft.preset.strategy != .incremental {
                Notice("A photo viewer on your server may also show what is in the folders “Versions” and “Deleted”.", .info)
            }
            if draft.preset.strategy != .incremental {
                Toggle(
                    draft.preset.strategy == .versioned ? "Delete old versions" : "Delete old copies of deleted files",
                    isOn: Binding { draft.preset.retention.days != nil } set: { draft.preset.retention.days = $0 ? 90 : nil })
                if let days = draft.preset.retention.days {
                    LabeledContent("Keep them for") {
                        HStack {
                            TextField("Days", value: Binding { days } set: { draft.preset.retention.days = $0 }, format: .number)
                                .labelsHidden().frame(width: 60).multilineTextAlignment(.trailing)
                            Text("days")
                        }
                    }
                }
            }
        }
    }

    private var cloud: some View {
        // Glider cannot remove a download from Photos, so there is nothing to choose about that.
        let services = Texts.cloud(draft.preset)
        let title: LocalizedStringKey = draft.isPhotos ? "Photos in iCloud" : "Files in \(services)"
        return Section(title) {
            Picker(title, selection: $draft.preset.cloudMode) {
                ForEach(draft.isPhotos ? [CloudMode.saveSpace, .localOnly] : CloudMode.allCases, id: \.self) { mode in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(Texts.cloudMode(mode, isPhotos: draft.isPhotos))
                        Text(Texts.explanation(mode, isPhotos: draft.isPhotos, services)).font(.subheadline).foregroundStyle(.secondary)
                    }
                    .tag(mode)
                }
            }
            .pickerStyle(.radioGroup)
            .labelsHidden()
        }
    }

    private var footer: some View {
        HStack(alignment: .top) {
            if let failure {
                Notice(verbatim: failure, .warning)
            } else if showsIssues, let issue = draft.issues.first {
                Notice(verbatim: Texts.issue(issue), .warning)
            }
            Spacer()
            Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
            Button(draft.isNew ? "Create" : "Save") { Task { await confirm() } }.keyboardShortcut(.defaultAction).prominent()
        }
        .padding(16)
    }

    // MARK: Actions

    private func attempt(_ work: () throws -> Void) {
        do {
            try work()
            failure = nil
        } catch { failure = Texts.error(error) }
    }

    private func choose(from folder: URL? = nil) async {
        let message = folder == nil ? String(localized: "Choose the folders to back up.")
            : String(localized: "Click “Add” to back up this folder, or choose others.")
        await choose(message, from: folder)
    }

    private func chooseAppFolders() async {
        await choose(
            String(localized: "Select the folders of apps, several with ⌘. New ones are not added automatically."), from: CloudFolder.driveURL)
    }

    private func choose(_ message: String, from folder: URL?) async {
        let folders = await Panels.folders(String(localized: "Add"), message: message, several: true, from: folder)
        attempt { for folder in folders { try draft.addSource(folder) } }
    }

    private func add(_ folders: [FileManager.SearchPathDirectory]) {
        attempt { for folder in folders { try draft.addSource(FileManager.default.url(for: folder, in: .userDomainMask, appropriateFor: nil, create: false)) } }
    }

    private func addCloud(withApps: Bool) async {
        isLoadingCloud = true
        defer { isLoadingCloud = false }
        do {
            let folders = try await app.cloudFolders()
            try draft.addSources(for: withApps ? folders : folders.filter(\.isDrive))
            if withApps { draft.preset.includesCloudApps = true }
            explain(locked: folders.filter { $0.problem != nil && (withApps || $0.isDrive) })
        } catch { failure = String(localized: "iCloud Drive cannot be read. \(Texts.error(error))") }
    }

    private func add(_ account: CloudFolder) async {
        isLoadingCloud = true
        defer { isLoadingCloud = false }
        do {
            let folder = try await app.check(account)
            try draft.addSources(for: [folder])
            explain(locked: folder.problem == nil ? [] : [folder])
        } catch { failure = Texts.error(error) }
    }

    private func explain(locked: [CloudFolder]) {
        failure = locked.isEmpty ? nil : String(
            localized: "Glider has no access to \(locked.map(\.displayName).formatted(.list(type: .and))). Allow it in System Settings under Privacy & Security.")
    }

    private func move(_ source: Preset.Source) async {
        guard let folder = await Panels.folder(
            String(localized: "Choose"), message: String(localized: "Where is “\(source.folderName)” now?")) else { return }
        attempt { try draft.moveSource(source.id, to: folder) }
    }

    private func chooseDestination() async {
        let folder = await Panels.folder(
            String(localized: "Choose"), message: String(localized: "Glider creates a folder “Glider Backups” in the folder you choose."))
        if let folder { attempt { try draft.setDestination(folder) } }
    }

    private func confirm() async {
        showsIssues = true
        guard draft.issues.isEmpty else { return failure = nil }
        if draft.isNew, draft.isPhotos {
            await photosAccess.ask()
            // The section with the photos says what to do.
            guard photosAccess.status == .full else { return failure = String(localized: "Glider needs access to all photos.") }
        }
        if !draft.consequences.isEmpty { return asksAboutNewSet = true }
        if draft.shortensRetention, let model {
            do {
                let plan = try await app.planRetention(draft.preset.retention, of: model)
                if !plan.isEmpty { return retentionPlan = plan }
            } catch { return failure = Texts.error(error) }
        }
        save()
    }

    private func save() {
        attempt {
            let saved = try app.save(draft.result(besides: app.presets.map(\.preset)))
            navigation.selection = saved.id
            navigation.tab = .overview
            dismiss()
        }
    }
}

/// Numbers that Glider can choose by itself.
private struct AdvancedSection: View {
    @Binding var preset: Preset
    let isPhotos: Bool
    @State private var isExpanded = false

    var body: some View {
        Section {
            DisclosureGroup("Advanced", isExpanded: $isExpanded) {
                limit("Small files at once", $preset.concurrency.smallCopies, start: 8)
                limit("Large files at once", $preset.concurrency.largeCopies, start: 1)
                limit("Downloads from \(Texts.cloud(preset)) at once", $preset.concurrency.downloads, start: 4)
                if !isPhotos { gigabytes("Space for downloads", $preset.downloadBudget, Preset.defaultDownloadBudget) }
                gigabytes("Always keep free on this Mac", $preset.freeSpaceReserve, Preset.defaultFreeSpaceReserve)
                if !isPhotos {
                    LabeledContent("Recommend to exclude folders from") {
                        HStack {
                            TextField("Files", value: $preset.suggestions.files, format: .number).labelsHidden().frame(width: 80).multilineTextAlignment(.trailing)
                            Text("files")
                        }
                    }
                }
            }
        }
    }

    private func limit(_ title: LocalizedStringKey, _ value: Binding<Int?>, start: Int) -> some View {
        LabeledContent(title) {
            HStack {
                Toggle("Automatic", isOn: Binding { value.wrappedValue == nil } set: { value.wrappedValue = $0 ? nil : start })
                if let number = value.wrappedValue {
                    Stepper(value: Binding { number } set: { value.wrappedValue = $0 }, in: 1...32) { Text(number, format: .number).monospacedDigit() }
                }
            }
        }
    }

    private func gigabytes(_ title: LocalizedStringKey, _ value: Binding<Int64?>, _ standard: Int64) -> some View {
        LabeledContent(title) {
            HStack {
                TextField(title, value: Binding { Double(value.wrappedValue ?? standard) / 1e9 } set: { value.wrappedValue = Int64($0 * 1e9) }, format: .number)
                    .labelsHidden().frame(width: 80).multilineTextAlignment(.trailing)
                Text("GB")
            }
        }
    }
}
