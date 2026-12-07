import Foundation

// Deciding which marked files may be moved to the quarantine folder, and which copy stays.
//
// The planner reads nothing by itself: it is given what the database says (`RemovalFacts`) and a
// way to look at the disk (`FileOps`). The same `check` runs twice for every file: once for the
// confirmation sheet, and again at the moment the file is moved.

/// A file as far as removal is concerned.
struct PlanFile: Equatable, Hashable, Identifiable {
    var id: Int64
    var path: String
    var relPath: String
    var name: String
    var size: Int64
    /// Running time in seconds, when the engine has probed the file.
    var duration: Double? = nil

    var folder: String {
        let directory = (relPath as NSString).deletingLastPathComponent
        return directory.isEmpty ? "/" : directory
    }
}

struct PlanMember: Equatable {
    var file: PlanFile
    var role: String?
    var rank: Int?
    var decision: Decision?
    /// In the quarantine folder, or deleted from it.
    var removed: Bool
}

struct PlanGroup: Equatable {
    var id: Int64
    var kind: String
    var confidence: Double?
    var keeper: Int64?
    var members: [PlanMember]

    var isConfident: Bool { (confidence ?? 0) >= RemovalPlanner.confidenceFloor }
}

/// What the database says, read in one transaction.
struct RemovalFacts: Equatable {
    /// The library folder (`meta.root`).
    var root: String?
    /// Files marked for removal that are not removed already, in a stable order.
    var marked: [PlanFile]
    /// Files that are in quarantine or deleted from it.
    var removedIDs: Set<Int64>
    /// For every marked file, the groups it belongs to.
    var groups: [Int64: [PlanGroup]]
}

/// Why a file is not moved. Every case is a state in which nothing has been touched.
enum RemovalRefusal: Equatable {
    case noLibraryFolder
    case libraryUnreachable(String)
    case libraryNotWritable(String)
    case quarantineFolderUnusable(String)
    case alreadyRemoved
    case noLongerMarked
    case outsideLibrary
    case insideQuarantine
    case pathTooLong
    case notInAnyGroup
    case onlyReviewLevel
    case onlyRemainingFile
    case everyCopyMarked
    case missing
    case notRegularFile
    case unreadable(String)
    case sizeChanged(recorded: Int64, actual: Int64)
    case differentVolume
    case keptCopyUnavailable(name: String, problem: String)
    /// Another file would stay, but it does not hold all of this one: it is a shorter excerpt,
    /// or the two only overlap. Moved only when the user says so for these files.
    case onlyPartialCopyStays(name: String)

    /// The problem is with the library as a whole, so no other file can be moved either.
    var stopsTheBatch: Bool {
        switch self {
        case .noLibraryFolder, .libraryUnreachable, .libraryNotWritable, .quarantineFolderUnusable: return true
        default: return false
        }
    }

    var message: String {
        switch self {
        case .noLibraryFolder:
            return "The database does not name a library folder."
        case .libraryUnreachable(let root):
            return "The library folder is not reachable: \(root). Is the volume mounted?"
        case .libraryNotWritable(let root):
            return "The library folder cannot be written to: \(root)."
        case .quarantineFolderUnusable(let problem):
            return "The quarantine folder cannot be used: \(problem)."
        case .alreadyRemoved:
            return "Already removed."
        case .noLongerMarked:
            return "The file is not marked for removal any more."
        case .outsideLibrary:
            return "The file is not inside the library folder."
        case .insideQuarantine:
            return "The file is inside the quarantine folder."
        case .pathTooLong:
            return "Its path in the quarantine folder would be too long."
        case .notInAnyGroup:
            return "The file is not in any duplicate group any more."
        case .onlyReviewLevel:
            return "Only uncertain matches link this file to another one. Settle them in the Review queue first."
        case .onlyRemainingFile:
            return "It is the only file left of its group: the others were removed already."
        case .everyCopyMarked:
            return "Every other copy is marked for removal too. Keep at least one."
        case .missing:
            return "The file is not at its path any more."
        case .notRegularFile:
            return "The path does not hold a regular file."
        case .unreadable(let problem):
            return "The file cannot be examined: \(problem)."
        case .sizeChanged(let recorded, let actual):
            return "The file has changed since it was analysed: \(Fmt.count(Int(actual))) bytes now, \(Fmt.count(Int(recorded))) recorded."
        case .differentVolume:
            return "The file is on another volume than the quarantine folder. Files are only ever moved within one volume."
        case .keptCopyUnavailable(let name, let problem):
            return "The copy that would stay, \(name), \(problem)."
        case .onlyPartialCopyStays(let name):
            return "What would stay, \(name), does not hold all of this file: it is clearly shorter, or the two only overlap."
        }
    }
}

