import Foundation
import Synchronization

/// The copy from the App Store runs in the App Sandbox. It can only open what the user has chosen in the folder
/// picker, and needs a security-scoped bookmark to open it again later. Other copies need none of this. See
/// `docs/decisions/0007-app-store.md`.
public enum Sandbox {
    public static let isActive = ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil

    /// The real home folder. In the sandbox, `URL.homeDirectory` is the container of the app.
    public static let home: URL = {
        guard isActive, let user = getpwuid(getuid()), let path = user.pointee.pw_dir else { return .homeDirectory }
        return URL(filePath: String(cString: path), directoryHint: .isDirectory)
    }()

    static let creation: URL.BookmarkCreationOptions = isActive ? .withSecurityScope : []
    static let resolution: URL.BookmarkResolutionOptions = isActive ? [.withSecurityScope, .withoutUI, .withoutMounting] : [.withoutUI, .withoutMounting]

    private static let opened = Mutex<[String: URL]>([:])

    /// Makes a resolved bookmark usable until Glider quits. Can block.
    ///
    /// Paths are opened again and again in a run, by many threads, so nobody could say when a folder is no longer
    /// needed. There are only as many entries as folders in presets. A volume that comes back may need new access.
    static func open(_ folder: URL) {
        guard isActive else { return }
        let path = folder.path
        if opened.withLock({ $0[path] }) != nil {
            let descriptor = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            if descriptor >= 0 {
                close(descriptor)
                return
            }
        }
        guard folder.startAccessingSecurityScopedResource() else { return }
        opened.withLock { $0.updateValue(folder, forKey: path) }?.stopAccessingSecurityScopedResource()
    }
}
