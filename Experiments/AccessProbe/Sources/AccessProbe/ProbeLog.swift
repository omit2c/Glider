import Foundation
import Observation

@MainActor @Observable
final class LogLines {
    struct Line: Identifiable {
        let id: Int
        let text: String
    }

    private(set) var lines: [Line] = []

    func append(_ text: String) {
        lines.append(Line(id: lines.count, text: text))
    }
}

/// Writes each line to the log file and to the window. Safe to call from any thread.
final class ProbeLog: Sendable {
    static let fileURL = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: "Library/Logs/GliderAccessProbe.log")

    let window: LogLines
    private let queue = DispatchQueue(label: "log")
    private let file: FileHandle?

    @MainActor init() {
        window = LogLines()
        let descriptor = open(Self.fileURL.path, O_WRONLY | O_APPEND | O_CREAT, 0o600)
        file = descriptor < 0 ? nil : FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        if file == nil { write("Cannot open the log file, \(describe(errno: errno))") }
    }

    func write(_ text: String) {
        queue.sync {
            let line = "\(Date.now.ISO8601Format(.iso8601(timeZone: .current, includingFractionalSeconds: true))) \(text)"
            try? file?.write(contentsOf: Data((line + "\n").utf8))
            DispatchQueue.main.async { self.window.append(line) }
        }
    }
}

func describe(errno code: Int32) -> String {
    "errno \(code) (\(String(cString: strerror(code))))"
}
