import AppKit
import GliderEngine
import GliderPhotos
import SwiftUI

/// Whether Glider may read the Photos library. Glider can ask during onboarding or when the user sets up a Photos preset.
@MainActor @Observable final class PhotosAccess {
    enum Status {
        /// Needs a newer version of macOS.
        case notSupported
        case notAsked, denied
        /// Only photos that the user has picked, which is no backup.
        case limited
        case full
    }

    private(set) var status = PhotosAccess.current

    static var library: (any PhotoLibrary)? {
        guard #available(macOS 27, *) else { return nil }
        #if DEBUG
        // For a small first backup: `defaults write <bundle ID> PhotoSample 40`
        let sample = UserDefaults.standard.integer(forKey: "PhotoSample")
        if sample > 0 { return SystemPhotoLibrary(sample: sample) }
        #endif
        return SystemPhotoLibrary()
    }

    private static var current: Status {
        guard #available(macOS 27, *) else { return .notSupported }
        return status(SystemPhotoLibrary.access)
    }

    @available(macOS 27, *) private static func status(_ access: SystemPhotoLibrary.Access) -> Status {
        switch access {
        case .notAsked: .notAsked
        case .denied: .denied
        case .limited: .limited
        case .full: .full
        }
    }

    func refresh() { status = Self.current }

    func ask() async {
        guard #available(macOS 27, *) else { return }
        status = Self.status(await SystemPhotoLibrary.requestAccess())
    }

    static func openSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos")!)
    }
}

/// Says what to do if Glider cannot read all photos. Shows nothing if it can.
struct PhotosAccessNotice: View {
    @Environment(PhotosAccess.self) private var access
    /// Nobody has to hear about a question that is still to come.
    var beforeAsking = true

    var body: some View {
        Group {
            switch access.status {
            case .full: EmptyView()
            case .notSupported: Notice("Backing up photos needs macOS 27 or later.", .warning)
            case .notAsked:
                if beforeAsking {
                    LabeledContent {
                        Button("Allow…") { Task { await access.ask() } }
                    } label: { Notice("macOS has to ask you first whether Glider may read your photos.", .warning) }
                }
            case .denied, .limited:
                LabeledContent {
                    Button("Open System Settings…") { PhotosAccess.openSettings() }
                } label: {
                    Notice("Glider needs access to all photos. Choose “Full Access” for Glider in System Settings under Privacy & Security, Photos.", .warning)
                }
            }
        }
        .onAppear { access.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in access.refresh() }
    }
}
