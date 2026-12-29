import SwiftUI

@main
struct PhotosProbeApp: App {
    @State private var log = ProbeLog()
    @State private var isBusy = false

    var body: some Scene {
        Window("Glider Photos Probe", id: "main") {
            VStack(alignment: .leading, spacing: 12) {
                Text("Reads your photo library and changes nothing in it. The log contains only counts, sizes and times.")
                HStack {
                    Button("1. Count Library") { run { await $0.countLibrary() } }
                    Button("2. Test Downloads (up to 500 MB)") { run { await $0.testDownloads() } }
                    Button("3. Look Again") { run { await $0.lookAgain() } }
                    if isBusy { ProgressView().controlSize(.small) }
                }
                .disabled(isBusy)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(log.window.lines) { Text($0.text).font(.caption.monospaced()).textSelection(.enabled) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .defaultScrollAnchor(.bottom)
            }
            .padding()
            .frame(minWidth: 760, minHeight: 420)
        }
    }

    private func run(_ check: @escaping @Sendable (Checks) async -> Void) {
        isBusy = true
        Task {
            let checks = Checks(log: log)
            await Task.detached { await check(checks) }.value
            isBusy = false
        }
    }
}
