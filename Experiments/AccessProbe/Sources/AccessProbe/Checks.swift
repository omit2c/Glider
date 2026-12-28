import AppKit
import CoreLocation
import CoreWLAN
import GliderEngine
import ICloudProbe
import NetFS

typealias Log = @Sendable (String) -> Void

private let home = FileManager.default.homeDirectoryForCurrentUser
private let mobileDocuments = home.appending(path: "Library/Mobile Documents", directoryHint: .isDirectory)
private let iCloudDrive = mobileDocuments.appending(path: "com~apple~CloudDocs", directoryHint: .isDirectory)

/// The checks behind the buttons. None of them runs unless its button is clicked.
/// They block, so they must not run on the main actor. They never log file names.
enum Checks {
    static func iCloudDriveRoot(log: Log) {
        logEntryCount(of: iCloudDrive.path, label: "iCloud Drive root", log: log)
    }

    static func iCloudAppFolders(log: @escaping Log) async {
        await ICloudProbe.listAppFolders(mobileDocuments: mobileDocuments, log: log)
    }

    static func homeFolder(_ name: String, log: Log) {
        logEntryCount(of: home.appending(path: name).path, label: name, log: log)
    }

    static func typedFolder(_ path: String, log: Log) {
        guard path.hasPrefix("/") else { return log("Enter an absolute folder path first.") }
        var info = statfs()
        if statfs(path, &info) == 0 {
            let type = withUnsafeBytes(of: info.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            log("<folder> is on a volume of type \(type)")
        } else {
            log("<folder>: statfs failed, \(describe(errno: errno))")
        }
        logEntryCount(of: path, label: "<folder>", log: log)
    }

    static func mountSMB(_ text: String, log: @escaping Log) async {
        guard let url = URL(string: text), url.scheme?.lowercased() == "smb", url.host() != nil else {
            return log("Enter a URL that starts with smb:// first.")
        }
        guard url.password() == nil else {
            return log("Remove the password from the URL. This check uses the login saved in the keychain.")
        }
        log("Mounting <share> with the keychain login, no login window allowed")
        let (results, continuation) = AsyncStream.makeStream(of: (status: Int32, mountPoints: [String]).self)
        let openOptions = NSMutableDictionary(dictionary: [kNAUIOptionKey: kNAUIOptionNoUI])
        var request: AsyncRequestID?
        let started = NetFSMountURLAsync(
            url as CFURL, nil, nil, nil, openOptions, nil, &request, .global()
        ) { status, _, mountPoints in
            continuation.yield((status, mountPoints as? [String] ?? []))
        }
        if started != 0 { continuation.yield((started, [])) }
        // Only the first result counts, should NetFS report a failed start in both ways.
        for await result in results {
            logMount(status: result.status, mountPoints: result.mountPoints, log: log)
            break
        }
    }

    private static func logMount(status: Int32, mountPoints: [String], log: Log) {
        switch status {
        case 0: log("<share>: mounted, status 0")
        case EEXIST: log("<share>: was already mounted, status \(describe(errno: status))")
        case 1...: log("<share>: mount failed, status \(describe(errno: status))")
        default: log("<share>: mount failed, OSStatus \(status)")
        }
        for mountPoint in mountPoints { log("Mount point: \(mountPoint)") }
    }

    static func wifiName(log: Log) async {
        logWiFiName("Before the location request", log: log)
        log("Location services switched on for this Mac: \(CLLocationManager.locationServicesEnabled())")
        let status = await LocationPermission().request()
        log("Location permission: \(name(of: status))")
        logWiFiName("After the location request", log: log)
    }

    private static func logWiFiName(_ moment: String, log: Log) {
        guard let interface = CWWiFiClient.shared().interface() else { return log("\(moment): no Wi-Fi interface") }
        let returned = interface.ssid() != nil ? "a name was returned" : "no name was returned"
        log("\(moment): \(returned) (Wi-Fi on: \(interface.powerOn()), network service active: \(interface.serviceActive()))")
    }

    private static func name(of status: CLAuthorizationStatus) -> String {
        switch status {
        case .notDetermined: "not determined (no answer within \(LocationPermission.timeoutSeconds) s)"
        case .restricted: "restricted"
        case .denied: "denied"
        case .authorizedAlways: "granted"
        default: "other (\(status.rawValue))"
        }
    }

    // MARK: Folder picker

    private static let bookmarkKey = "pickedFolderBookmark"
    private static let bookmarkOriginKey = "pickedFolderBookmarkOrigin"
    private static let thisLaunch = UUID().uuidString

    @MainActor static func pickFolder() async -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Choose"
        return await panel.begin() == .OK ? panel.url : nil
    }

    static func pickedFolder(log: Log) async {
        guard let url = await pickFolder() else { return log("No folder was picked.") }
        logEntryCount(of: url.path, label: "Picked folder", log: log)
        do {
            // A plain bookmark. Security-scoped bookmarks are only for sandboxed apps.
            let bookmark = try url.bookmarkData()
            UserDefaults.standard.set(bookmark, forKey: bookmarkKey)
            UserDefaults.standard.set(thisLaunch, forKey: bookmarkOriginKey)
            log("Bookmark saved (\(bookmark.count) bytes). Quit, reopen and click \"Open saved bookmark\".")
        } catch {
            log("Creating the bookmark failed, \(code(of: error))")
        }
    }

