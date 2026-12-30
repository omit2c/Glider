#if APP_STORE
import GliderState
import SwiftUI

/// Takes the place of `Updates` in the copy from the App Store, which the App Store itself keeps up to date. There is
/// never an update to show.
@MainActor @Observable final class Updates {
    let available: String? = nil
    let isWaiting = false
    let isSupported = false

    init(_ app: AppModel, _ navigation: Navigation) {}

    func start() {}
    func check() {}
}

struct UpdateButton: View {
    var body: some View { EmptyView() }
}
#endif
