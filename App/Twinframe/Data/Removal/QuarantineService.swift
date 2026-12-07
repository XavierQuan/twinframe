import Foundation

// Moving files into the quarantine folder, putting them back, and deleting them for good.
//
// Order of work for every single file, in all three directions:
//   1. take the database's write lock, so the ledger row can certainly be written;
//   2. check the file again on disk;
//   3. do the one file-system call (rename, or unlink);
//   4. look at the disk again and confirm the result;
//   5. write the ledger row and the log entry, and commit.
// A failure at 2 skips the file: nothing was touched. A failure at 3, 4 or 5 stops the whole run,
// and the outcome says exactly which files were handled and which were not.

// MARK: - Ledger

enum RemovalState: String, Equatable {
    case quarantined
    case restored
    case purged
}

/// One row of the `removals` table, with what is needed to show it.
struct RemovalRecord: Identifiable, Equatable, Hashable {
    var fileID: Int64
    var originalPath: String
    var quarantinePath: String
    var size: Int64
    var keptFileID: Int64?
    var removedAt: Date
    var restoredAt: Date?
    var purgedAt: Date?
    /// The copy that stayed in the library, as the database knows it now.
    var keptName: String?
    var keptPath: String?

    var id: Int64 { fileID }
    var name: String { (originalPath as NSString).lastPathComponent }
    var originalFolder: String { (originalPath as NSString).deletingLastPathComponent }

    var state: RemovalState {
        if purgedAt != nil { return .purged }
        if restoredAt != nil { return .restored }
        return .quarantined
    }
}

struct RemovalEntry: Equatable {
    var fileID: Int64
    var originalPath: String
    var quarantinePath: String
    var size: Int64
    var keptFileID: Int64?
    var removedAt: Date
}

/// What may be written while a file is being moved. Implemented by `LibraryWriter`.
protocol LedgerTransaction {
    func recordRemoval(_ entry: RemovalEntry) throws
    func recordRestore(fileID: Int64, at date: Date) throws
    func recordPurge(fileID: Int64, at date: Date) throws
    func log(event: String, detail: String, at date: Date) throws
}

protocol QuarantineLedger {
    /// Runs `body` while holding the database's write lock. What `body` records becomes durable
    /// when it returns; when it throws, nothing is recorded.
    func write(_ body: (LedgerTransaction) throws -> Void) throws
}

// MARK: - Outcomes

struct RemovalProgress: Equatable {
    var index: Int
    var total: Int
    var name: String
}

struct RemovalOutcome: Equatable {
    struct Moved: Equatable, Identifiable {
        var file: PlanFile
        var quarantinePath: String
        var kept: PlanFile
        var id: Int64 { file.id }
    }

    struct Failure: Equatable {
        /// The file that was being handled; nil when the library as a whole became unusable.
        var file: PlanFile?
        var message: String
    }

    var moved: [Moved] = []
    /// Checked again at the moment of removal and refused. Nothing was touched.
    var refused: [PlannedRefusal] = []
    /// The unexpected error that stopped the run.
    var failure: Failure?
    /// Files the run did not get to.
    var notAttempted: [PlanFile] = []
    var stoppedByUser = false

    var movedBytes: Int64 { moved.reduce(0) { $0 + $1.file.size } }
    var isClean: Bool { failure == nil && refused.isEmpty && notAttempted.isEmpty }
}

/// Result of putting files back or deleting them for good.
struct LedgerOutcome: Equatable {
    struct Skipped: Equatable, Identifiable {
        var record: RemovalRecord
        var reason: String
        var id: Int64 { record.id }
    }

    var done: [RemovalRecord] = []
    /// Not handled, with the reason. Nothing was touched.
    var skipped: [Skipped] = []
    /// The unexpected error that stopped the run, and the file it happened on.
    var failure: String?
    var notAttempted: [RemovalRecord] = []

    var doneBytes: Int64 { done.reduce(0) { $0 + $1.size } }
}

/// A file in the quarantine folder that the ledger does not know about.
struct QuarantineOrphan: Equatable, Identifiable, Hashable {
    var path: String
    /// Where it would go back to.
    var originalPath: String
    var size: Int64
    /// Why it cannot be put back right now; nil when it can.
    var blocked: String?

