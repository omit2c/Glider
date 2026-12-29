import Foundation

/// What to restore.
public enum RestoreSelection: Hashable, Sendable {
    /// Everything a finished run contains.
    case state(Catalog.Run.ID)
    /// One of the backed-up folders, as a finished run contains it.
    case source(Catalog.Source.ID, run: Catalog.Run.ID)
    /// A file or a folder with everything in it, as a finished run contains it.
    case item(RelativePath, source: Catalog.Source.ID, run: Catalog.Run.ID)
    /// One version from the history of a path or from a search. A folder is restored as it was before it was
    /// deleted.
    case version(Catalog.Entry.ID)
    /// One version of a file from the Photos library, with all other files of the same photo as they were in that run.
    /// Without a run, as they were when this version was last there.
    case photo(Catalog.Entry.ID, run: Catalog.Run.ID?)
}

/// Where to put it.
public enum RestoreTarget: Hashable, Sendable {
    /// Usually a new one, which is created. A file or folder keeps its name in it, and a complete state gets
    /// one folder for each source.
    case folder(URL)
    /// Back to where it came from: the folders of the sources, by their names at the destination. They have
    /// to exist, because a missing one may just not be mounted.
    case original([String: URL])

    public static func original(of preset: Preset) -> RestoreTarget {
        // Photos have none, because Glider never writes into the library.
        .original(Dictionary(preset.sources.compactMap { source in source.folder.map { (source.folderName, $0.locate()) } }) { first, _ in first })
    }
}

public enum RestoreError: Error, Hashable {
    /// Nothing is recorded at this path in this run.
    case nothingToRestore
    /// The target has no folder for this source.
    case missingFolder(source: String)
    /// Restored files would end up between the copies.
    case targetInsideBackupSet
}

/// What a restore would do. Nothing has been changed yet.
public struct RestorePlan: Sendable {
    /// Something else is where an item would go.
    public struct Conflict: Hashable, Sendable, Identifiable {
        public struct ID: Hashable, Sendable {
            let root: Int
            let path: RelativePath
        }

        public let id: ID
        public let url: URL
        /// Empty for sockets, pipes and devices.
        public let existingKind: FileKind?
        public let existingSize: Int64
        public let existingModified: Date
        /// The backed up version. Empty for a folder that is only needed for what is in it.
        public let backup: Catalog.Entry?
        /// Everything in a file package counts as one item.
        public let isPackage: Bool
        /// Size and time are the same. The contents are compared before anything happens, and equal ones
        /// are left as they are.
        public let looksIdentical: Bool
        /// False if a folder would have to go, with files the backup may not know.
        public let canBeReplaced: Bool

        /// To notice if it changes between the decision and the replacement.
        let existing: FileFacts
    }

    /// An older version that is shown because a run could not back up the current one.
    public struct Substitute: Hashable, Sendable {
        public let omission: Catalog.Omission
        public let version: Catalog.Entry
        /// When the file had these contents.
        public var date: Date { version.version.modified }
    }

    public internal(set) var total = ChangePlan.Total()
    public internal(set) var conflicts: [Conflict] = []
    public internal(set) var substitutes: [Substitute] = []
    /// Left out by the run, and there is no older version.
    public internal(set) var omitted: [Catalog.Omission] = []
    /// Recorded, but their contents are not kept any more.
    public internal(set) var gone: [Catalog.Entry] = []
    /// Another Mac has continued the backup set. Importing the catalog again would show everything.
    public internal(set) var isCatalogOutdated = false

    let roots: [Root]
    /// Folders in an order in which they can be created.
    var folders: [Unit] = []
    /// Files, links and packages.
    var items: [Unit] = []

    struct Root: Hashable, Sendable {
        let url: URL
        let mayBeCreated: Bool
    }

    /// Something that is restored as a whole or not at all.
    struct Unit: Sendable {
        let id: Conflict.ID
        /// What a package contains, or the one file, link or folder. Empty for a folder the catalog does not
        /// describe.
        var entries: [Catalog.Entry]
        var isPackage = false
        /// Removed from the front of a path in the backup to get the path below the root.
        let strip: Int

        var path: RelativePath { id.path }
    }
}

/// What to do with an item whose place is taken.
public enum ConflictChoice: Hashable, Sendable {
    /// Leave what is there.
    case skip
    /// Restore it under another name, such as `Quote (restored).pdf`.
    case keepBoth
    /// Replace what is there, but only if it has not changed since the plan was made. Has no effect where
    /// `canBeReplaced` is false.
    case replace
}

public struct RestoreChoices: Hashable, Sendable {
    /// For every conflict without a choice of its own.
    public var others: ConflictChoice
    public var items: [RestorePlan.Conflict.ID: ConflictChoice]

    public init(others: ConflictChoice = .skip, items: [RestorePlan.Conflict.ID: ConflictChoice] = [:]) {
        self.others = others
        self.items = items
    }
}

public struct RestoreReport: Sendable {
    public struct Problem: Hashable, Sendable {
        /// Starts with the name of the source, as in `Current`.
        public let path: RelativePath
        public let reason: RestoreProblem
    }
    public struct Renamed: Hashable, Sendable {
        public let path: RelativePath
        public let url: URL
    }

    public internal(set) var restored = ChangePlan.Total()
    /// Was there already with the same contents.
    public internal(set) var identical = 0
    /// Left alone because of a conflict, by path below the target.
    public internal(set) var skipped: [URL] = []
    public internal(set) var renamed: [Renamed] = []
    /// Replaced packages that contained files the backup does not have. They were kept under a new name.
    public internal(set) var keptPackages: [URL] = []
    /// Not restored. Sorted by path.
    public internal(set) var problems: [Problem] = []
    /// Restored files with extended attributes that the copy does not have any more or the target refused.
    public internal(set) var attributeLosses: [RelativePath] = []
    public internal(set) var wasCanceled = false
    /// Why the restore ended early. Everything it had finished until then is complete.
    public internal(set) var failure: (any Error)?
}

/// Why one item was not restored.
public enum RestoreProblem: Error, Hashable, Codable {
    /// The version was removed from the backup on purpose.
    case removedFromBackup
    /// The copy is not where the catalog says.
    case missing
    /// The contents differ from what was backed up.
    case damaged
    case unreadable(errno: Int32)
    /// Some of the package is missing, so it does not replace the one that is there.
    case incompletePackage
    /// Something has taken the place since the plan was made.
    case placeTaken
    /// What should be replaced has changed since the plan was made.
    case changedMeanwhile
    /// A link on the way to the item would lead somewhere else.
    case linkInPath
    /// A folder is in the way, and it may contain files the backup does not know.
    case folderInTheWay
    /// The folder above was not restored.
    case missingFolder
    case notWritten(errno: Int32)
}

extension Catalog.Version {
    /// When the original was last changed.
    public var modified: Date { Date(timeIntervalSince1970: Double(modifiedNanoseconds) / 1_000_000_000) }
}
