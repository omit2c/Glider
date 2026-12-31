import GliderEngine
import GliderState
import SwiftUI

/// The exclusions of a preset with photos. Rules for names and folders make no sense there.
struct PhotoExclusionsTab: View {
    @Environment(AppModel.self) private var app
    let model: PresetModel
    let excluded: CleanupPlan?

    private var exclusions: Binding<PhotoExclusions> {
        Binding { model.preset.photos?.exclusions ?? PhotoExclusions() } set: { new in app.change(model) { $0.photos?.exclusions = new } }
    }

    var body: some View {
        Form {
            ExcludedCopies(model: model, plan: excluded)
            Section("Videos") {
                toggle(.videos, "Leave out all videos")
                toggle(.highDataRate, "Leave out videos with a very high data rate",
                       "From 160 Mbit/s, for example ProRes from an iPhone. Photos does not name the format, so Glider goes by size and length. Edited videos are always backed up.")
                    .disabled(exclusions.wrappedValue.kinds.contains(.videos))
                toggle(.livePhotoMovies, "Leave out the movies of Live Photos", "The photos themselves are backed up.")
            }
            Section("Photos") {
                Picker(selection: exclusions.raw) {
                    Text("Back up").tag(PhotoExclusions.RAW?.none)
                    Text("Leave out next to a JPEG or HEIC").tag(PhotoExclusions.RAW?.some(.duplicates))
                    Text("Leave out all").tag(PhotoExclusions.RAW?.some(.all))
                } label: {
                    Text("RAW files")
                    if exclusions.wrappedValue.raw == .all { Text("Photos that you only have as RAW are then not in the backup at all.") }
                }
                toggle(.screenshots, "Leave out screenshots")
                toggle(.hidden, "Leave out hidden photos and videos")
                toggle(.unselectedBurstPhotos, "Leave out burst photos that are not selected", "The ones that you or Photos have picked are backed up.")
            }
            Section {
                Toggle(isOn: Binding { exclusions.wrappedValue.largerThan != nil } set: { exclusions.wrappedValue.largerThan = $0 ? 4_000_000_000 : nil }) {
                    Text("Leave out large photos and videos")
                }
                if let limit = exclusions.wrappedValue.largerThan {
                    LabeledContent("Larger than") {
                        HStack {
                            TextField("Larger than", value: Binding { Double(limit) / 1e9 } set: {
                                // Whoever clears the field does not mean to leave out everything.
                                exclusions.wrappedValue.largerThan = Int64(min(max($0, 0.001), 1e6) * 1e9)
                            }, format: .number)
                                .labelsHidden().frame(width: 80).multilineTextAlignment(.trailing)
                            Text("GB")
                        }
                    }
                }
            } header: {
                Text("Size")
            } footer: {
                Text("Changes apply to the next backup. What is in the backup already stays there until you remove it.")
            }
        }
        .formStyle(.grouped)
    }

    private func toggle(_ kind: PhotoExclusions.Kind, _ title: LocalizedStringKey, _ explanation: LocalizedStringKey? = nil) -> some View {
        Toggle(isOn: Binding { exclusions.wrappedValue.kinds.contains(kind) } set: { isOn in
            if isOn { exclusions.wrappedValue.kinds.insert(kind) } else { exclusions.wrappedValue.kinds.remove(kind) }
        }) {
            Text(title)
            if let explanation { Text(explanation) }
        }
    }
}

/// Offers to remove what the preset leaves out now and what is in the backup from before.
struct ExcludedCopies: View {
    @Environment(Navigation.self) private var navigation
    @Environment(AppModel.self) private var app
    let model: PresetModel
    let plan: CleanupPlan?

    var body: some View {
        if let plan, plan.total.files > 0 {
            Section {
                LabeledContent {
                    Button("Remove From Backup…") { navigation.sheet = .cleanup(CleanupModel(.excludedFiles, of: model, in: app)) }
                        .disabled(model.isBusy)
                } label: {
                    Text("Excluded, but still in the backup")
                    Text(Texts.total(plan.total))
                }
            }
        }
    }
}
