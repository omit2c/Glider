import Foundation
import GliderEngine

public enum SMBProbe {
    /// Runs every check inside `folder` and reports each result as one line of text.
    public static func run(in folder: TestFolder, arguments: [String], log: @escaping @Sendable (String) -> Void) async throws {
        log("not implemented")
    }
}