    static func savedBookmark(log: Log) {
        guard let bookmark = UserDefaults.standard.data(forKey: bookmarkKey) else {
            return log("No bookmark saved yet. Pick a folder first.")
        }
        let sameLaunch = UserDefaults.standard.string(forKey: bookmarkOriginKey) == thisLaunch
        log("Bookmark was saved by \(sameLaunch ? "this launch, relaunch for a useful result" : "an earlier launch")")
        do {
            var isStale = false
            let url = try URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                              bookmarkDataIsStale: &isStale)
            log("Bookmark resolved, stale: \(isStale)")
            logEntryCount(of: url.path, label: "Bookmarked folder", log: log)
        } catch {
            log("Resolving the bookmark failed, \(code(of: error))")
        }
    }

    // MARK: Full Disk Access

    /// Opens the Time Machine settings file and closes it again without reading a byte. Every
    /// account may read it by file mode, so a refusal comes from the missing Full Disk Access.
    static func fullDiskAccess(log: Log) {
        let descriptor = open("/Library/Preferences/com.apple.TimeMachine.plist", O_RDONLY | O_CLOEXEC)
        let code = errno
        if descriptor >= 0 {
            close(descriptor)
            log("Full Disk Access: looks granted, the indicator file could be opened")
        } else if code == EPERM || code == EACCES {
            log("Full Disk Access: looks not granted, \(describe(errno: code))")
        } else {
            log("Full Disk Access: unknown, \(describe(errno: code))")
        }
    }

    // MARK: iCloud probe

    static func iCloudProbe(log: @escaping Log) async {
        guard let folder = testFolder(log: log) else { return }
        do {
            try await ICloudProbe.run(in: TestFolder(folder), log: log)
        } catch {
            log("iCloud probe stopped with an error, \(code(of: error)): \(error)")
        }
    }

    static func iCloudBackup(log: @escaping Log) async {
        guard let folder = testFolder(log: log) else { return }
        do {
            _ = try await ICloudCheck.run(in: TestFolder(folder), log: log)
        } catch {
            log("iCloud backup check did not start, \(code(of: error))")
        }
    }

    private static func testFolder(log: Log) -> URL? {
        let folder = iCloudDrive.appending(path: TestFolder.requiredName, directoryHint: .isDirectory)
        if mkdir(folder.path, 0o755) == 0 {
            log("Created \"\(TestFolder.requiredName)\" in iCloud Drive")
        } else if errno == EEXIST {
            log("\"\(TestFolder.requiredName)\" already exists in iCloud Drive")
        } else {
            log("Creating \"\(TestFolder.requiredName)\" failed, \(describe(errno: errno))")
            return nil
        }
        return folder
    }

    // MARK: Helpers

    private static func logEntryCount(of path: String, label: String, log: Log) {
        guard let directory = opendir(path) else {
            return log("\(label): opening failed, \(describe(errno: errno))")
        }
        defer { closedir(directory) }
        var count = 0
        while true {
            errno = 0
            guard let entry = readdir(directory) else { break }
            let isDotEntry = withUnsafeBytes(of: entry.pointee.d_name) {
                $0[0] == UInt8(ascii: ".") && ($0[1] == 0 || ($0[1] == UInt8(ascii: ".") && $0[2] == 0))
            }
            if !isDotEntry { count += 1 }
        }
        let code = errno
        log(code == 0 ? "\(label): \(count) entries, hidden ones included"
            : "\(label): listing failed after \(count) entries, \(describe(errno: code))")
    }

    /// Domain and code only, because error messages can contain file names.
    private static func code(of error: any Error) -> String {
        let error = error as NSError
        return "\(error.domain) \(error.code)"
    }
}

/// Asks for location access once and waits for the answer.
@MainActor
private final class LocationPermission: NSObject, CLLocationManagerDelegate {
    nonisolated static let timeoutSeconds = 120

    private let manager = CLLocationManager()
    private var continuation: CheckedContinuation<Void, Never>?

    func request() async -> CLAuthorizationStatus {
        guard manager.authorizationStatus == .notDetermined else { return manager.authorizationStatus }
        let timeout = Task {
            try await Task.sleep(for: .seconds(Self.timeoutSeconds))
            finish()
        }
        await withCheckedContinuation {
            continuation = $0
            manager.delegate = self
            manager.requestWhenInUseAuthorization()
        }
        timeout.cancel()
        return manager.authorizationStatus
    }

    private func finish() {
        continuation?.resume()
        continuation = nil
    }

    nonisolated func locationManagerDidChangeAuthorization(_: CLLocationManager) {
        // Core Location calls back on the thread that created the manager, here the main thread.
        MainActor.assumeIsolated {
            if manager.authorizationStatus != .notDetermined { finish() }
        }
    }
}
