import Foundation
import GliderEngine

/// Finds destinations and brings back those that are on a server.
public protocol DestinationAccess: Sendable {
    /// Looks without connecting anything.
    func isThere(_ preset: Preset) async -> Bool
    /// Returns another reference if the folder came back in a new place. Fails if the destination is not there
    /// in the end.
    func connect(_ preset: Preset, asksForLogin: Bool) async throws -> FolderReference?
    /// Empty if the destination is not there. The folder that is left of a mount would tell about this Mac.
    func space(_ preset: Preset) async -> VolumeSpace?
}

struct Destinations: DestinationAccess {
    var connector: any ShareConnecting = NetFSConnector()

    func isThere(_ preset: Preset) async -> Bool { await isThere(preset.destination, preset.destinationVolume) }

    private func isThere(_ folder: FolderReference, _ volume: VolumeIdentity?) async -> Bool {
        (try? await Blocking.run {
            let found = try VolumeIdentity(of: folder.locate())
            return volume == nil || volume == found
        }) ?? false
    }

    func connect(_ preset: Preset, asksForLogin: Bool) async throws -> FolderReference? {
        if await isThere(preset) { return nil }
        guard let share = preset.destinationShare else { throw DestinationError.missingDestination }
        let mountPoint = try await connector.connect(share, asksForLogin: asksForLogin)
        if await isThere(preset) { return nil }
        let moved = try await Blocking.run { preset.destination.moved(to: mountPoint) }
        // Whether it is the right backup is checked before anything is written, as always.
        guard let moved, await isThere(moved, preset.destinationVolume) else { throw DestinationError.missingDestination }
        return moved
    }

    func space(_ preset: Preset) async -> VolumeSpace? {
        guard await isThere(preset) else { return nil }
        return try? await Blocking.run {
            var info = statfs()
            guard statfs(preset.destination.locate().path, &info) == 0 else { throw DestinationError.missingDestination }
            return VolumeSpace(free: Int64(info.f_bavail) * Int64(info.f_bsize), total: Int64(info.f_blocks) * Int64(info.f_bsize))
        }
    }
}
