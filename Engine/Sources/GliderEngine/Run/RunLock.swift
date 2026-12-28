import Foundation
import Synchronization

/// Keeps two processes on this Mac from working with one backup set. The system releases the lock when
/// the process ends, however that happens.
final class RunLock: Sendable {
    private let file: Mutex<Int32>

    /// Any number of shared locks can be held at once, but none next to one that is not shared.
    init(_ url: URL, isShared: Bool = false) throws {
        let file = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        guard flock(file, (isShared ? LOCK_SH : LOCK_EX) | LOCK_NB) == 0 else {
            close(file)
            throw RunFailure.alreadyRunning
        }
        self.file = Mutex(file)
    }

    func release() {
        file.withLock { file in
            if file >= 0 { close(file) }
            file = -1
        }
    }

    deinit { release() }
}
