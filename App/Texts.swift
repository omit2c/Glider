import Foundation
import GliderEngine
import GliderState

/// Everything the engine can say, in words for the user.
enum Texts {
    static func bytes(_ count: Int64) -> String { count.formatted(.byteCount(style: .file)) }

    static func date(_ date: Date) -> String { date.formatted(.dateTime.day().month().year().hour().minute()) }

    static func recent(_ date: Date, inSentence: Bool = false) -> String {
        let format = DateFormatter()
        if inSentence { format.formattingContext = .middleOfSentence }
        format.dateStyle = .medium
        format.timeStyle = .short
        format.doesRelativeDateFormatting = true
        return format.string(from: date)
    }

    static func files(_ count: Int) -> String { String(localized: "\(count) files") }

    static func total(_ total: ChangePlan.Total) -> String {
        if total.files == 0 { return total.folders > 0 ? String(localized: "\(total.folders) folders") : files(0) }
        return String(localized: "\(total.files) files, \(bytes(total.bytes))")
    }

    static func duration(_ duration: Duration) -> String {
        duration.formatted(.units(allowed: [.days, .hours, .minutes, .seconds], width: .wide, maximumUnitCount: 2, fractionalPart: .hide(rounded: .up)))
    }

    static func name(_ path: RelativePath) -> String { "\(path)".split(separator: "/").last.map(String.init) ?? "\(path)" }

    /// Where something is, the way people write it down.
    static func place(_ path: String) -> String { (path as NSString).abbreviatingWithTildeInPath }

    // MARK: Presets

    @MainActor static func summary(of model: PresetModel) -> String {
        if let job = model.job { return job.isStopping ? String(localized: "Stopping…") : phase(job) }
        switch model.status {
        case .working: return ""
        case .queued: return String(localized: "Waiting for another backup")
        case .neverRun: return String(localized: "Never backed up")
        case .complete: return model.attempt.map { String(localized: "Backed up \(recent($0.date, inSentence: true))") } ?? ""
        case .needsAttention:
            return model.holds.isEmpty
                ? String(localized: "\(model.openOmissions.count) files are missing") : String(localized: "Waiting for your decision")
        case .failed: return String(localized: "The last backup failed")
        case .stopped: return String(localized: "The last backup was stopped")
        }
    }

    static func strategy(_ strategy: Strategy) -> String {
        switch strategy {
        case .mirror: String(localized: "Mirror")
        case .incremental: String(localized: "Incremental")
        case .versioned: String(localized: "Versioned")
        }
    }

    static func explanation(_ strategy: Strategy) -> String {
        switch strategy {
        case .mirror: String(localized: "The backup looks like your folders. Deleted files move to a separate folder. Changed files are replaced.")
        case .incremental: String(localized: "Changed files are replaced. Files you delete stay in the backup.")
        case .versioned: String(localized: "Keeps the previous version of every changed or deleted file. You can go back to any earlier backup.")
        }
    }

    static func cloudMode(_ mode: CloudMode) -> String {
        switch mode {
        case .saveSpace: String(localized: "Save space")
        case .keepLocal: String(localized: "Keep downloaded files")
        case .localOnly: String(localized: "Local files only")
        }
    }

    static func explanation(_ mode: CloudMode) -> String {
        switch mode {
        case .saveSpace: String(localized: "Downloads files that are only in iCloud, backs them up and removes the download again.")
        case .keepLocal: String(localized: "Downloads files that are only in iCloud and leaves them on this Mac.")
        case .localOnly: String(localized: "Downloads nothing. Files that are only in iCloud are left out and listed.")
        }
    }

    static func issue(_ issue: PresetDraft.Issue) -> String {
        switch issue {
        case .noName: String(localized: "Enter a name.")
        case .noSources: String(localized: "Add at least one folder to back up.")
        case .noDestination: String(localized: "Choose a destination.")
        case .overlap(let outer, let inner) where outer == inner: String(localized: "“\(outer)” is in the list twice.")
        case .overlap(let outer, let inner): String(localized: "“\(inner)” is already part of “\(outer)”.")
        case .destinationInSource(let name): String(localized: "The backup must not be inside “\(name)”, or it would back up itself.")
        case .other(let problem): self.problem(problem)
        }
    }

    static func problem(_ problem: Preset.Problem) -> String {
        switch problem {
        case .unsafeFolderName: String(localized: "A folder has a name that cannot be used at the destination.")
        case .unsafeSubfolder: String(localized: "The folder for this backup has a name that cannot be used.")
        case .sameFolderName: String(localized: "Two folders have the same name at the destination.")
        case .overlap: String(localized: "Two folders contain the same files.")
        case .invalidRetention: String(localized: "Earlier versions have to be kept for at least one day.")
        case .invalidConcurrency: String(localized: "At least one file has to be copied at a time.")
        case .invalidDownloadLimit: String(localized: "The limits for downloads are not valid.")
        case .invalidAutomation: String(localized: "The schedule is not valid.")
        }
    }

