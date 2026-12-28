import Foundation
import GliderEngine
import ICloudProbe
import SMBProbe

@main struct GliderDev {
    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.first == "run" {
            do { exit(try await RunCommand.run(Array(arguments.dropFirst()))) } catch { fail("glider-dev: \(error)") }
        }
        if let command = arguments.first, SetCommands.names.contains(command) {
            do { exit(try await SetCommands.run(command, Array(arguments.dropFirst()))) } catch { fail("glider-dev: \(error)") }
        }
        guard arguments.count >= 2 else { fail(usage) }
        let log: @Sendable (String) -> Void = { line in
            print(line)
            fflush(stdout)
        }
        do {
            let folder = try TestFolder(URL(fileURLWithPath: arguments[1], isDirectory: true))
            switch arguments[0] {
            case "icloud-probe": try await ICloudProbe.run(in: folder, log: log)
            case "smb-probe": try await SMBProbe.run(in: folder, arguments: Array(arguments.dropFirst(2)), log: log)
            default: fail(usage)
            }
        } catch {
            fail("glider-dev: \(error)")
        }
    }

    static let usage = """
        usage: glider-dev icloud-probe <path to "Glider Test">
               glider-dev smb-probe <path to "Glider Test"> [options]

        """ + RunCommand.usage + "\n" + SetCommands.usage

    static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        exit(1)
    }
}
