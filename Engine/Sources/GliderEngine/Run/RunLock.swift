import Foundation

/// Keeps two processes on this Mac from working with one backup set. The system releases the lock when
/// the process ends, however that happens.
final class RunLock: Sendable {
    private let file: Int32

    init(_ url: URL) throws {
        file = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        guard flock(file, LOCK_EX | LOCK_NB) == 0 else {
            close(file)
            throw RunFailure.alreadyRunning
        }
    }

    deinit { close(file) }
}
