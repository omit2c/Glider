import Foundation

public struct Writer: Codable, Hashable, Sendable {
    /// Made up once per Mac by the app. A hardware number would end up readable on the share.
    public var macID: String
    /// Shown to the user on another Mac.
    public var macName: String

    public init(macID: String, macName: String) {
        self.macID = macID
        self.macName = macName
    }
}

/// The contents of `.glider/writer.json`: who may change the backup set.
public struct WriterRecord: Codable, Hashable, Sendable {
    public let writer: Writer
    /// New for every claim, so an old store notices when it has lost the set.
    public let session: UUID
    public let since: Date

    /// Stands for a record that is empty or damaged, for example after a crash while writing it.
    public static let unreadable = WriterRecord(
        writer: Writer(macID: "", macName: ""), session: UUID(uuid: UUID_NULL), since: .distantPast)

    init(writer: Writer, session: UUID, since: Date) {
        self.writer = writer
        self.session = session
        self.since = since
    }
}

extension DestinationStore {
    private static let writerFile = try! RelativePath(".glider/writer.json")

    public func currentWriter() throws -> WriterRecord? {
        try root.read(Self.writerFile).map(Self.decode)
    }

    /// Has to succeed before anything can be written.
    ///
    /// Returns the record it replaced. If there is one, an earlier run was interrupted and has to be
    /// recovered. A record of another Mac is only replaced if the user has seen exactly this one and
    /// decided to take over.
    ///
    /// Two processes on the same Mac are not told apart. The app must not run twice.
    @discardableResult
    public func claim(as writer: Writer, takingOver seen: WriterRecord? = nil) throws -> WriterRecord? {
        let record = WriterRecord(writer: writer, session: UUID(), since: .now)
        var replaced: WriterRecord?
        while true {
            do {
                // Exclusive creation works on every server, an exclusive rename may not.
                try root.write(JSONEncoder().encode(record), to: Self.writerFile)
                state.withLock { $0.claim = record }
                return replaced
            } catch POSIXError.EEXIST {}

            guard let held = try currentWriter() else { continue }   // released just now
            guard held.writer.macID == writer.macID || held == seen else {
                throw DestinationError.heldByAnotherMac(held)
            }
            // Of several Macs that try this at once, only one can move the record away.
            let aside = try RelativePath("\(Self.writerFile).\(record.session)")
            do {
                try root.renameToFreeName(Self.writerFile, aside)
            } catch DestinationError.failed(_, errno: ENOENT) { continue }
            let moved = try root.read(aside).map(Self.decode)
            guard moved == held else {
                // Someone else was faster, and this is already the new record.
                do {
                    try root.renameToFreeName(aside, Self.writerFile)
                } catch POSIXError.EEXIST {
                    // A third Mac has the set by now. The second one notices when it confirms its claim.
                    try root.remove(aside)
                }
                throw DestinationError.heldByAnotherMac(moved ?? .unreadable)
            }
            try root.remove(aside)
            replaced = held
        }
    }

    /// Asks the destination whether this store may still write. Costs a request, so it belongs before
    /// each group of steps and not before each file.
    public func confirmClaim() throws {
        let claim = state.withLock { $0.claim }
        let current = try currentWriter()
        guard let claim, current?.session == claim.session else {
            state.withLock { $0.claim = nil }
            throw DestinationError.notTheWriter
        }
    }

    public func releaseClaim() throws {
        try confirmClaim()
        try root.remove(Self.writerFile)
        state.withLock { $0.claim = nil }
    }

    /// Only checks what this store knows, without a request.
    func requireClaim() throws {
        guard state.withLock({ $0.claim }) != nil else { throw DestinationError.notTheWriter }
    }

    private static func decode(_ data: Data) -> WriterRecord {
        (try? JSONDecoder().decode(WriterRecord.self, from: data)) ?? .unreadable
    }
}
