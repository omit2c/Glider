import Foundation
import Synchronization


/// Moments at which tests interfere, and at which the test build can end the process.
package enum RunPoint: Hashable, Sendable {
    /// The catalog knows the paths of new photos, and nothing has been copied yet.
    case photosNamed
    /// Before each block of a source file.
    case reading(RelativePath)
    /// Complete in the staging area.
    case staged(RelativePath)
    /// A batch is about to be written to the journal.
    case journaling(Int)
    /// The journal names the steps of a batch, and none of them has begun.
    case journaled(Int)
    /// A copy that was in the way of another item, or that is gone at the source, has left `Current`.
    case cleared(RelativePath)
    /// The previous version is in `Versions`, and the new one not in `Current` yet.
    case archived(RelativePath)
    /// In `Current`, but not in the catalog yet.
    case published(RelativePath)
    /// Every step of a batch is done, but the journal does not say so yet.
    case moved(Int)
    /// The journal says so, but the catalog does not know yet.
    case settled(Int)
    case recorded(Int)
    /// Again and again while a file is on its way from iCloud.
    case downloading(RelativePath)
    /// In the catalog, and right before macOS is asked to release the local copy.
    case releasing(RelativePath)
    /// In the folder of its album, but the catalog does not know yet.
    case albumCopied(RelativePath)
    /// The catalog has finished the run, and its journal is still there.
    case finished
    /// Before each block of the catalog that goes to the destination.
    case uploadingCatalog
    /// A new copy of the catalog is complete, but the pointer still names the earlier one.
    case catalogUploaded
    /// The pointer names the new copy, and older copies and journals are still there.
    case catalogSwitched
    /// The catalog does not offer the versions of a cleanup any more, and all of their copies are still there.
    case removalPlanned
    case removed(RelativePath)
    /// Every copy of a cleanup is gone, but the catalog does not know yet.
    case removalDone
    /// Before an interrupted step is looked at.
    case recovering(RelativePath)
    /// A batch of an interrupted run is sorted out, but the catalog does not know yet.
    case recovered(Int)

    /// Without the details, for the command line.
    package var name: String { String(String(describing: self).prefix { $0 != "(" }) }
}

/// Lets a run stand still without losing files that are half copied.
final class PauseGate: Sendable {
    private let state = Mutex(false)

    var isPaused: Bool {
        get { state.withLock { $0 } }
        set { state.withLock { $0 = newValue } }
    }

    /// Keeps a pool thread waiting. The checkpoints show that it is still alive and end it on a stop.
    func checkpoint(_ job: IOJob) throws {
        try job.checkpoint()
        while isPaused {
            usleep(50_000)
            try job.checkpoint()
        }
    }

    func wait() async throws {
        while isPaused { try await Task.sleep(for: .milliseconds(50)) }
    }
}