    // MARK: Automation

    static func waiting(_ waiting: Autopilot.Waiting) -> String {
        switch waiting {
        case .mainsPower: String(localized: "Waiting for mains power")
        case .network: String(localized: "Waiting for an allowed network")
        case .wifiPermission: String(localized: "Glider may not see the name of the Wi-Fi network")
        case .destination: String(localized: "Waiting for the destination")
        case .login: String(localized: "The server asks for a login")
        case .space(let free, let needed): String(localized: "Waiting for space at the destination, \(bytes(free)) of \(bytes(needed)) are free")
        }
    }

    /// As a sentence, for a condition that the user may skip.
    static func condition(_ waiting: Autopilot.Waiting) -> String {
        switch waiting {
        case .mainsPower: String(localized: "This preset waits for mains power, and the Mac runs on its battery.")
        case .network: String(localized: "This preset waits for one of its networks, and the Mac is not in any of them.")
        case .wifiPermission: String(localized: "This preset waits for one of its networks, and macOS does not tell Glider which one this is.")
        case .destination, .login, .space: self.waiting(waiting) + "."
        }
    }

    @MainActor static func notice(_ notice: Autopilot.Notice, about model: PresetModel) -> String {
        switch notice {
        case .failed: model.failure.map(error) ?? String(localized: "The last backup failed")
        case .decision: String(localized: "Many files changed or are gone. Glider needs your decision before it changes the backup.")
        case .filesMissing: String(localized: "\(model.openOmissions.count) files are missing in the last backup")
        case .login: String(localized: "The server asks for a login. Open Glider to enter it.")
        case .overdue: String(localized: "There has been no backup for more than 10 days, because the destination was not there.")
        }
    }

    // MARK: Jobs

    @MainActor static func phase(_ job: Job) -> String {
        switch job.bottleneck {
        case .paused: return String(localized: "Paused")
        case .destination: return String(localized: "Waiting for the destination")
        case .iCloud: return String(localized: "Waiting for iCloud")
        case nil: break
        }
        switch (job.progress.phase, job.kind) {
        case (.preparing, .catalogImport): return String(localized: "Reading the catalog at the destination")
        case (.preparing, _): return String(localized: "Preparing")
        case (.recovering, _): return String(localized: "Finishing what was interrupted")
        case (.scanning, _): return String(localized: "Looking for changes")
        case (.copying, .restore): return String(localized: "Restoring")
        case (.copying, _): return String(localized: "Copying")
        case (.waitingForDestination, _): return String(localized: "Waiting for the destination")
        case (.finishing, _): return String(localized: "Finishing")
        case (.removing, _): return String(localized: "Removing old copies")
        case (.checking, _): return String(localized: "Checking the backup")
        }
    }

    // MARK: Omissions

    /// Understands `RunReport.Reason.code`, which the catalog stores.
    static func omission(_ code: String) -> String {
        let parts = code.split(separator: ":", maxSplits: 1).map(String.init), detail = parts.count > 1 ? parts[1] : ""
        switch parts.first ?? "" {
        case "onlineOnly": return String(localized: "Only in iCloud")
        case "downloadStalled": return String(localized: "The download from iCloud did not finish")
        case "downloadFailed": return String(localized: "iCloud could not deliver it (\(detail))")
        case "iCloudNotAvailable": return String(localized: "iCloud did not answer")
        case "exceedsDownloadBudget": return String(localized: "Larger than the limit for downloads (\(bytes(Int64(detail) ?? 0)))")
        case "notEnoughLocalSpace": return String(localized: "Not enough space on this Mac to download it (\(bytes(Int64(detail) ?? 0)))")
        case "changedWhileCopying": return String(localized: "It kept changing while it was copied")
        case "vanished": return String(localized: "It was deleted during the backup")
        case "unreadable": return String(localized: "It cannot be read (\(errorText(detail)))")
        case "sameName": return String(localized: "The destination cannot tell its name from “\(detail)”")
        case "nameTaken": return String(localized: "Something else named “\(detail)” is in its place")
        case "nameNotAllowed": return String(localized: "The destination does not allow its name")
        case "nameTooLong": return String(localized: "Its name is too long for the destination")
        case "nameReserved": return String(localized: "The destination reserves its name")
        case "linksNotSupported": return String(localized: "The destination does not support links")
        case "inTheWay": return String(localized: "Something that must not be deleted is in its place")
        case "insideOmittedFolder": return String(localized: "Its folder could not be backed up")
        case "destinationChanged": return String(localized: "Someone changed its copy at the destination")
        case "notWritten": return String(localized: "It could not be written (\(errorText(detail)))")
        case "awaitingConfirmation": return String(localized: "Waiting for your decision")
        default: return code
        }
    }

