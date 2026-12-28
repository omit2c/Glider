import Foundation
import GliderEngine

public enum ICloudProbe {
    /// Runs every check inside `folder` and reports each result as one line of text.
    public static func run(in folder: TestFolder, log: @escaping @Sendable (String) -> Void) async throws {
        log("not implemented")
    }
}
