import Foundation
import Observation

/// The app's view of the library. Polls the database every few seconds, because another
/// process writes to it and SQLite does not notify other connections.
@MainActor
@Observable
final class LibraryStore {
    enum State: Equatable {
        case opening
        case ready
        case failed(String)
    }

    static let pollInterval: Duration = .seconds(3)

    let databasePath: String
    /// When true, the app never opens a writable connection and decisions cannot be changed.
    let readOnly: Bool

    private(set) var state: State = .opening
    private(set) var overview = OverviewStats()
    private(set) var progress: [ProgressPoint] = []
    /// Every group the matcher wrote.
    private(set) var groups: [GroupSummary] = []
    /// The groups that still have something to decide: at least two of their files are in the library. A
    /// group whose other files were removed leaves this list at once, without waiting for the matcher.
    private(set) var openGroups: [GroupSummary] = []
    /// Totals per kind of the open groups, and the number of files in them.
    private(set) var openKinds: [KindStats] = []
    private(set) var filesInOpenGroups = 0
    /// Increases whenever `openGroups` changes.
    private(set) var openGroupsToken = 0
    /// The open groups as they were before the last change: where to go on when the selected group has left.
    @ObservationIgnored private(set) var earlierOpenGroups: [GroupSummary] = []
    private(set) var decisions: [Int64: Decision] = [:]
    private(set) var removal = RemovalTotals()
    /// Files in the quarantine folder, and which files are out of the library.
    private(set) var removals = RemovalSnapshot()
    /// Uncertain links waiting for a verdict.
    private(set) var reviewCount = 0
    /// What the engine is doing, from the `meta` table.
    private(set) var engine = EngineActivity()
    /// A matcher run is in progress (its lock file names a live process).
    private(set) var matcherRunning = false
    private(set) var activity: [LogEvent] = []
    private(set) var lastRefresh: Date?
    /// Increases whenever another connection changed the database.
    private(set) var changeToken = 0
    /// Increases whenever groups, members or pairs changed.
    private(set) var groupsToken = 0
    /// Set when a decision could not be saved.
    var writeError: String?
    /// True while files are being moved or deleted. One such run at a time.
    private(set) var fileWorkRunning = false
    /// Print a line to standard error whenever a poll finds that the database changed.
    @ObservationIgnored var verbose = false

    @ObservationIgnored private(set) var database: LibraryDatabase?
    @ObservationIgnored private var writer: LibraryWriter?
    @ObservationIgnored private var writerIdentity: LibraryDatabase.FileIdentity?
    @ObservationIgnored private var lastDataVersion: Int64?
    @ObservationIgnored private var lastGroupSignature: String?
    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var refreshing = false

    init(databasePath: String, readOnly: Bool) {
        self.databasePath = databasePath
        self.readOnly = readOnly
    }