    private static func errorText(_ code: String) -> String { Int32(code).map(errorText) ?? code }
    private static func errorText(_ code: Int32) -> String {
        code == EPERM || code == EACCES ? String(localized: "no permission") : String(cString: strerror(code))
    }

    static func kept(_ reason: RunReport.KeptReason) -> String {
        switch reason {
        case .wasLocal: String(localized: "It was on this Mac before")
        case .sourceChanged: String(localized: "It changed in the meantime")
        case .stillDownloading: String(localized: "macOS was still busy with it")
        case .notUploaded: String(localized: "iCloud does not have its latest version yet")
        case .copyNotConfirmed: String(localized: "The copy at the destination could not be confirmed")
        case .refused(let answer): String(localized: "macOS did not release it (\(answer))")
        case .unfinished: String(localized: "The backup ended first")
        }
    }

    static func loss(_ loss: MetadataLoss) -> String {
        switch loss {
        case .modificationTime: String(localized: "Modification date. Glider remembers it and restores it.")
        case .creationTime: String(localized: "Creation date. Glider remembers it and restores it.")
        case .extendedAttribute(let name): String(localized: "Attribute “\(name)”")
        case .allExtendedAttributes: String(localized: "All extended attributes")
        case .accessControlList: String(localized: "Access control list. Glider does not restore it.")
        }
    }

    static func block(_ block: ChangePlan.DeletionBlock) -> String {
        switch block {
        case .incompleteScan: String(localized: "Not everything could be read, so nothing is deleted in the backup.")
        case .sourceMissing: String(localized: "The folder could not be found or opened. Its backup stays as it is.")
        case .sourceEmpty: String(localized: "The folder is empty now. Its backup stays as it is until you confirm that.")
        case .sourceReplaced: String(localized: "This is another folder than before. Its backup stays as it is until you confirm that.")
        }
    }

    static func suggestion(_ reasons: Set<FolderSuggestion.Reason>) -> String {
        if reasons.contains(.buildFolder) { return String(localized: "Usually contains files that a program can create again") }
        if reasons.contains(.manyFiles) { return String(localized: "Has very many files") }
        if reasons.contains(.manySmallFiles) { return String(localized: "Has many small files") }
        if reasons.contains(.largeSize) { return String(localized: "Is very large") }
        return String(localized: "Has very deep folders")
    }

    static func rule(_ kind: Rule.Kind) -> String {
        switch kind {
        case .path(let path): "\(path)"
        case .folderName(let name): String(localized: "Folders named “\(name)”")
        case .fileExtension(let text): String(localized: "Files ending in .\(text.hasPrefix(".") ? String(text.dropFirst()) : text)")
        case .pattern(let text): String(localized: "Names like “\(text)”")
        }
    }

    // MARK: Restore

    static func restoreProblem(_ problem: RestoreProblem) -> String {
        switch problem {
        case .removedFromBackup: String(localized: "It was removed from the backup")
        case .missing: String(localized: "Its copy is missing at the destination")
        case .damaged: String(localized: "Its copy is damaged")
        case .unreadable(let code): String(localized: "Its copy cannot be read (\(errorText(code)))")
        case .incompletePackage: String(localized: "Parts of it are missing")
        case .placeTaken: String(localized: "Something else is in its place now")
        case .changedMeanwhile: String(localized: "The file on this Mac changed in the meantime")
        case .linkInPath: String(localized: "A link in its path leads somewhere else")
        case .folderInTheWay: String(localized: "A folder is in its place")
        case .missingFolder: String(localized: "Its folder could not be restored")
        case .notWritten(let code): String(localized: "It could not be written (\(errorText(code)))")
        }
    }

    // MARK: Errors

    @Sendable nonisolated static func error(_ error: any Error) -> String {
        switch error {
        case let error as RunFailure: runFailure(error)
        case let error as ShareError: share(error)
        case let error as DestinationError: destination(error)
        case let error as PresetError: preset(error)
        case let error as CatalogImportError: catalogImport(error)
        case let error as RestoreError: restore(error)
        case let error as CatalogError: catalog(error)
        case is IOThreadPoolError: String(localized: "The disk or server did not answer.")
        case let error as SourceError: source(error)
        case is CancellationError: String(localized: "It was stopped.")
        default: error.localizedDescription
        }
    }