struct PlannedMove: Equatable, Identifiable {
    var file: PlanFile
    /// Where the file goes, unless something is there already; then a numbered name beside it.
    var destination: String
    /// The copy that stays in the library.
    var kept: PlanFile
    var groupID: Int64
    /// False when the copy that stays is not known to hold all of this file's content (a shorter
    /// excerpt, or a partial overlap).
    var keptCovers: Bool

    var id: Int64 { file.id }
}

struct PlannedRefusal: Equatable, Identifiable {
    var file: PlanFile
    var reason: RemovalRefusal

    var id: Int64 { file.id }
}

struct RemovalPlan: Equatable {
    var root: String?
    var quarantineRoot: String?
    var moves: [PlannedMove] = []
    var refusals: [PlannedRefusal] = []
    /// Set when the library as a whole cannot be worked on; then nothing can be moved.
    var blocker: RemovalRefusal?

    var bytes: Int64 { moves.reduce(0) { $0 + $1.file.size } }
    var partialCopies: [PlannedMove] { moves.filter { !$0.keptCovers } }
    /// Refused only because the copy that would stay is incomplete.
    var heldBack: [PlannedRefusal] {
        refusals.filter { if case .onlyPartialCopyStays = $0.reason { return true }; return false }
    }
}

struct RemovalPlanner {
    /// Links below this are for the Review queue, never a reason to remove a file.
    static let confidenceFloor = 0.7

    var facts: RemovalFacts
    var ops: FileOps
    /// Also move a file when what stays is only a shorter excerpt or an overlapping file. Off
    /// unless the user asked for it: by default every removed file leaves a complete copy behind.
    var allowPartialCopies = false

    func plan() -> RemovalPlan {
        var plan = RemovalPlan(root: facts.root, quarantineRoot: facts.root.flatMap { QuarantinePaths.quarantineRoot(library: $0) })
        plan.blocker = libraryProblem()
        for file in facts.marked {
            switch check(file) {
            case .success(let move): plan.moves.append(move)
            case .failure(let refusal): plan.refusals.append(PlannedRefusal(file: file, reason: refusal.reason))
            }
        }
        return plan
    }

    struct Refused: Error, Equatable {
        var reason: RemovalRefusal
    }

    /// The library folder is there and can take the quarantine folder.
    func libraryProblem() -> RemovalRefusal? {
        guard let root = facts.root, let normalized = QuarantinePaths.normalize(root), normalized != "/",
              let quarantine = QuarantinePaths.quarantineRoot(library: root) else { return .noLibraryFolder }
        let rootInfo: FileInfo?
        do { rootInfo = try ops.info(normalized) } catch { return .libraryUnreachable(normalized) }
        guard let rootInfo, rootInfo.isDirectory else { return .libraryUnreachable(normalized) }
        if ops.isReadOnlyVolume(normalized) || !ops.isWritableDirectory(normalized) { return .libraryNotWritable(normalized) }
        // The quarantine folder may not exist yet. When it does, it must be a real folder on the
        // library's own volume: a link would send the files somewhere else.
        do {
            if let info = try ops.info(quarantine) {
                guard info.isDirectory else { return .quarantineFolderUnusable("\(quarantine) is not a folder") }
                guard info.device == rootInfo.device else { return .quarantineFolderUnusable("\(quarantine) is on another volume than the library") }
                guard ops.isWritableDirectory(quarantine) else { return .quarantineFolderUnusable("\(quarantine) cannot be written to") }
            }
        } catch {
            return .quarantineFolderUnusable("\(quarantine) cannot be examined")
        }
        return nil
    }

