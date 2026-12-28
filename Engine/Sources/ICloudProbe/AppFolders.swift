import Foundation

extension ICloudProbe {
    /// Looks for signals that tell visible iCloud app folders from hidden ones (check 7). Reads only
    /// the metadata of each container and of its `Documents` folder, never what is inside them.
    /// Containers of other apps appear only as counts.
    public static func listAppFolders(mobileDocuments: URL, log: @escaping @Sendable (String) -> Void) async {
        let report = Reporter(log: log)
        let root = mobileDocuments.path
        let names: [String]
        do {
            names = try await Blocking.run("listing the containers", timeout: .seconds(30), threadPolicy: MaterializePolicy.off) {
                try Listing.names(root)
            }
        } catch {
            return report.error(7, "could not list the containers: \(describe(error))")
        }

        var others: [String: Int] = [:]
        var apple = 0, skipped = 0
        var failures: [String: Int] = [:]
        for name in names.sorted() {
            guard !Task.isCancelled else { return report.error(7, "cancelled") }
            let path = root + "/" + name
            do {
                let signals = try await Blocking.run("inspecting a container", timeout: .seconds(10), threadPolicy: MaterializePolicy.off) {
                    try containerSignals(path, name: name)
                }
                guard let signals else {
                    skipped += 1
                    continue
                }
                if name.hasPrefix("com~apple~") {
                    apple += 1
                    report.info(7, "\(name): \(signals)")
                } else {
                    others[signals, default: 0] += 1
                }
            } catch {
                failures[describe(error), default: 0] += 1
            }
        }
        for (signals, count) in others.sorted(by: { ($1.value, $0.key) < ($0.value, $1.key) }) {
            report.info(7, "\(count) containers of other apps: \(signals)")
        }
        for (failure, count) in failures.sorted(by: { $0.key < $1.key }) {
            report.error(7, "\(count) containers could not be inspected: \(failure)")
        }
        report.result(7, "containers: Apple \(apple), other apps \(others.values.reduce(0, +)) in \(others.count) groups with equal signals, entries that are not folders \(skipped)")
    }

    /// Nil if the entry is not a folder. The text must stay free of names, because it is logged.
    private static func containerSignals(_ path: String, name: String) throws -> String? {
        guard try lstatFile(path).st_mode & S_IFMT == S_IFDIR else { return nil }
        let documents: String
        do {
            documents = try folderSignals(path + "/Documents", name: "Documents")
        } catch ProbeError.posix(_, ENOENT) {
            documents = "missing"
        } catch {
            documents = describe(error)
        }
        return "container {\(try folderSignals(path, name: name))} Documents {\(documents)}"
    }

    private static func folderSignals(_ path: String, name: String) throws -> String {
        let info = try lstatFile(path)
        var signals = ["flags=0x" + String(info.st_flags, radix: 16), "mode=" + String(info.st_mode, radix: 8)]
        do {
            let names = try listXattrs(path)
            let known = names.filter { $0.hasPrefix("com.apple.") }
            signals.append("xattrs=[\(known.joined(separator: ", "))] otherXattrs=\(names.count - known.count)")
        } catch {
            signals.append(describe(error))
        }
        // One request per key, so that one refused key does not hide the others.
        let keys: [(URLResourceKey, String)] = [
            (.isHiddenKey, "isHidden"), (.isPackageKey, "isPackage"), (.hasHiddenExtensionKey, "hiddenExtension"),
            (.isUbiquitousItemKey, "isUbiquitous"), (.ubiquitousItemIsExcludedFromSyncKey, "excludedFromSync"),
            (.ubiquitousItemDownloadingStatusKey, "downloadingStatus"),
        ]
        for (key, label) in keys {
            signals.append("\(label)=" + value(path, key) { CloudFacts.text($0) })
        }
        for (key, label) in [
            (URLResourceKey.ubiquitousItemContainerDisplayNameKey, "containerDisplayName"),
            (.localizedNameKey, "localizedName"), (.localizedTypeDescriptionKey, "localizedType"),
        ] {
            signals.append("\(label)=" + value(path, key) { value in
                guard let text = value as? String, !text.isEmpty else { return "empty" }
                return text == name ? "same as folder name" : "differs from folder name"
            })
        }
        return signals.joined(separator: " ")
    }

    private static func value(_ path: String, _ key: URLResourceKey, _ text: (Any) -> String) -> String {
        do {
            let values = try URL(fileURLWithPath: path).resourceValues(forKeys: [key]).allValues
            return values[key].map(text) ?? "nil"
        } catch {
            return describe(error)
        }
    }
}