    private static func runFailure(_ error: RunFailure) -> String {
        switch error {
        case .invalidPreset(let problems):
            problems.first.map(problem) ?? String(localized: "The preset has a mistake.")
        case .missingCatalog: String(localized: "This Mac has lost its record of this backup. It can be read from the destination.")
        case .notEnoughSpace(let needed, let free):
            String(localized: "The destination has \(bytes(free)) free, but \(bytes(needed)) are needed.")
        case .incompleteScan: String(localized: "Not all folders could be read. New files were backed up, but this is no complete state.")
        case .alreadyRunning:
            String(localized: "Glider is still waiting for the destination to answer an earlier request. Try again later. If that does not help, reconnect the server or restart Glider.")
        case .strategyNeedsNewBackupSet: String(localized: "This backup has earlier states that another strategy would destroy. Edit the preset to start a new backup.")
        case .unclearAfterInterruption(let paths):
            String(localized: "A backup was interrupted, and Glider cannot tell what happened to \(paths.count) files at the destination. Nothing was changed.")
        case .outdatedCatalog: String(localized: "The backup was changed by another Mac. Its record has to be read from the destination first.")
        }
    }

    private static func share(_ error: ShareError) -> String {
        switch error {
        case .loginNeeded: String(localized: "The server asks for a login. Back up again to enter it, and let macOS save it in the keychain.")
        case .noSuchShare: String(localized: "The server is there, but the shared folder is not.")
        case .unreachable: String(localized: "The server cannot be reached.")
        }
    }

    private static func destination(_ error: DestinationError) -> String {
        switch error {
        case .missingDestination: String(localized: "The destination is not there. Connect the drive or server and try again.")
        case .wrongVolume: String(localized: "Another drive or server is at the place of the destination.")
        case .overlapsSource(let url): String(localized: "The backup must not be inside “\(url.lastPathComponent)” or the other way round.")
        case .insideAnotherBackupSet: String(localized: "This folder belongs to another backup.")
        case .notOwned: String(localized: "The folder for this backup already has files that are not from Glider. Rename the preset or choose another destination.")
        case .alreadyABackupSet: String(localized: "There is already a backup in this folder. Connect it, or rename the preset to start a new one.")
        case .noBackupSet: String(localized: "There is no backup at the destination any more.")
        case .otherBackupSet: String(localized: "Another backup is at the place of this one.")
        case .newerFormat: String(localized: "A newer version of Glider has written this backup.")
        case .damaged(let part): String(localized: "A part of the backup is damaged or missing: \(part)")
        case .heldByAnotherMac(let record):
            record.writer.macName.isEmpty
                ? String(localized: "Another Mac is using this backup.")
                : String(localized: "“\(record.writer.macName)” has been using this backup since \(date(record.since)).")
        case .notTheWriter: String(localized: "Another Mac has taken over this backup.")
        case .nameTaken, .nameNotAllowed, .nameTooLong, .nameReserved, .linkInPath, .linksNotSupported:
            String(localized: "The destination cannot store this name.")
        case .changedOutside: String(localized: "Someone changed files at the destination.")
        case .failed(_, let code): String(localized: "The destination reports an error: \(errorText(code))")
        case .full: String(localized: "The destination is full.")
        case .connectionLost: String(localized: "The connection to the destination was lost.")
        }
    }

    private static func preset(_ error: PresetError) -> String {
        switch error {
        case .newerFormat: String(localized: "A newer version of Glider has saved this preset.")
        case .damaged, .wrongFileName: String(localized: "The file of this preset is damaged.")
        case .unreadable(let text): String(localized: "The file of this preset cannot be read: \(text)")
        case .invalid(let problems): problems.first.map(problem) ?? String(localized: "The preset has a mistake.")
        }
    }

    private static func catalogImport(_ error: CatalogImportError) -> String {
        switch error {
        case .catalogExists: String(localized: "This Mac already knows this backup.")
        case .noUsableCatalog: String(localized: "The record of this backup is damaged. Its files are still readable in Finder.")
        case .changedMeanwhile: String(localized: "Someone changed the backup while it was read. Try again.")
        }
    }

    private static func restore(_ error: RestoreError) -> String {
        switch error {
        case .nothingToRestore: String(localized: "There is nothing to restore.")
        case .missingFolder(let source): String(localized: "The original folder “\(source)” is not there.")
        case .targetInsideBackupSet: String(localized: "Choose a folder outside of the backup.")
        }
    }

    private static func catalog(_ error: CatalogError) -> String {
        switch error {
        case .newerFormat: String(localized: "A newer version of Glider has written the record of this backup.")
        default: String(localized: "The record of this backup is damaged.")
        }
    }

    private static func source(_ error: SourceError) -> String {
        switch error {
        case .missing(let path): String(localized: "“\(name(path))” is gone.")
        case .changed(let path): String(localized: "“\(name(path))” changed.")
        case .offloaded(let path): String(localized: "“\(name(path))” is only in iCloud.")
        case .failed(let path, let code): String(localized: "“\(name(path))” cannot be read: \(errorText(code))")
        }
    }
}
