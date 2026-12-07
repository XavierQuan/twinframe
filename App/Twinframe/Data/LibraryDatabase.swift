import Foundation
import GRDB

/// Read access to the engine's database.
///
/// The connection is opened read-only (`SQLITE_OPEN_READONLY`), so nothing in this class can
/// change the database. The only writes the app makes go through `LibraryWriter`.
/// Another process writes to the database while the app runs, so callers poll.
final class LibraryDatabase {
    let path: String
    private let reader: DatabaseQueue
    /// The file is read as it stands, without its write-ahead log, because no program has it open
    /// (see `init`). The store opens it again the normal way as soon as someone does.
    let isStatic: Bool
    /// Which file on disk this connection has open. A connection keeps reading and writing the
    /// file it opened even after another file has taken its place at the path.
    let identity: FileIdentity?

    struct FileIdentity: Equatable {
        var device: UInt64
        var inode: UInt64
    }

    /// The file that is at the path now; nil when nothing is there.
    static func identity(of path: String) -> FileIdentity? {
        var st = stat()
        guard stat(path, &st) == 0 else { return nil }
        return FileIdentity(device: UInt64(UInt32(bitPattern: st.st_dev)), inode: UInt64(st.st_ino))
    }

    /// - Parameter makeWritable: opens the app's own writing connection. Given when the app may
    ///   write; nil keeps every connection read-only.
    ///
    /// The engine's database is in WAL mode. The system's SQLite cannot open such a database
    /// read-only while no program has it open, because a read-only connection may not create the
    /// log's index file. Two ways out: with `makeWritable`, the app's writing connection is opened
    /// first, which creates the index and keeps it for as long as the app runs. Without it, the
    /// file is opened as immutable: with nobody else connected, nothing is in the log to be missed.
    init(path: String, makeWritable: (() throws -> Void)? = nil) throws {
        self.path = path
        guard FileManager.default.fileExists(atPath: path) else {
            throw LibraryError.notFound(path)
        }
        identity = LibraryDatabase.identity(of: path)
        var config = Configuration()
        config.readonly = true
        config.label = "Twinframe.reader"
        config.busyMode = .timeout(5)
        do {
            reader = try DatabaseQueue(path: path, configuration: config)
            isStatic = false
        } catch let error as DatabaseError where error.resultCode == .SQLITE_CANTOPEN && !LibraryDatabase.inUse(path) {
            if let makeWritable {
                try makeWritable()
                reader = try DatabaseQueue(path: path, configuration: config)
                isStatic = false
            } else {
                guard let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { throw error }
                do {
                    reader = try DatabaseQueue(path: "file:\(encoded)?immutable=1", configuration: config)
                } catch {
                    throw LibraryError.notOpenable(path)
                }
                isStatic = true
            }
        }
    }