    var id: String { path }
    var name: String { (path as NSString).lastPathComponent }
    var originalFolder: String { (originalPath as NSString).deletingLastPathComponent }
}

/// What a look at the quarantine folder found, set against the ledger.
struct QuarantineScan: Equatable {
    /// Files in the folder without a record.
    var orphans: [QuarantineOrphan] = []
    /// Records whose file is not in the folder.
    var missing: Set<Int64> = []
    /// Set when the folder could not be looked at.
    var problem: String?
}

struct OrphanOutcome: Equatable {
    struct Skipped: Equatable, Identifiable {
        var orphan: QuarantineOrphan
        var reason: String
        var id: String { orphan.id }
    }

    var done: [QuarantineOrphan] = []
    var skipped: [Skipped] = []
    var failure: String?
    var notAttempted: [QuarantineOrphan] = []
}

/// A copy that has to be on disk before a quarantined file may be deleted for good.
struct KeptCopy: Equatable {
    var file: PlanFile
}

/// For work that only looks: planning a deletion, listing the quarantine folder.
struct NoLedger: QuarantineLedger {
    func write(_ body: (LedgerTransaction) throws -> Void) throws {
        throw QuarantineError(message: "Nothing may be recorded here.")
    }
}

/// Asks a running batch to stop after the file it is on.
final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var requested = false

    func request() {
        lock.withLock { requested = true }
    }

    var isRequested: Bool {
        lock.withLock { requested }
    }
}

/// The ledger has no row in the quarantined state for the file: the record that was acted on is
/// out of date.
struct LedgerRowMissing: LocalizedError, Equatable {
    var fileID: Int64
    var errorDescription: String? { "the ledger has no quarantined row for file \(fileID)" }
}

struct QuarantineError: LocalizedError, Equatable {
    var message: String
    var errorDescription: String? { message }
}

// MARK: - Service

final class QuarantineService {
    let ops: FileOps
    let ledger: QuarantineLedger
    /// Pause between the looks at the disk after a move; a network share can lag for a moment.
    var settleDelay: useconds_t = 150_000

    init(ops: FileOps = PosixFileOps(), ledger: QuarantineLedger) {
        self.ops = ops
        self.ledger = ledger
    }

    // MARK: Remove

