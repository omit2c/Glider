import AppKit
import GliderEngine
import GliderState
import SwiftUI

/// macOS locks the Hidden album and tells apps nothing about it. So Glider can only say what to look for.
struct HiddenAlbumHint: View {
    var body: some View {
        LabeledContent {
            OpenPhotosButton()
        } label: {
            Notice("If the Hidden album is locked, Glider cannot see the photos in it. macOS locks it unless you change that. To back them up, open Settings, General in Photos and turn off Touch ID or password for this album. The lock has to stay off for later backups, too.", .info)
        }
    }
}

/// What the last backup says about the Hidden album.
struct HiddenAlbumSection: View {
    /// For all presets, because this Mac has only one such album.
    @AppStorage("knowsHiddenAlbum") private var isKnown = false
    let model: PresetModel

    var body: some View {
        switch model.hiddenPhotos {
        case .disappeared:
            Section {
                LabeledContent {
                    OpenPhotosButton()
                } label: {
                    Notice("The Hidden album is probably locked", .warning)
                    Text("Glider does not see your hidden photos any more. Their copies stay, but new ones are not backed up. In Photos, open Settings, General and turn off Touch ID or password for this album.")
                }
            }
        case HiddenPhotos.none? where !isKnown:
            Section {
                LabeledContent {
                    OpenPhotosButton()
                    Button("Got It") { isKnown = true }
                } label: {
                    Notice("The last backup has no hidden photos", .info)
                    Text("If you have some, the Hidden album is locked, and Glider cannot see them. In Photos, open Settings, General and turn off Touch ID or password for this album. The next backup includes them.")
                }
            }
        case HiddenPhotos.none?, .found, nil: EmptyView()
        }
    }
}

private struct OpenPhotosButton: View {
    var body: some View {
        Button("Open Photos") {
            guard let photos = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Photos") else { return }
            NSWorkspace.shared.openApplication(at: photos, configuration: .init())
        }
    }
}