    /// Some program has the database open: its write-ahead log's index file is there.
    static func inUse(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: path + "-shm")
    }

    // MARK: Polling

    struct PollRequest {
        var lastDataVersion: Int64?
        var lastGroupSignature: String?
        var now: Date
    }

    struct PollResult {
        var dataVersion: Int64
        var overview: OverviewStats
        /// nil when the database has not changed since the previous poll.
        var progress: [ProgressPoint]?
        var activity: [LogEvent]?
        var decisions: [Int64: Decision]?
        var removal: RemovalTotals?
        var removals: RemovalSnapshot?
        var reviewCount: Int?
        var groupSignature: String?
        /// nil when groups, members and pairs are unchanged.
        var groups: [GroupSummary]?
    }

    func poll(_ request: PollRequest) async throws -> PollResult {
        try await reader.read { db in
            let version = try Int64.fetchOne(db, sql: "PRAGMA data_version") ?? 0
            var result = PollResult(dataVersion: version, overview: try Self.overview(db, now: request.now))
            guard version != request.lastDataVersion else { return result }
            result.progress = Self.attempt { try Self.progress(db) } ?? []
            result.activity = Self.attempt { try Self.activity(db) } ?? []
            // The app's own tables may be missing in a database made by an older engine.
            let tables = Self.attempt { try Self.tables(db) } ?? []
            let decisions = Self.attempt { try Self.decisions(db, tables: tables) } ?? [:]
            result.decisions = decisions
            result.removal = Self.attempt { try Self.removalTotals(db, tables: tables) } ?? RemovalTotals()
            result.removals = Self.attempt { try Self.removalSnapshot(db, tables: tables) } ?? RemovalSnapshot()
            result.reviewCount = Self.attempt { try Self.reviewCount(db, tables: tables) } ?? 0
            let signature = Self.attempt { try Self.groupSignature(db) } ?? ""
            result.groupSignature = signature
            if signature != request.lastGroupSignature {
                result.groups = Self.attempt { try Self.groups(db) } ?? []
            }
            return result
        }
    }

    /// A table the matcher has not created yet must not blank the rest of the app.
    private static func attempt<T>(_ body: () throws -> T) -> T? {
        do { return try body() } catch { return nil }
    }

    // MARK: Overview

    private static func overview(_ db: Database, now: Date) throws -> OverviewStats {
        var stats = OverviewStats()
        for row in try Row.fetchAll(db, sql: "SELECT key, value FROM meta") {
            if let key: String = row["key"], let value: String = row["value"] { stats.meta[key] = value }
        }
        for row in try Row.fetchAll(db, sql: """
            SELECT status, COUNT(*) AS n, COALESCE(SUM(size), 0) AS bytes, COALESCE(SUM(duration), 0) AS seconds
            FROM files GROUP BY status
            """) {
            stats.byStatus[row["status"] ?? "pending"] = StatusCount(files: row["n"], bytes: row["bytes"], seconds: row["seconds"])
        }
        stats.warnings = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM files WHERE status = 'done' AND error IS NOT NULL") ?? 0
        stats.topErrors = try Row.fetchAll(db, sql: """
            SELECT error, COUNT(*) AS n FROM files WHERE status = 'failed' AND error IS NOT NULL
            GROUP BY error ORDER BY n DESC, error LIMIT 5
            """).map { OverviewStats.ErrorCount(message: $0["error"] ?? "", count: $0["n"]) }

        // Current rate: completions over the last few minutes. The window widens when few files
        // finished (large files take minutes each), and never reaches back before this scan started.
        let nowSeconds = now.timeIntervalSince1970
        let started = stats.meta["scan_started_at"].flatMap { Double($0) } ?? 0
        for minutes in [5.0, 15, 30, 60] {
            let from = max(nowSeconds - minutes * 60, started)
            let window = nowSeconds - from
            guard window > 0 else { break }
            let row = try Row.fetchOne(db, sql: """
                SELECT COUNT(*) AS n, COALESCE(SUM(size), 0) AS bytes, COALESCE(SUM(duration), 0) AS seconds
                FROM files WHERE status IN ('done', 'failed') AND finished_at >= ? AND finished_at <= ?
                """, arguments: [from, nowSeconds + 5])
            stats.rateWindow = window
            stats.rateFiles = row?["n"] ?? 0
            stats.rateBytes = row?["bytes"] ?? 0
            stats.rateVideoSeconds = row?["seconds"] ?? 0
            if stats.rateFiles >= 12 || from <= started { break }
        }

        // Work left for the running scan. The engine claims pending files up to scan_max_size, plus
        // likely duplicates (priority 90 and above) up to a larger limit. That larger limit is not
        // in `meta`; 6000 MB is the engine's default (lab/dupelim/scan.py, --max-priority-size-mb).
        let maxSize = stats.meta["scan_max_size"].flatMap { Double($0) }
        let maxPrioritySize = stats.meta["scan_max_priority_size"].flatMap { Double($0) } ?? 6_000_000_000
        let minPriority = stats.meta["scan_min_priority"].flatMap { Double($0) } ?? 0
        let claimRow: Row?
        if let maxSize, maxSize > 0 || minPriority > 0 {
            stats.claimLimited = true
            let claim = "attempts < 2 AND priority >= ? AND (size <= ? OR (priority >= 90 AND size <= ?))"
            let limits: StatementArguments = [minPriority, maxSize, max(maxSize, maxPrioritySize)]
            claimRow = try Row.fetchOne(db, sql: """
                SELECT COUNT(*) AS n, COALESCE(SUM(size), 0) AS bytes FROM files WHERE status = 'pending' AND \(claim)
                """, arguments: limits)
            // `sampled_at` exists only once the sampler has run.
            if let row = attempt({ try Row.fetchOne(db, sql: """
                SELECT COUNT(*) AS n, COALESCE(SUM(size), 0) AS bytes FROM files
                WHERE status = 'pending' AND sampled_at IS NOT NULL AND NOT (\(claim))
                """, arguments: limits) }) ?? nil {
                stats.sampledLaterFiles = row["n"]
                stats.sampledLaterBytes = row["bytes"]
            }
        } else {
            claimRow = try Row.fetchOne(db, sql: """
                SELECT COUNT(*) AS n, COALESCE(SUM(size), 0) AS bytes FROM files WHERE status = 'pending' AND attempts < 2
                """)
        }
        stats.claimableFiles = claimRow?["n"] ?? 0
        stats.claimableBytes = claimRow?["bytes"] ?? 0

        if let rows = attempt({ try Row.fetchAll(db, sql: """
            SELECT kind, COUNT(*) AS n, COALESCE(SUM(n_files), 0) AS files, COALESCE(SUM(total_size), 0) AS total,
                   COALESCE(SUM(reclaimable), 0) AS reclaimable
            FROM groups GROUP BY kind
            """) }) {
            stats.kinds = rows.map {
                KindStats(kind: $0["kind"] ?? "", groups: $0["n"], files: $0["files"], totalSize: $0["total"], reclaimable: $0["reclaimable"])
            }.sorted { (GroupKind(rawValue: $0.kind)?.rank ?? 99, $0.kind) < (GroupKind(rawValue: $1.kind)?.rank ?? 99, $1.kind) }
        }
        stats.filesInGroups = attempt { try Int.fetchOne(db, sql: "SELECT COUNT(DISTINCT file_id) FROM group_members") ?? 0 } ?? 0
        return stats
    }

    /// Cumulative totals of analysed files over time, in at most a few hundred steps.
    private static func progress(_ db: Database) throws -> [ProgressPoint] {
        guard let range = try Row.fetchOne(db, sql: """
            SELECT MIN(finished_at) AS t0, MAX(finished_at) AS t1 FROM files WHERE status = 'done' AND finished_at IS NOT NULL
            """), let t0: Double = range["t0"], let t1: Double = range["t1"] else { return [] }
        let bucket = max(60.0, ((t1 - t0) / 240 / 60).rounded(.up) * 60)
        let rows = try Row.fetchAll(db, sql: """
            SELECT CAST(finished_at / ? AS INTEGER) AS bucket, COUNT(*) AS n, COALESCE(SUM(size), 0) AS bytes,
                   COALESCE(SUM(duration), 0) AS seconds
            FROM files WHERE status = 'done' AND finished_at IS NOT NULL
            GROUP BY bucket ORDER BY bucket
            """, arguments: [bucket])
        var points: [ProgressPoint] = []
        var files = 0
        var bytes: Int64 = 0
        var seconds = 0.0
        if let first = rows.first {
            let index: Int64 = first["bucket"]
            points.append(ProgressPoint(time: Date(timeIntervalSince1970: Double(index) * bucket), files: 0, bytes: 0, videoSeconds: 0))
        }
        for row in rows {
            let index: Int64 = row["bucket"]
            files += row["n"] as Int
            bytes += row["bytes"] as Int64
            seconds += row["seconds"] as Double
            // A bucket's total is reached at the end of the bucket.
            let end = min(Double(index + 1) * bucket, t1)
            points.append(ProgressPoint(time: Date(timeIntervalSince1970: end), files: files, bytes: bytes, videoSeconds: seconds))
        }
        return points
    }

    private static func activity(_ db: Database) throws -> [LogEvent] {
        try Row.fetchAll(db, sql: "SELECT rowid AS id, ts, event, detail FROM run_log ORDER BY ts DESC, rowid DESC LIMIT 2000").map {
            LogEvent(id: $0["id"], time: Date(timeIntervalSince1970: $0["ts"] ?? 0), event: $0["event"] ?? "", detail: $0["detail"] ?? "")
        }
    }

    // MARK: Decisions

    static func tables(_ db: Database) throws -> Set<String> {
        try String.fetchSet(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table'")
    }

    /// SQL condition that is true for a file that is in the quarantine folder or deleted from it.
    static func removedCondition(_ column: String, tables: Set<String>) -> String {
        tables.contains("removals") ? "\(column) IN (SELECT file_id FROM removals WHERE restored_at IS NULL)" : "0"
    }

    /// Decisions on files that are still in the library. A removed file has no pending decision.
    private static func decisions(_ db: Database, tables: Set<String>) throws -> [Int64: Decision] {
        var result: [Int64: Decision] = [:]
        for row in try Row.fetchAll(db, sql: """
            SELECT file_id, decision FROM decisions WHERE NOT \(removedCondition("file_id", tables: tables))
            """) {
            if let decision = Decision(rawValue: row["decision"] ?? "") { result[row["file_id"]] = decision }
        }
        return result
    }

    private static func removalTotals(_ db: Database, tables: Set<String>) throws -> RemovalTotals {
        var totals = RemovalTotals()
        for row in try Row.fetchAll(db, sql: """
            SELECT d.decision, COUNT(*) AS n, COALESCE(SUM(f.size), 0) AS bytes
            FROM decisions d LEFT JOIN files f ON f.id = d.file_id
            WHERE NOT \(removedCondition("d.file_id", tables: tables))
            GROUP BY d.decision
            """) {
            switch row["decision"] as String? {
            case "remove":
                totals.files = row["n"]
                totals.bytes = row["bytes"]
            case "keep":
                totals.kept = row["n"]
            default:
                break
            }
        }
        return totals
    }

    // MARK: Removals

    private static let removalColumns = """
        r.file_id, r.original_path, r.quarantine_path, r.size, r.kept_file_id, r.removed_at, r.restored_at, r.purged_at, \
        k.name AS kept_name, k.path AS kept_path
        """

    private static func removalRecord(_ row: Row) -> RemovalRecord {
        func date(_ column: String) -> Date? {
            (row[column] as Double?).map { Date(timeIntervalSince1970: $0) }
        }
        return RemovalRecord(fileID: row["file_id"], originalPath: row["original_path"] ?? "", quarantinePath: row["quarantine_path"] ?? "",
                             size: row["size"] ?? 0, keptFileID: row["kept_file_id"], removedAt: date("removed_at") ?? Date(timeIntervalSince1970: 0),
                             restoredAt: date("restored_at"), purgedAt: date("purged_at"), keptName: row["kept_name"], keptPath: row["kept_path"])
    }

    private static func removalSnapshot(_ db: Database, tables: Set<String>) throws -> RemovalSnapshot {
        var snapshot = RemovalSnapshot()
        guard tables.contains("removals") else { return snapshot }
        snapshot.quarantined = try Row.fetchAll(db, sql: """
            SELECT \(removalColumns) FROM removals r LEFT JOIN files k ON k.id = r.kept_file_id
            WHERE r.restored_at IS NULL AND r.purged_at IS NULL
            ORDER BY r.removed_at DESC, r.original_path
            """).map(removalRecord)
        for record in snapshot.quarantined { snapshot.states[record.fileID] = .quarantined }
        for id in try Int64.fetchAll(db, sql: "SELECT file_id FROM removals WHERE restored_at IS NULL AND purged_at IS NOT NULL") {
            snapshot.states[id] = .purged
        }
        if let row = try Row.fetchOne(db, sql: "SELECT COUNT(*) AS n, COALESCE(SUM(size), 0) AS bytes FROM removals WHERE purged_at IS NOT NULL") {
            snapshot.purgedFiles = row["n"]
            snapshot.purgedBytes = row["bytes"]
        }
        if tables.contains("files") {
            snapshot.lostKeptCopies = try lostKeptCopies(db)
        }
        return snapshot
    }

    /// Removed files whose kept copy the engine's last listing marked `missing`. The kept copy is followed along
    /// the ledger: when it was itself removed later, the copy kept for it counts. A copy that was moved or renamed
    /// inside the library keeps its row and is not missing, so only copies that left the library are reported.
    static func lostKeptCopies(_ db: Database) throws -> [LostKeptCopy] {
        let rows = try Row.fetchAll(db, sql: "SELECT file_id, original_path, size, kept_file_id, purged_at FROM removals WHERE restored_at IS NULL")
        var keptOf: [Int64: Int64?] = [:]
        for row in rows { keptOf[row["file_id"]] = row["kept_file_id"] as Int64? }
        var resolved: [(row: Row, kept: Int64)] = []
        for row in rows {
            var current: Int64? = row["kept_file_id"]
            var steps = 0
            while let id = current, let next = keptOf[id], steps < 50 {
                current = next
                steps += 1
            }
            if let current, keptOf[current] == nil { resolved.append((row, current)) }
        }
        var gone: [Int64: (name: String, path: String)] = [:]
        let ids = Array(Set(resolved.map(\.kept)))
        for chunk in stride(from: 0, to: ids.count, by: 500).map({ Array(ids[$0..<min($0 + 500, ids.count)]) }) {
            let list = chunk.map(String.init).joined(separator: ",")
            for row in try Row.fetchAll(db, sql: "SELECT id, name, path FROM files WHERE status = 'missing' AND id IN (\(list))") {
                gone[row["id"]] = (row["name"] ?? "", row["path"] ?? "")
            }
        }
        return resolved.compactMap { entry -> LostKeptCopy? in
            guard let kept = gone[entry.kept] else { return nil }
            return LostKeptCopy(fileID: entry.row["file_id"], originalPath: entry.row["original_path"] ?? "", size: entry.row["size"] ?? 0,
                                purged: (entry.row["purged_at"] as Double?) != nil, keptFileID: entry.kept, keptName: kept.name, keptPath: kept.path)
        }
        .sorted { ($0.originalPath, $0.fileID) < ($1.originalPath, $1.fileID) }
    }

    /// What the removal planner needs: the marked files, and every group that holds one of them.
    func removalFacts() async throws -> RemovalFacts {
        try await reader.read { db in
            let tables = try Self.tables(db)
            let root = try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = 'root'")
            var removed: Set<Int64> = []
            if tables.contains("removals") {
                removed = try Int64.fetchSet(db, sql: "SELECT file_id FROM removals WHERE restored_at IS NULL")
            }
            func file(_ row: Row) -> PlanFile {
                PlanFile(id: row["file_id"], path: row["path"] ?? "", relPath: row["rel_path"] ?? "", name: row["name"] ?? "", size: row["size"] ?? 0,
                         duration: row["duration"])
            }
            let marked = try Row.fetchAll(db, sql: """
                SELECT f.id AS file_id, f.path, f.rel_path, f.name, f.size, f.duration FROM decisions d JOIN files f ON f.id = d.file_id
                WHERE d.decision = 'remove' ORDER BY f.rel_path COLLATE NOCASE, f.id
                """).map(file).filter { !removed.contains($0.id) }
            var facts = RemovalFacts(root: root, marked: marked, removedIDs: removed, groups: [:])
            guard !marked.isEmpty, tables.contains("groups"), tables.contains("group_members") else { return facts }
            let rows = try Row.fetchAll(db, sql: """
                SELECT g.id AS group_id, g.kind, g.confidence, g.keeper, m.file_id, m.role, m.rank,
                       f.path, f.rel_path, f.name, f.size, f.duration, d.decision
                FROM groups g
                JOIN group_members m ON m.group_id = g.id
                JOIN files f ON f.id = m.file_id
                LEFT JOIN decisions d ON d.file_id = m.file_id
                WHERE g.id IN (SELECT gm.group_id FROM group_members gm JOIN decisions dd ON dd.file_id = gm.file_id WHERE dd.decision = 'remove')
                ORDER BY g.id, COALESCE(m.rank, 1000000), m.file_id
                """)
            var groups: [PlanGroup] = []
            for row in rows {
                let groupID: Int64 = row["group_id"]
                if groups.last?.id != groupID {
                    groups.append(PlanGroup(id: groupID, kind: row["kind"] ?? "", confidence: row["confidence"], keeper: row["keeper"], members: []))
                }
                let member = file(row)
                groups[groups.count - 1].members.append(PlanMember(
                    file: member, role: row["role"], rank: row["rank"],
                    decision: Decision(rawValue: row["decision"] ?? ""), removed: removed.contains(member.id)))
            }
            let markedIDs = Set(marked.map(\.id))
            for group in groups {
                for member in group.members where markedIDs.contains(member.file.id) {
                    facts.groups[member.file.id, default: []].append(group)
                }
            }
            return facts
        }
    }

    /// For each removed file, the copy that has to be on disk before it may be deleted for good:
    /// the file recorded as kept, or, when that one was removed later, the copy kept for it.
    func keptCopies(for records: [RemovalRecord]) async throws -> [Int64: KeptCopy] {
        try await reader.read { db in
            guard try Self.tables(db).contains("removals") else { return [:] }
            var removedKeeps: [Int64: Int64?] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT file_id, kept_file_id FROM removals WHERE restored_at IS NULL") {
                removedKeeps[row["file_id"]] = row["kept_file_id"] as Int64?
            }
            var resolved: [Int64: Int64] = [:]
            for record in records {
                var current = record.keptFileID
                var steps = 0
                while let id = current, let next = removedKeeps[id], steps < 50 {
                    current = next
                    steps += 1
                }
                if let current, removedKeeps[current] == nil { resolved[record.fileID] = current }
            }
            var files: [Int64: PlanFile] = [:]
            let ids = Array(Set(resolved.values))
            for chunk in stride(from: 0, to: ids.count, by: 500).map({ Array(ids[$0..<min($0 + 500, ids.count)]) }) {
                let list = chunk.map(String.init).joined(separator: ",")
                for row in try Row.fetchAll(db, sql: "SELECT id, path, rel_path, name, size FROM files WHERE id IN (\(list))") {
                    let id: Int64 = row["id"]
                    files[id] = PlanFile(id: id, path: row["path"] ?? "", relPath: row["rel_path"] ?? "", name: row["name"] ?? "", size: row["size"] ?? 0)
                }
            }
            var result: [Int64: KeptCopy] = [:]
            for (fileID, keptID) in resolved {
                if let file = files[keptID] { result[fileID] = KeptCopy(file: file) }
            }
            return result
        }
    }

    // MARK: Review queue

    /// Pairs that wait for the user's verdict: confidence from 0.5 up to but not including 0.7, not
    /// hash-identical, without a verdict, and with neither file removed.
    static func reviewCondition(tables: Set<String>) -> String {
        var parts = ["p.confidence >= 0.5", "p.confidence < 0.7", "p.exact = 0"]
        if tables.contains("verdicts") { parts.append("NOT EXISTS (SELECT 1 FROM verdicts v WHERE v.a = p.a AND v.b = p.b)") }
        parts.append("NOT \(removedCondition("p.a", tables: tables))")
        parts.append("NOT \(removedCondition("p.b", tables: tables))")
        return parts.joined(separator: " AND ")
    }

    private static func reviewCount(_ db: Database, tables: Set<String>) throws -> Int {
        guard tables.contains("pairs") else { return 0 }
        return try Int.fetchOne(db, sql: """
            SELECT COUNT(*) FROM pairs p JOIN files fa ON fa.id = p.a JOIN files fb ON fb.id = p.b
            WHERE \(reviewCondition(tables: tables))
            """) ?? 0
    }

    struct ReviewData {
        var items: [ReviewItem] = []
        /// Pairs waiting in all; `items` holds at most `ReviewItem.pageSize` of them.
        var total = 0
        var verdicts: [VerdictRecord] = []
        /// Verdicts given or withdrawn since the matcher last ran.
        var pendingChanges = 0
    }

    /// The review queue, largest files first, and the verdicts given so far.
    func review() async throws -> ReviewData {
        try await reader.read { db in
            var data = ReviewData()
            let tables = try Self.tables(db)
            guard tables.contains("pairs") else { return data }
            data.total = try Self.reviewCount(db, tables: tables)
            let pairs = try Row.fetchAll(db, sql: """
                SELECT p.* FROM pairs p JOIN files fa ON fa.id = p.a JOIN files fb ON fb.id = p.b
                WHERE \(Self.reviewCondition(tables: tables))
                ORDER BY MIN(fa.size, fb.size) DESC, p.a, p.b LIMIT \(ReviewItem.pageSize)
                """).map(PairRecord.init(row:))
            let files = try Self.files(db, ids: pairs.flatMap { [$0.a, $0.b] })
            data.items = pairs.compactMap { pair in
                guard let a = files[pair.a], let b = files[pair.b] else { return nil }
                return ReviewItem(pair: pair, a: a, b: b)
            }
            guard tables.contains("verdicts") else { return data }
            let matched = try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = 'match_updated_at'").flatMap { Double($0) } ?? 0
            data.verdicts = try Row.fetchAll(db, sql: """
                SELECT v.a, v.b, v.verdict, v.decided_at, fa.name AS name_a, fb.name AS name_b
                FROM verdicts v LEFT JOIN files fa ON fa.id = v.a LEFT JOIN files fb ON fb.id = v.b
                ORDER BY v.decided_at DESC, v.a, v.b LIMIT 500
                """).map { row in
                let decided: Double = row["decided_at"] ?? 0
                let a: Int64 = row["a"], b: Int64 = row["b"]
                return VerdictRecord(a: a, b: b, verdict: row["verdict"] ?? "", decidedAt: Date(timeIntervalSince1970: decided),
                                     nameA: row["name_a"] ?? "File \(a)", nameB: row["name_b"] ?? "File \(b)", pending: decided > matched)
            }
            // A withdrawn verdict leaves no row; the log line it wrote still tells.
            let given = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM verdicts WHERE decided_at > ?", arguments: [matched]) ?? 0
            let logged = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM run_log WHERE event = 'verdict' AND ts > ?", arguments: [matched]) ?? 0
            data.pendingChanges = max(given, logged)
            return data
        }
    }

    private static func files(_ db: Database, ids: [Int64]) throws -> [Int64: FileRecord] {
        var result: [Int64: FileRecord] = [:]
        let unique = Array(Set(ids))
        for start in stride(from: 0, to: unique.count, by: 500) {
            let list = unique[start..<min(start + 500, unique.count)].map(String.init).joined(separator: ",")
            for row in try Row.fetchAll(db, sql: "SELECT \(FileRecord.columns) FROM files WHERE files.id IN (\(list))") {
                let file = FileRecord(row: row)
                result[file.id] = file
            }
        }
        return result
    }

    /// Two files with their thumbnails and the pair between them, in the shape the alignment code takes.
    func pairDetail(a: Int64, b: Int64) async throws -> GroupDetailData {
        try await reader.read { db in
            let files = try Self.files(db, ids: [a, b])
            var members = [a, b].compactMap { files[$0] }.map {
                GroupMember(file: $0, role: nil, rank: nil, qualityScore: nil, note: nil, frames: nil)
            }
            for row in try Row.fetchAll(db, sql: """
                SELECT file_id, n, width, height, pts, quality, offsets, pack_path FROM frames WHERE file_id IN (?, ?)
                """, arguments: [a, b]) {
                if let index = FrameIndex(row: row), let i = members.firstIndex(where: { $0.id == index.fileID }) { members[i].frames = index }
            }
            let pairs = Self.attempt {
                try Row.fetchAll(db, sql: "SELECT * FROM pairs WHERE a = ? AND b = ?", arguments: [min(a, b), max(a, b)]).map(PairRecord.init(row:))
            } ?? []
            return GroupDetailData(members: members, pairs: pairs)
        }
    }

    // MARK: Groups

    /// Changes whenever the matcher rewrites groups, members or pairs.
    private static func groupSignature(_ db: Database) throws -> String {
        let groups = try Row.fetchOne(db, sql: """
            SELECT COUNT(*) AS n, COALESCE(MAX(id), 0) AS top, COALESCE(SUM(n_files), 0) AS files,
                   COALESCE(SUM(reclaimable), 0) AS bytes, COALESCE(SUM(keeper), 0) AS keepers,
                   COALESCE(SUM(confidence), 0) AS confidence
            FROM groups
            """)
        let members = try Row.fetchOne(db, sql: "SELECT COUNT(*) AS n, COALESCE(SUM(file_id), 0) AS s FROM group_members")
        let pairs = try Row.fetchOne(db, sql: "SELECT COUNT(*) AS n, COALESCE(MAX(id), 0) AS top, COALESCE(SUM(confidence), 0) AS c FROM pairs")
        let updated = try String.fetchOne(db, sql: "SELECT value FROM meta WHERE key = 'match_updated_at'") ?? ""
        func text(_ row: Row?) -> String {
            guard let row else { return "-" }
            return row.map { "\($0.1)" }.joined(separator: ",")
        }
        return [text(groups), text(members), text(pairs), updated].joined(separator: "|")
    }

    private static func groups(_ db: Database) throws -> [GroupSummary] {
        var members: [Int64: [GroupMemberName]] = [:]
        let memberRows = try Row.fetchCursor(db, sql: """
            SELECT m.group_id, m.file_id, m.role, f.name, f.rel_path, f.size
            FROM group_members m LEFT JOIN files f ON f.id = m.file_id
            ORDER BY m.group_id, COALESCE(m.rank, 1000000), m.file_id
            """)
        while let row = try memberRows.next() {
            let fileID: Int64 = row["file_id"]
            members[row["group_id"], default: []].append(
                GroupMemberName(fileID: fileID, name: row["name"] ?? "File \(fileID)", relPath: row["rel_path"] ?? "",
                                size: row["size"] ?? 0, role: row["role"]))
        }
        return try Row.fetchAll(db, sql: """
            SELECT id, kind, n_files, total_size, reclaimable, keeper, confidence, signals, summary_json FROM groups ORDER BY id
            """).map { row in
            let id: Int64 = row["id"]
            let signals = (row["signals"] as String? ?? "")
                .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.filter { !$0.isEmpty }
            let summary = Self.summary(from: row["summary_json"])
            return GroupSummary(
                id: id, kind: row["kind"] ?? "", nFiles: row["n_files"] ?? 0, totalSize: row["total_size"] ?? 0,
                reclaimable: row["reclaimable"] ?? 0, keeper: row["keeper"], confidence: row["confidence"],
                signals: signals, reason: summary.reason, potentialReclaimable: summary.potential, members: members[id] ?? [])
        }
    }

    private static func summary(from json: String?) -> (reason: String?, potential: Int64?) {
        guard let json, let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return (nil, nil) }
        let reason = (object["reason"] as? String).flatMap { $0.isEmpty ? nil : $0.capitalizedFirst }
        let potential = (object["potential_reclaimable"] as? NSNumber)?.int64Value
        return (reason, potential)
    }

    struct GroupDetailData {
        var members: [GroupMember]
        var pairs: [PairRecord]
    }

    func groupDetail(groupID: Int64) async throws -> GroupDetailData {
        try await reader.read { db in
            var members = try Row.fetchAll(db, sql: """
                SELECT \(FileRecord.columns), m.role, m.rank, m.quality_score, m.note
                FROM group_members m JOIN files ON files.id = m.file_id
                WHERE m.group_id = ?
                ORDER BY COALESCE(m.rank, 1000000), m.file_id
                """, arguments: [groupID]).map { row in
                GroupMember(file: FileRecord(row: row), role: row["role"], rank: row["rank"],
                            qualityScore: row["quality_score"], note: row["note"], frames: nil)
            }
            let ids = members.map(\.id)
            guard !ids.isEmpty else { return GroupDetailData(members: [], pairs: []) }
            let list = ids.map(String.init).joined(separator: ",")
            var frames: [Int64: FrameIndex] = [:]
            for row in try Row.fetchAll(db, sql: """
                SELECT file_id, n, width, height, pts, quality, offsets, pack_path FROM frames WHERE file_id IN (\(list))
                """) {
                if let index = FrameIndex(row: row) { frames[index.fileID] = index }
            }
            for i in members.indices { members[i].frames = frames[members[i].id] }
            let pairs = Self.attempt {
                try Row.fetchAll(db, sql: "SELECT * FROM pairs WHERE a IN (\(list)) AND b IN (\(list)) ORDER BY a, b")
                    .map(PairRecord.init(row:))
            } ?? []
            return GroupDetailData(members: members, pairs: pairs)
        }
    }

    // MARK: Thumbnails

    func frameIndex(fileID: Int64) async throws -> FrameIndex? {
        try await reader.read { db in
            try Row.fetchOne(db, sql: """
                SELECT file_id, n, width, height, pts, quality, offsets, pack_path FROM frames WHERE file_id = ?
                """, arguments: [fileID]).flatMap(FrameIndex.init(row:))
        }
    }

    // MARK: Files

    enum FileSort: String, CaseIterable {
        case name, folder, size, status, duration, resolution, codec, bitrate, fps, audio, error

        var sql: String {
            switch self {
            case .name: return "files.name COLLATE NOCASE"
            case .folder: return "files.rel_path COLLATE NOCASE"
            case .size: return "files.size"
            case .status: return "files.status"
            case .duration: return "files.duration"
            case .resolution: return "(COALESCE(files.width, 0) * COALESCE(files.height, 0))"
            case .codec: return "files.vcodec"
            case .bitrate: return "files.bitrate"
            case .fps: return "files.fps"
            case .audio: return "files.acodec"
            case .error: return "files.error"
            }
        }
    }

    struct FileQuery: Hashable {
        var status: String?
        var search = ""
        var sort = FileSort.name
        var ascending = true
        var limit = 500
    }

    struct FilePage {
        var rows: [FileRecord]
        var matching: Int
    }

    /// One page of the file list. Never loads the whole table.
    func files(_ query: FileQuery) async throws -> FilePage {
        try await reader.read { db in
            var conditions: [String] = []
            var arguments: [DatabaseValueConvertible] = []
            if let status = query.status {
                conditions.append("files.status = ?")
                arguments.append(status)
            }
            let needle = query.search.trimmingCharacters(in: .whitespaces)
            if !needle.isEmpty {
                let escaped = needle
                    .replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "%", with: "\\%")
                    .replacingOccurrences(of: "_", with: "\\_")
                conditions.append("(files.name LIKE ? ESCAPE '\\' OR files.rel_path LIKE ? ESCAPE '\\')")
                arguments.append("%\(escaped)%")
                arguments.append("%\(escaped)%")
            }
            let filter = conditions.isEmpty ? "" : "WHERE " + conditions.joined(separator: " AND ")
            let matching = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM files \(filter)", arguments: StatementArguments(arguments)) ?? 0
            let direction = query.ascending ? "ASC" : "DESC"
            // Rows without a value sort last in either direction.
            let order = "(\(query.sort.sql) IS NULL), \(query.sort.sql) \(direction), files.id"
            let rows = try Row.fetchAll(db, sql: """
                SELECT \(FileRecord.columns) FROM files \(filter) ORDER BY \(order) LIMIT ?
                """, arguments: StatementArguments(arguments + [query.limit])).map(FileRecord.init(row:))
            return FilePage(rows: rows, matching: matching)
        }
    }
}

enum LibraryError: LocalizedError {
    case notFound(String)
    case notOpenable(String)
    case readOnly
    case liveDatabase

    var errorDescription: String? {
        switch self {
        case .notFound(let path): return "No database at \(path)"
        case .notOpenable(let path):
            return "The database at \(path) cannot be opened read-only while no other program has it open. Start the app without --read-only, or start a scan."
        case .readOnly: return "The database is open read-only."
        case .liveDatabase: return "Refused: this option is not allowed on the live database."
        }
    }
}
