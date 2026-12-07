import Foundation
import GRDB

/// The only code in the app that writes to the database.
///
/// It writes to the tables the data contract gives the app (`decisions`, `removals`, `verdicts`)
/// and appends lines to `run_log`. Nothing else: no file row, pair or group is ever changed here.
final class LibraryWriter: QuarantineLedger {
    private let writer: DatabaseQueue
    private let lock = NSLock()
    private var tablesChecked = false

    init(path: String) throws {
        var config = Configuration()
        config.label = "Twinframe.writer"
        // The engine may hold the write lock for a while when the matcher stores its results.
        config.busyMode = .timeout(60)
        writer = try DatabaseQueue(path: path, configuration: config)
    }

    /// The app's two tables, exactly as the engine declares them (lab/dupelim/db.py). A database
    /// made before they existed gets them on the app's first write.
    static let appTables = """
        CREATE TABLE IF NOT EXISTS removals (
            file_id INTEGER PRIMARY KEY,
            original_path TEXT NOT NULL,
            quarantine_path TEXT NOT NULL,
            size INTEGER NOT NULL,
            kept_file_id INTEGER,
            removed_at REAL NOT NULL,
            restored_at REAL,
            purged_at REAL
        );
        CREATE TABLE IF NOT EXISTS verdicts (
            a INTEGER NOT NULL,
            b INTEGER NOT NULL,
            verdict TEXT NOT NULL,
            decided_at REAL NOT NULL,
            PRIMARY KEY (a, b)
        );
        """

    private func ensureTables() throws {
        if lock.withLock({ tablesChecked }) { return }
        try writer.writeWithoutTransaction { db in
            let present = try String.fetchSet(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table' AND name IN ('removals', 'verdicts')")
            if present.count < 2 { try db.execute(sql: LibraryWriter.appTables) }
        }
        lock.withLock { tablesChecked = true }
    }

    // MARK: Decisions

    /// Stores `decision` for every file, or clears the stored decision when it is nil.
    func setDecision(_ decision: Decision?, for fileIDs: [Int64], at date: Date = Date()) async throws {
        guard !fileIDs.isEmpty else { return }
        try await writer.write { db in
            for id in fileIDs {
                if let decision {
                    try db.execute(sql: """
                        INSERT INTO decisions(file_id, decision, decided_at) VALUES(?, ?, ?)
                        ON CONFLICT(file_id) DO UPDATE SET decision = excluded.decision, decided_at = excluded.decided_at
                        """, arguments: [id, decision.rawValue, date.timeIntervalSince1970])
                } else {
                    try db.execute(sql: "DELETE FROM decisions WHERE file_id = ?", arguments: [id])
                }
            }
        }
    }

    // MARK: Verdicts

    /// Stores the user's verdict on a pair, or withdraws it when `verdict` is nil. Either way one
    /// `verdict` line goes to the log.
    func setVerdict(_ verdict: Verdict?, for pair: PairKey, detail: String, at date: Date = Date()) async throws {
        try ensureTables()
        try await writer.write { db in
            if let verdict {
                try db.execute(sql: """
                    INSERT INTO verdicts(a, b, verdict, decided_at) VALUES(?, ?, ?, ?)
                    ON CONFLICT(a, b) DO UPDATE SET verdict = excluded.verdict, decided_at = excluded.decided_at
                    """, arguments: [pair.a, pair.b, verdict.rawValue, date.timeIntervalSince1970])
            } else {
                try db.execute(sql: "DELETE FROM verdicts WHERE a = ? AND b = ?", arguments: [pair.a, pair.b])
            }
            try db.execute(sql: "INSERT INTO run_log(ts, event, detail) VALUES(?, 'verdict', ?)", arguments: [date.timeIntervalSince1970, detail])
        }
    }

    // MARK: Removal ledger

    func write(_ body: (LedgerTransaction) throws -> Void) throws {
        try ensureTables()
        // IMMEDIATE: the write lock is taken before any file is touched.
        try writer.inTransaction(.immediate) { db in
            try body(Transaction(db: db))
            return .commit
        }
    }

    private struct Transaction: LedgerTransaction {
        let db: Database

        func recordRemoval(_ entry: RemovalEntry) throws {
            // Removing a file again replaces its row.
            try db.execute(sql: """
                INSERT INTO removals(file_id, original_path, quarantine_path, size, kept_file_id, removed_at, restored_at, purged_at)
                VALUES(?, ?, ?, ?, ?, ?, NULL, NULL)
                ON CONFLICT(file_id) DO UPDATE SET original_path = excluded.original_path, quarantine_path = excluded.quarantine_path,
                    size = excluded.size, kept_file_id = excluded.kept_file_id, removed_at = excluded.removed_at,
                    restored_at = NULL, purged_at = NULL
                """, arguments: [entry.fileID, entry.originalPath, entry.quarantinePath, entry.size, entry.keptFileID,
                                 entry.removedAt.timeIntervalSince1970])
            // The intention is carried out; a file that is put back later starts without one.
            try db.execute(sql: "DELETE FROM decisions WHERE file_id = ?", arguments: [entry.fileID])
        }

        func recordRestore(fileID: Int64, at date: Date) throws {
            try db.execute(sql: "UPDATE removals SET restored_at = ? WHERE file_id = ? AND restored_at IS NULL AND purged_at IS NULL",
                           arguments: [date.timeIntervalSince1970, fileID])
            guard db.changesCount == 1 else { throw LedgerRowMissing(fileID: fileID) }
        }

        func recordPurge(fileID: Int64, at date: Date) throws {
            try db.execute(sql: "UPDATE removals SET purged_at = ? WHERE file_id = ? AND restored_at IS NULL AND purged_at IS NULL",
                           arguments: [date.timeIntervalSince1970, fileID])
            guard db.changesCount == 1 else { throw LedgerRowMissing(fileID: fileID) }
        }

        func log(event: String, detail: String, at date: Date) throws {
            try db.execute(sql: "INSERT INTO run_log(ts, event, detail) VALUES(?, ?, ?)", arguments: [date.timeIntervalSince1970, event, detail])
        }
    }
}