    /// Every check for one file. On success the file may be moved now.
    func check(_ file: PlanFile) -> Result<PlannedMove, Refused> {
        func refuse(_ reason: RemovalRefusal) -> Result<PlannedMove, Refused> { .failure(Refused(reason: reason)) }

        // 1. The library volume is reachable and writable.
        if let problem = libraryProblem() { return refuse(problem) }
        guard let root = facts.root, let rootInfo = ops.infoOrNil(QuarantinePaths.normalize(root) ?? root) else { return refuse(.noLibraryFolder) }

        // 2. The file is inside the library folder, and not removed already.
        if facts.removedIDs.contains(file.id) { return refuse(.alreadyRemoved) }
        if QuarantinePaths.isInsideQuarantine(file.path, library: root) { return refuse(.insideQuarantine) }
        guard let destination = QuarantinePaths.destination(for: file.path, library: root) else { return refuse(.outsideLibrary) }
        // Room for a numbered name, should the plain one be taken.
        if destination.utf8.count + 8 > QuarantinePaths.maxPathBytes { return refuse(.pathTooLong) }

        // 3. It belongs to a confident group in which it is not the only remaining file.
        let groups = facts.groups[file.id] ?? []
        if groups.isEmpty { return refuse(.notInAnyGroup) }
        let confident = groups.filter(\.isConfident)
        if confident.isEmpty { return refuse(.onlyReviewLevel) }
        var candidates: [Candidate] = []
        var othersRemaining = 0
        for group in confident {
            for member in group.members where member.file.id != file.id && !member.removed && !facts.removedIDs.contains(member.file.id) {
                othersRemaining += 1
                // 4a. The copy that stays is not marked for removal.
                if member.decision == .remove { continue }
                candidates.append(Candidate(member: member, group: group, covers: RemovalPlanner.covers(member.file, file, in: group)))
            }
        }
        if othersRemaining == 0 { return refuse(.onlyRemainingFile) }
        if candidates.isEmpty { return refuse(.everyCopyMarked) }

        // 5. The file exists and has its recorded size.
        let info: FileInfo
        do {
            guard let found = try ops.info(file.path) else { return refuse(.missing) }
            info = found
        } catch {
            return refuse(.unreadable((error as? LocalizedError)?.errorDescription ?? "\(error)"))
        }
        guard info.isRegular else { return refuse(.notRegularFile) }
        guard info.size == file.size else { return refuse(.sizeChanged(recorded: file.size, actual: info.size)) }
        // A move is a rename: the file must be on the volume that holds the quarantine folder.
        guard info.device == rootInfo.device else { return refuse(.differentVolume) }

        // 4b. One other member exists on disk now and has its recorded size.
        var firstProblem: (name: String, problem: String)?
        var seen: Set<Int64> = []
        for candidate in candidates.sorted(by: Candidate.preferred) where seen.insert(candidate.member.file.id).inserted {
            let kept = candidate.member.file
            if let problem = keptProblem(kept, removing: info) {
                if firstProblem == nil { firstProblem = (kept.name, problem) }
                continue
            }
            // Candidates come complete copies first: reaching an incomplete one means no complete copy can stay.
            if !candidate.covers && !allowPartialCopies { return refuse(.onlyPartialCopyStays(name: kept.name)) }
            return .success(PlannedMove(file: file, destination: destination, kept: kept, groupID: candidate.group.id, keptCovers: candidate.covers))
        }
        return refuse(.keptCopyUnavailable(name: firstProblem?.name ?? "the other file", problem: firstProblem?.problem ?? "is not available"))
    }

    private struct Candidate {
        var member: PlanMember
        var group: PlanGroup
        var covers: Bool

        /// A copy that holds all of the content first, then the suggested keeper, then a file the
        /// user marked to keep, then the stronger match and the better copy.
        static func preferred(_ a: Candidate, _ b: Candidate) -> Bool {
            func key(_ c: Candidate) -> (Int, Int, Int, Double, Int, Int64) {
                (c.covers ? 0 : 1,
                 c.group.keeper == c.member.file.id ? 0 : 1,
                 c.member.decision == .keep ? 0 : 1,
                 -(c.group.confidence ?? 0),
                 c.member.rank ?? Int.max,
                 c.member.file.id)
            }
            return key(a) < key(b)
        }
    }

    /// A copy that runs for less than this share of the removed file's time is not a complete copy.
    /// The margin leaves room for a copy that plays a few percent faster and for a trimmed second or two.
    static let shortestCompleteCopy = 0.9

    /// Whether `kept` is known to hold everything that is in `removed`.
    ///
    /// The kind of group says how the two relate; the running times say whether the copy that
    /// stays is long enough. The engine picks a keeper by picture quality, so a keeper can be
    /// shorter than a file it calls a duplicate.
    static func covers(_ kept: PlanFile, _ removed: PlanFile, in group: PlanGroup) -> Bool {
        if let keptDuration = kept.duration, let removedDuration = removed.duration, keptDuration > 0, removedDuration > 0,
           keptDuration < removedDuration * shortestCompleteCopy {
            return false
        }
        switch group.kind {
        case GroupKind.identical.rawValue, GroupKind.sameVideo.rawValue:
            return true
        case GroupKind.contained.rawValue:
            // The keeper is the long file; the others are excerpts of it.
            return group.keeper == kept.id && removed.id != kept.id
        default:
            return false
        }
    }

    /// Why this file cannot be the copy that stays; nil when it can.
    private func keptProblem(_ kept: PlanFile, removing source: FileInfo) -> String? {
        let info: FileInfo
        do {
            guard let found = try ops.info(kept.path) else { return "is not on disk" }
            info = found
        } catch {
            return "cannot be examined"
        }
        guard info.isRegular else { return "is not a regular file" }
        guard info.size == kept.size else { return "has changed since it was analysed" }
        // Two names for one file on disk are not two copies.
        if info.device == source.device && info.inode == source.inode { return "is the same file on disk under another name" }
        return nil
    }
}