    /// Moves the confirmed files to the quarantine folder, one at a time.
    ///
    /// `facts` must be read from the database just before the call. Every file is checked again
    /// with the planner at the moment it is moved; a file that no longer passes is left alone.
    func remove(_ confirmed: [PlanFile], facts: RemovalFacts, allowPartialCopies: Bool = false,
                progress: (RemovalProgress) -> Void = { _ in },
                shouldStop: () -> Bool = { false }) -> RemovalOutcome {
        var outcome = RemovalOutcome()
        var facts = facts
        let marked = Dictionary(facts.marked.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var seen: Set<Int64> = []
        let files = confirmed.filter { seen.insert($0.id).inserted }

        for (index, confirmedFile) in files.enumerated() {
            if shouldStop() {
                outcome.stoppedByUser = true
                outcome.notAttempted = Array(files[index...])
                return outcome
            }
            progress(RemovalProgress(index: index, total: files.count, name: confirmedFile.name))
            // The database's current word on the file counts, not the one the sheet showed.
            guard let file = marked[confirmedFile.id] else {
                let reason: RemovalRefusal = facts.removedIDs.contains(confirmedFile.id) ? .alreadyRemoved : .noLongerMarked
                outcome.refused.append(PlannedRefusal(file: confirmedFile, reason: reason))
                continue
            }
            switch RemovalPlanner(facts: facts, ops: ops, allowPartialCopies: allowPartialCopies).check(file) {
            case .failure(let refused):
                if refused.reason.stopsTheBatch {
                    outcome.failure = .init(file: nil, message: refused.reason.message)
                    outcome.notAttempted = Array(files[index...])
                    return outcome
                }
                outcome.refused.append(PlannedRefusal(file: file, reason: refused.reason))
            case .success(let move):
                do {
                    let path = try moveToQuarantine(move, root: facts.root ?? "")
                    outcome.moved.append(.init(file: file, quarantinePath: path, kept: move.kept))
                    facts.removedIDs.insert(file.id)
                } catch {
                    outcome.failure = .init(file: file, message: QuarantineService.describe(error))
                    outcome.notAttempted = Array(files[(index + 1)...])
                    return outcome
                }
            }
        }
        return outcome
    }

    /// One file: rename into the quarantine folder, confirm, record. Returns where the file is now.
    private func moveToQuarantine(_ move: PlannedMove, root: String) throws -> String {
        guard let quarantine = QuarantinePaths.quarantineRoot(library: root) else {
            throw QuarantineError(message: "The database does not name a library folder.")
        }
        let now = Date()
        var movedTo: String?
        do {
            try ledger.write { transaction in
                try self.ensureFolder(quarantine)
                for folder in QuarantinePaths.foldersToCreate(for: move.destination, below: quarantine) {
                    try self.ensureFolder(folder)
                }
                let destination = try self.renameWithoutReplacing(from: move.file.path, to: move.destination)
                movedTo = destination
                try self.confirmMove(from: move.file.path, to: destination, size: move.file.size)
                try transaction.recordRemoval(RemovalEntry(fileID: move.file.id, originalPath: move.file.path, quarantinePath: destination,
                                                           size: move.file.size, keptFileID: move.kept.id, removedAt: now))
                try transaction.log(event: "removed", detail: "\(move.file.relPath) moved to quarantine; \(move.kept.relPath) stays", at: now)
            }
        } catch {
            guard let destination = movedTo else {
                pruneEmptyFolders(above: move.destination)
                throw error
            }
            // The file is in the quarantine folder but the ledger has no row for it. Move it back,
            // so that the library and the ledger agree again.
            let reason = QuarantineService.describe(error)
            do {
                try ops.renameExclusive(from: destination, to: move.file.path)
                try confirmMove(from: destination, to: move.file.path, size: move.file.size)
            } catch let undo {
                throw QuarantineError(message: "\(move.file.name) was moved to \(destination), and then this went wrong: \(reason). "
                                      + "Moving it back failed as well: \(QuarantineService.describe(undo)). "
                                      + "Nothing is recorded for it; look for it on the Removed screen under files without a record.")
            }
            pruneEmptyFolders(above: destination)
            throw QuarantineError(message: "\(move.file.name) was moved back to its place, because this went wrong after the move: \(reason)")
        }
        guard let destination = movedTo else {
            throw QuarantineError(message: "\(move.file.name) was not moved.")
        }
        return destination
    }

    // MARK: Put back

    /// Moves quarantined files back to their original paths. A file is skipped when something is
    /// at its original place.
    func putBack(_ records: [RemovalRecord]) -> LedgerOutcome {
        var outcome = LedgerOutcome()
        for (index, record) in records.enumerated() {
            do {
                if let reason = try restore(record) {
                    outcome.skipped.append(.init(record: record, reason: reason))
                } else {
                    outcome.done.append(record)
                    pruneEmptyFolders(above: record.quarantinePath)
                }
            } catch {
                outcome.failure = "\(record.name): \(QuarantineService.describe(error))"
                outcome.notAttempted = Array(records[(index + 1)...])
                return outcome
            }
        }
        return outcome
    }

    /// Returns the reason when the record is skipped, nil when the file is back. Throws on an
    /// unexpected error.
    private func restore(_ record: RemovalRecord) throws -> String? {
        guard record.state == .quarantined else { return "It is not in quarantine." }
        guard QuarantinePaths.libraryFolder(ofQuarantined: record.quarantinePath) != nil else {
            return "Its recorded place is not inside a quarantine folder."
        }
        let quarantined = try ops.info(record.quarantinePath)
        let original = try ops.info(record.originalPath)
        guard let quarantined else {
            // Moved back by hand: the file is at its place already. Only the ledger is behind.
            if let original, original.isRegular, original.size == record.size {
                let now = Date()
                do {
                    try ledger.write { transaction in
                        try transaction.recordRestore(fileID: record.fileID, at: now)
                        try transaction.log(event: "restored", detail: "\(record.originalPath) was already back at its place; recorded", at: now)
                    }
                } catch is LedgerRowMissing {
                    return "It is not in quarantine."
                }
                return nil
            }
            return "It is not in the quarantine folder any more."
        }
        guard quarantined.isRegular else { return "What is in the quarantine folder is not a regular file." }
        guard quarantined.size == record.size else { return "The quarantined file has changed in size." }
        guard original == nil else { return "Something is at its original place." }
        let folders = try missingFolders(for: record.originalPath, device: quarantined.device)
        switch folders {
        case .failure(let refusal): return refusal.message
        case .success(let missing):
            let now = Date()
            var moved = false
            do {
                try ledger.write { transaction in
                    // The ledger first: no file moves unless its row really says "in quarantine".
                    try transaction.recordRestore(fileID: record.fileID, at: now)
                    try transaction.log(event: "restored", detail: "\(record.originalPath) put back from quarantine", at: now)
                    for folder in missing { try self.ensureFolder(folder) }
                    do {
                        try self.ops.renameExclusive(from: record.quarantinePath, to: record.originalPath)
                    } catch let error as FileOpsError where error.isOccupied {
                        throw Occupied()
                    }
                    moved = true
                    try self.confirmMove(from: record.quarantinePath, to: record.originalPath, size: record.size)
                }
            } catch is Occupied {
                return "Something is at its original place."
            } catch is LedgerRowMissing {
                return "It is not in quarantine."
            } catch {
                guard moved else { throw error }
                // Back at its place, but the ledger still says quarantined. Return it to the
                // quarantine folder so the two agree.
                let reason = QuarantineService.describe(error)
                do {
                    try ops.renameExclusive(from: record.originalPath, to: record.quarantinePath)
                    try confirmMove(from: record.originalPath, to: record.quarantinePath, size: record.size)
                } catch let undo {
                    throw QuarantineError(message: "it is back at \(record.originalPath), but that could not be recorded (\(reason)), "
                                          + "and it could not be returned to quarantine (\(QuarantineService.describe(undo))). Use Put back again to record it.")
                }
                throw QuarantineError(message: "putting it back could not be recorded (\(reason)); it was returned to quarantine")
            }
            return nil
        }
    }

    private struct Occupied: Error {}

    private struct FolderRefusal: Error {
        var message: String
    }

    /// The folders that must be created so that `path` has a parent, outermost first. Refused when
    /// the nearest existing folder is not a real folder on `device`.
    private func missingFolders(for path: String, device: UInt64) throws -> Result<[String], FolderRefusal> {
        var missing: [String] = []
        var current = (path as NSString).deletingLastPathComponent
        while true {
            if let info = try ops.info(current) {
                guard info.isDirectory else { return .failure(FolderRefusal(message: "Its original folder is not a folder any more.")) }
                guard info.device == device else {
                    return .failure(FolderRefusal(message: "Its original place is on another volume than the quarantine folder."))
                }
                return .success(missing.reversed())
            }
            missing.append(current)
            let parent = (current as NSString).deletingLastPathComponent
            if parent == current || parent.isEmpty || current == "/" {
                return .failure(FolderRefusal(message: "Its original folder cannot be found."))
            }
            current = parent
        }
    }

    // MARK: Delete for good

    /// What a permanent deletion would do, without doing it.
    struct PurgePlan: Equatable {
        var delete: [RemovalRecord] = []
        /// Not in the quarantine folder any more: only the ledger is updated.
        var alreadyGone: [RemovalRecord] = []
        /// Held back because the copy that was kept cannot be found on disk.
        var withoutKeptCopy: [LedgerOutcome.Skipped] = []
        var skipped: [LedgerOutcome.Skipped] = []

        var deleteBytes: Int64 { delete.reduce(0) { $0 + $1.size } }
        var isEmpty: Bool { delete.isEmpty && alreadyGone.isEmpty }
    }

    /// `kept` maps a removed file to the copy that has to be on disk: the file recorded as kept,
    /// or, when that one was removed later, the copy kept for it.
    func purgePlan(_ records: [RemovalRecord], kept: [Int64: KeptCopy], allowWithoutKeptCopy: Bool = false) -> PurgePlan {
        var plan = PurgePlan()
        for record in records {
            switch purgeCheck(record, kept: kept, allowWithoutKeptCopy: allowWithoutKeptCopy) {
            case .delete: plan.delete.append(record)
            case .alreadyGone: plan.alreadyGone.append(record)
            case .noKeptCopy(let reason): plan.withoutKeptCopy.append(.init(record: record, reason: reason))
            case .skip(let reason): plan.skipped.append(.init(record: record, reason: reason))
            }
        }
        return plan
    }

    private enum PurgeCheck {
        case delete
        case alreadyGone
        case noKeptCopy(String)
        case skip(String)
    }

    private func purgeCheck(_ record: RemovalRecord, kept: [Int64: KeptCopy], allowWithoutKeptCopy: Bool) -> PurgeCheck {
        guard record.state == .quarantined else { return .skip("It is not in quarantine.") }
        // Nothing outside a quarantine folder is ever deleted, whatever a ledger row says.
        guard QuarantinePaths.libraryFolder(ofQuarantined: record.quarantinePath) != nil else {
            return .skip("Its recorded place is not inside a quarantine folder.")
        }
        let info: FileInfo?
        do { info = try ops.info(record.quarantinePath) } catch { return .skip("The quarantined file cannot be examined: \(QuarantineService.describe(error))") }
        guard let info else {
            // Gone from the quarantine folder. That only means something when the library itself
            // can be seen: with the volume not mounted, every file looks gone.
            guard libraryIsReachable(for: record) else {
                return .skip("The library folder is not reachable. Is the volume mounted?")
            }
            if let original = ops.infoOrNil(record.originalPath), original.isRegular, original.size == record.size {
                return .skip("It is back at its original place. Use Put back to record that.")
            }
            return .alreadyGone
        }
        guard info.isRegular else { return .skip("What is in the quarantine folder is not a regular file.") }
        guard info.size == record.size else { return .skip("The quarantined file has changed in size since it was removed.") }
        if !allowWithoutKeptCopy {
            guard let copy = kept[record.fileID] else { return .noKeptCopy("No kept copy is recorded for it.") }
            guard let keptInfo = ops.infoOrNil(copy.file.path) else { return .noKeptCopy("The copy that was kept, \(copy.file.name), is not at its place any more.") }
            guard keptInfo.isRegular, keptInfo.size == copy.file.size else {
                return .noKeptCopy("The copy that was kept, \(copy.file.name), has changed since it was analysed.")
            }
            if keptInfo.device == info.device && keptInfo.inode == info.inode {
                return .noKeptCopy("The copy that was kept, \(copy.file.name), is the same file on disk.")
            }
        }
        return .delete
    }

    /// The folder that holds the quarantine folder of this record exists and can be written to.
    private func libraryIsReachable(for record: RemovalRecord) -> Bool {
        guard let library = QuarantinePaths.libraryFolder(ofQuarantined: record.quarantinePath),
              let info = ops.infoOrNil(library), info.isDirectory else { return false }
        return ops.isWritableDirectory(library)
    }

    /// Deletes quarantined files for good. Every file is checked again at the moment it is deleted.
    func purge(_ records: [RemovalRecord], kept: [Int64: KeptCopy], allowWithoutKeptCopy: Bool = false) -> LedgerOutcome {
        var outcome = LedgerOutcome()
        for (index, record) in records.enumerated() {
            let now = Date()
            do {
                switch purgeCheck(record, kept: kept, allowWithoutKeptCopy: allowWithoutKeptCopy) {
                case .skip(let reason), .noKeptCopy(let reason):
                    outcome.skipped.append(.init(record: record, reason: reason))
                case .alreadyGone:
                    do {
                        try ledger.write { transaction in
                            try transaction.recordPurge(fileID: record.fileID, at: now)
                            try transaction.log(event: "purged", detail: "\(record.originalPath) was no longer in the quarantine folder; recorded as deleted", at: now)
                        }
                        outcome.done.append(record)
                    } catch is LedgerRowMissing {
                        outcome.skipped.append(.init(record: record, reason: "It is not in quarantine."))
                    }
                case .delete:
                    do {
                        try ledger.write { transaction in
                            // The ledger first: no file is deleted unless its row really says "in quarantine".
                            try transaction.recordPurge(fileID: record.fileID, at: now)
                            try transaction.log(event: "purged", detail: "\(record.originalPath) deleted for good, \(Fmt.bytes(record.size))", at: now)
                            try self.ops.unlink(record.quarantinePath)
                            try self.confirmGone(record.quarantinePath)
                        }
                        outcome.done.append(record)
                        pruneEmptyFolders(above: record.quarantinePath)
                    } catch is LedgerRowMissing {
                        outcome.skipped.append(.init(record: record, reason: "It is not in quarantine."))
                    }
                }
            } catch {
                outcome.failure = "\(record.name): \(QuarantineService.describe(error))"
                outcome.notAttempted = Array(records[(index + 1)...])
                return outcome
            }
        }
        return outcome
    }

    // MARK: Reconcile

    /// Files in the quarantine folder that no ledger row in the quarantined state points at: left
    /// behind when the app stopped between moving a file and recording it.
    func orphans(root: String, recorded: [RemovalRecord]) throws -> [QuarantineOrphan] {
        guard let quarantine = QuarantinePaths.quarantineRoot(library: root) else { return [] }
        guard let info = try ops.info(quarantine) else { return [] }
        guard info.isDirectory else { return [] }
        let known = Set(recorded.filter { $0.state == .quarantined }.map { QuarantinePaths.comparisonKey($0.quarantinePath) })
        var result: [QuarantineOrphan] = []
        for path in try ops.regularFiles(under: quarantine) {
            let name = (path as NSString).lastPathComponent
            if name == ".DS_Store" || name.hasPrefix("._") { continue }
            if known.contains(QuarantinePaths.comparisonKey(path)) { continue }
            guard let original = QuarantinePaths.originalPath(forQuarantined: path, library: root) else { continue }
            let size = ops.infoOrNil(path)?.size ?? 0
            let blocked: String? = ops.infoOrNil(original) != nil ? "Something is at its original place." : nil
            result.append(QuarantineOrphan(path: path, originalPath: original, size: size, blocked: blocked))
        }
        return result
    }

    /// Compares the quarantine folder with the ledger, both ways. Changes nothing.
    func scan(root: String?, recorded: [RemovalRecord]) -> QuarantineScan {
        var result = QuarantineScan()
        guard let root, !root.isEmpty else { return result }
        guard let info = ops.infoOrNil(root), info.isDirectory else {
            result.problem = "The library folder is not reachable: \(root). Is the volume mounted?"
            return result
        }
        do {
            result.orphans = try orphans(root: root, recorded: recorded)
        } catch {
            result.problem = QuarantineService.describe(error)
        }
        for record in recorded where record.state == .quarantined {
            // A file that cannot be examined is not known to be missing.
            do {
                if try ops.info(record.quarantinePath) == nil { result.missing.insert(record.fileID) }
            } catch {}
        }
        return result
    }

    /// Moves unrecorded files out of the quarantine folder to the place their path stands for.
    func putBackOrphans(_ orphans: [QuarantineOrphan]) -> OrphanOutcome {
        var outcome = OrphanOutcome()
        for (index, orphan) in orphans.enumerated() {
            do {
                guard let info = try ops.info(orphan.path), info.isRegular else {
                    outcome.skipped.append(.init(orphan: orphan, reason: "It is not in the quarantine folder any more."))
                    continue
                }
                guard try ops.info(orphan.originalPath) == nil else {
                    outcome.skipped.append(.init(orphan: orphan, reason: "Something is at its original place."))
                    continue
                }
                switch try missingFolders(for: orphan.originalPath, device: info.device) {
                case .failure(let refusal):
                    outcome.skipped.append(.init(orphan: orphan, reason: refusal.message))
                    continue
                case .success(let missing):
                    for folder in missing { try ensureFolder(folder) }
                }
                do {
                    try ops.renameExclusive(from: orphan.path, to: orphan.originalPath)
                } catch let error as FileOpsError where error.isOccupied {
                    outcome.skipped.append(.init(orphan: orphan, reason: "Something is at its original place."))
                    continue
                }
                try confirmMove(from: orphan.path, to: orphan.originalPath, size: info.size)
                outcome.done.append(orphan)
                pruneEmptyFolders(above: orphan.path)
                // The file is back whether or not the log takes the line.
                let now = Date()
                try? ledger.write { transaction in
                    try transaction.log(event: "restored", detail: "\(orphan.originalPath) put back; it was in the quarantine folder without a record", at: now)
                }
            } catch {
                outcome.failure = "\(orphan.name): \(QuarantineService.describe(error))"
                outcome.notAttempted = Array(orphans[(index + 1)...])
                return outcome
            }
        }
        return outcome
    }

    // MARK: Building blocks

    /// Creates the folder when it is missing. What is there already must be a real folder.
    private func ensureFolder(_ path: String) throws {
        if let info = try ops.info(path) {
            guard info.isDirectory else { throw QuarantineError(message: "\(path) is in the way: it is not a folder") }
            return
        }
        do {
            try ops.makeDirectory(path)
        } catch let error as FileOpsError where error.isOccupied {
            // Created by someone else in the meantime; fine when it is a folder.
            guard let info = try ops.info(path), info.isDirectory else { throw error }
        }
    }

    /// Renames to `destination`, or to a numbered name beside it when that place is taken.
    /// Nothing is ever replaced. Returns the path the file has now.
    private func renameWithoutReplacing(from source: String, to destination: String) throws -> String {
        var candidate = destination
        for number in 2...200 {
            if try ops.info(candidate) == nil {
                do {
                    try ops.renameExclusive(from: source, to: candidate)
                    return candidate
                } catch let error as FileOpsError where error.isOccupied {
                    // Taken between the look and the move: try the next name.
                }
            }
            candidate = QuarantinePaths.alternative(destination, number: number)
        }
        throw QuarantineError(message: "No free name could be found for \(destination) in the quarantine folder")
    }

    /// After a rename: the destination holds a regular file of the right size and the source is gone.
    private func confirmMove(from source: String, to destination: String, size: Int64) throws {
        var problem = ""
        for attempt in 0..<3 {
            let moved = try ops.info(destination)
            let left = try ops.info(source)
            if let moved, moved.isRegular, moved.size == size, left == nil { return }
            if moved == nil {
                problem = "nothing is at \(destination) after the move"
            } else if let moved, !moved.isRegular || moved.size != size {
                problem = "\(destination) does not have the expected size after the move"
            } else {
                problem = "\(source) is still there after the move"
            }
            if attempt < 2 { usleep(settleDelay) }
        }
        throw QuarantineError(message: "The move could not be confirmed: \(problem)")
    }

    private func confirmGone(_ path: String) throws {
        for attempt in 0..<3 {
            if try ops.info(path) == nil { return }
            if attempt < 2 { usleep(settleDelay) }
        }
        throw QuarantineError(message: "The deletion could not be confirmed: \(path) is still there")
    }

    /// Removes the folders above a quarantined file that are now empty, up to and including the
    /// quarantine folder itself. `rmdir` refuses a folder that holds anything.
    private func pruneEmptyFolders(above path: String) {
        var current = (path as NSString).deletingLastPathComponent
        while current.contains("/" + QuarantinePaths.folderName) {
            guard ops.removeEmptyDirectory(current) else { return }
            if (current as NSString).lastPathComponent == QuarantinePaths.folderName { return }
            current = (current as NSString).deletingLastPathComponent
        }
    }

    static func describe(_ error: Error) -> String {
        if let error = error as? FileOpsError {
            if error.isCrossVolume { return "\(error.path) is on another volume; files are only moved within one volume" }
            return error.errorDescription ?? "\(error)"
        }
        return (error as? LocalizedError)?.errorDescription ?? "\(error)"
    }
}