    /// Starts polling. Safe to call more than once.
    func start() {
        guard pollTask == nil else { return }
        if verbose { FileHandle.standardError.write(Data("poll: started for \(databasePath)\n".utf8)) }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: LibraryStore.pollInterval)
            }
        }
    }

    func stop() {
        pollTask?.cancel()
        pollTask = nil
    }

    var isBusy: Bool { refreshing }

    func refresh() async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        do {
            if let current = database, current.identity != LibraryDatabase.identity(of: databasePath) {
                // Another file has taken the database's place (or it is gone): the open connections
                // still point at the old one. Nothing more is read from or written to that.
                database = nil
                writer = nil
                lastDataVersion = nil
                lastGroupSignature = nil
            }
            if let current = database, current.isStatic, LibraryDatabase.inUse(databasePath) {
                // Another program has opened the database: read it the normal way from now on.
                database = nil
                lastDataVersion = nil
            }
            if database == nil {
                let opened = try LibraryDatabase(path: databasePath, makeWritable: readOnly ? nil : { [weak self] in _ = try self?.openWriter() })
                database = opened
                ThumbnailStore.shared.attach(opened)
            }
            guard let database else { return }
            var result = try await database.poll(.init(lastDataVersion: lastDataVersion, lastGroupSignature: lastGroupSignature, now: Date()))
            let activity = EngineActivity.from(meta: result.overview.meta, now: Date(), stopRequested: stopFileExists)
            if activity != engine { engine = activity }
            let matching = matcherLockIsLive
            if matching != matcherRunning { matcherRunning = matching }
            // A scan_state left at "running" by a scan that is gone must not make the tiles count on.
            result.overview.engineActive = activity.isActive
            apply(result)
            if state != .ready { state = .ready }
        } catch {
            // The engine may not have created the database yet, or may hold it briefly: keep the
            // last good data on screen and try again on the next poll with a fresh connection.
            let message = (error as? LocalizedError)?.errorDescription ?? "\(error)"
            if state != .failed(message) { state = .failed(message) }
            database = nil
            lastDataVersion = nil
        }
        lastRefresh = Date()
    }

    private func apply(_ result: LibraryDatabase.PollResult) {
        if overview != result.overview { overview = result.overview }
        guard result.dataVersion != lastDataVersion else { return }
        lastDataVersion = result.dataVersion
        changeToken += 1
        if verbose {
            let line = "poll: change \(changeToken), files done \(result.overview.done.files) of \(result.overview.totalFiles), "
                + "groups \(result.groups?.count ?? groups.count), decisions \(result.decisions?.count ?? decisions.count), "
                + "log entries \(result.activity?.count ?? activity.count)\n"
            FileHandle.standardError.write(Data(line.utf8))
        }
        if let progress = result.progress, progress != self.progress { self.progress = progress }
        if let activity = result.activity, activity != self.activity { self.activity = activity }
        if let decisions = result.decisions, decisions != self.decisions { self.decisions = decisions }
        if let removal = result.removal, removal != self.removal { self.removal = removal }
        if let removals = result.removals, removals != self.removals { self.removals = removals }
        if let count = result.reviewCount, count != reviewCount { reviewCount = count }
        if let signature = result.groupSignature, signature != lastGroupSignature {
            lastGroupSignature = signature
            if let groups = result.groups {
                if groups != self.groups { self.groups = groups }
                groupsToken += 1
            }
        }
        updateOpenGroups()
    }

    /// Works out the open groups from the matcher's groups and the files that are out of the library.
    private func updateOpenGroups() {
        let open = LibraryStore.openGroups(of: groups, removed: Set(removals.states.keys))
        guard open != openGroups else { return }
        earlierOpenGroups = openGroups
        openGroups = open
        openKinds = KindStats.of(open)
        filesInOpenGroups = Set(open.flatMap { $0.remaining.map(\.fileID) }).count
        openGroupsToken += 1
    }

    static func openGroups(of groups: [GroupSummary], removed: Set<Int64>) -> [GroupSummary] {
        removed.isEmpty ? groups : groups.compactMap { $0.open(without: removed) }
    }

    // MARK: Engine files

    /// The engine's data directory: where the database is.
    var dataDirectory: String { (databasePath as NSString).deletingLastPathComponent }

    /// `dupelim stop` leaves this file for the running steps to find.
    private var stopFileExists: Bool {
        FileManager.default.fileExists(atPath: dataDirectory + "/STOP")
    }

    /// The matcher writes its process id to this file while it runs.
    private var matcherLockIsLive: Bool {
        guard let text = try? String(contentsOfFile: dataDirectory + "/match.lock", encoding: .utf8),
              let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
        return EngineActivity.processAlive(pid)
    }

    // MARK: Decisions

    /// The app may write: decisions, verdicts, and the removal ledger.
    var canDecide: Bool { !readOnly && state == .ready }

    func decision(for fileID: Int64) -> Decision? { decisions[fileID] }

    /// In the quarantine folder or deleted from it; nil for a file that is in the library.
    func removedState(of fileID: Int64) -> RemovalState? { removals.states[fileID] }

    private func openWriter() throws -> LibraryWriter {
        guard !readOnly else { throw LibraryError.readOnly }
        // Never make a database: a writing connection would create the file if it were missing.
        guard let current = LibraryDatabase.identity(of: databasePath) else { throw LibraryError.notFound(databasePath) }
        // The connection is kept, unless another file has taken the database's place since it was opened.
        if let writer, writerIdentity == current { return writer }
        let opened = try LibraryWriter(path: databasePath)
        writer = opened
        writerIdentity = current
        return opened
    }

    /// Saves `decision` for the files, or clears it when nil.
    func setDecision(_ decision: Decision?, for fileIDs: [Int64]) async {
        guard canDecide, !fileIDs.isEmpty else { return }
        do {
            try await openWriter().setDecision(decision, for: fileIDs)
            writeError = nil
            // Show the change at once; the next poll confirms it from the database.
            for id in fileIDs {
                if let decision { decisions[id] = decision } else { decisions.removeValue(forKey: id) }
            }
            await reload()
        } catch {
            writeError = "The decision could not be saved: \(LibraryStore.describe(error))"
        }
    }

    /// Reads the database again now, whether or not it looks changed.
    func reload() async {
        lastDataVersion = nil
        await refresh()
    }

    static func describe(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? "\(error)"
    }

    // MARK: Verdicts

    /// Stores the user's verdict on an uncertain link, or withdraws it when nil.
    func setVerdict(_ verdict: Verdict?, for pair: PairKey, names: (a: String, b: String)) async -> Bool {
        guard canDecide else { return false }
        let detail = verdict.map { "\(names.a) and \(names.b): \($0 == .same ? "the same video" : "different videos")" }
            ?? "\(names.a) and \(names.b): verdict withdrawn"
        do {
            try await openWriter().setVerdict(verdict, for: pair, detail: detail)
            writeError = nil
            await reload()
            return true
        } catch {
            writeError = "The verdict could not be saved: \(LibraryStore.describe(error))"
            return false
        }
    }

    // MARK: Removal

    /// File work runs on one background queue, one run after the other.
    private static let fileQueue = DispatchQueue(label: "Twinframe.files", qos: .userInitiated)

    private func offMain<T>(_ work: @escaping () -> T) async -> T {
        await withCheckedContinuation { continuation in
            LibraryStore.fileQueue.async { continuation.resume(returning: work()) }
        }
    }

    /// What "Remove marked files" would do right now. Reads the database and looks at the disk;
    /// changes nothing.
    func planRemoval(allowPartialCopies: Bool = false) async -> Result<RemovalPlan, QuarantineError> {
        guard let database else { return .failure(QuarantineError(message: "The database is not open.")) }
        do {
            let facts = try await database.removalFacts()
            return .success(await offMain { RemovalPlanner(facts: facts, ops: PosixFileOps(), allowPartialCopies: allowPartialCopies).plan() })
        } catch {
            return .failure(QuarantineError(message: LibraryStore.describe(error)))
        }
    }

    /// Moves the files the user confirmed to the quarantine folder. Every file is checked again
    /// at the moment it is moved.
    func remove(_ files: [PlanFile], allowPartialCopies: Bool = false, progress: @escaping @MainActor (RemovalProgress) -> Void = { _ in },
                stop: StopFlag = StopFlag()) async -> RemovalOutcome {
        var refusal = RemovalOutcome()
        refusal.notAttempted = files
        guard canDecide, let database, !fileWorkRunning else {
            refusal.failure = .init(file: nil, message: readOnly ? "The database is open read-only." : "The library is not ready.")
            return refusal
        }
        fileWorkRunning = true
        defer { fileWorkRunning = false }
        let outcome: RemovalOutcome
        do {
            let service = QuarantineService(ledger: try openWriter())
            let facts = try await database.removalFacts()
            outcome = await offMain {
                service.remove(files, facts: facts, allowPartialCopies: allowPartialCopies, progress: { step in
                    Task { @MainActor in progress(step) }
                }, shouldStop: { stop.isRequested })
            }
        } catch {
            refusal.failure = .init(file: nil, message: LibraryStore.describe(error))
            return refusal
        }
        await reload()
        return outcome
    }

    /// Moves quarantined files back to where they were.
    func putBack(_ records: [RemovalRecord]) async -> LedgerOutcome {
        await ledgerWork(records) { service in service.putBack(records) }
    }

    /// What deleting these files for good would do. Looks at the disk; changes nothing.
    func purgePlan(_ records: [RemovalRecord], allowWithoutKeptCopy: Bool) async -> QuarantineService.PurgePlan {
        guard let database, let kept = try? await database.keptCopies(for: records) else {
            var plan = QuarantineService.PurgePlan()
            plan.skipped = records.map { .init(record: $0, reason: "The database could not be read.") }
            return plan
        }
        return await offMain {
            QuarantineService(ledger: NoLedger()).purgePlan(records, kept: kept, allowWithoutKeptCopy: allowWithoutKeptCopy)
        }
    }

    /// Deletes quarantined files for good.
    func purge(_ records: [RemovalRecord], allowWithoutKeptCopy: Bool) async -> LedgerOutcome {
        guard let database, let kept = try? await database.keptCopies(for: records) else {
            var outcome = LedgerOutcome()
            outcome.failure = "The database could not be read."
            outcome.notAttempted = records
            return outcome
        }
        return await ledgerWork(records) { service in service.purge(records, kept: kept, allowWithoutKeptCopy: allowWithoutKeptCopy) }
    }

    private func ledgerWork(_ records: [RemovalRecord], _ work: @escaping (QuarantineService) -> LedgerOutcome) async -> LedgerOutcome {
        var refusal = LedgerOutcome()
        refusal.notAttempted = records
        guard canDecide, !fileWorkRunning else {
            refusal.failure = readOnly ? "The database is open read-only." : "The library is not ready."
            return refusal
        }
        fileWorkRunning = true
        defer { fileWorkRunning = false }
        let outcome: LedgerOutcome
        do {
            let service = QuarantineService(ledger: try openWriter())
            outcome = await offMain { work(service) }
        } catch {
            refusal.failure = LibraryStore.describe(error)
            return refusal
        }
        await reload()
        return outcome
    }

    /// Compares the quarantine folder with the ledger: files without a record, records without a
    /// file. Looks at the disk; changes nothing.
    func scanQuarantine() async -> QuarantineScan {
        let root = overview.root
        let recorded = removals.quarantined
        return await offMain { QuarantineService(ledger: NoLedger()).scan(root: root, recorded: recorded) }
    }

    func putBackOrphans(_ orphans: [QuarantineOrphan]) async -> OrphanOutcome {
        var refusal = OrphanOutcome()
        refusal.notAttempted = orphans
        guard canDecide, !fileWorkRunning else {
            refusal.failure = readOnly ? "The database is open read-only." : "The library is not ready."
            return refusal
        }
        fileWorkRunning = true
        defer { fileWorkRunning = false }
        let outcome: OrphanOutcome
        do {
            let service = QuarantineService(ledger: try openWriter())
            outcome = await offMain { service.putBackOrphans(orphans) }
        } catch {
            refusal.failure = LibraryStore.describe(error)
            return refusal
        }
        await reload()
        return outcome
    }

    // MARK: Derived

    struct KindCount: Identifiable, Equatable {
        var kind: String
        var count: Int
        var id: String { kind }
    }

    /// Kinds present in the data, known kinds first, with the number of open groups of each.
    var kindCounts: [KindCount] {
        var counts: [String: Int] = [:]
        for group in groups { counts[group.kind, default: 0] += 0 }
        for group in openGroups { counts[group.kind, default: 0] += 1 }
        let known = GroupKind.allCases.map(\.rawValue)
        let extra = counts.keys.filter { !known.contains($0) }.sorted()
        return (known + extra).map { KindCount(kind: $0, count: counts[$0] ?? 0) }
    }
}
