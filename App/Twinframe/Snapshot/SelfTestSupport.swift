import Foundation
import GRDB

// What the self-test needs besides the app's own code: a file system that exists only in memory,
// wrappers that make the real one fail on demand, and a small library with a database of the
// engine's shape in a temporary folder.

/// A file system in a dictionary. Enough for the removal planner, which only looks.
final class FakeFileOps: FileOps {
    var entries: [String: FileInfo] = [:]
    var unreadable: Set<String> = []
    var unwritable: Set<String> = []
    var readOnly = false
    private var nextInode: UInt64 = 100

    @discardableResult
    func add(_ path: String, _ kind: FileInfo.Kind = .regular, size: Int64 = 1000, device: UInt64 = 1, inode: UInt64? = nil) -> FileInfo {
        nextInode += 1
        let info = FileInfo(kind: kind, size: size, device: device, inode: inode ?? nextInode)
        entries[path] = info
        return info
    }

    func info(_ path: String) throws -> FileInfo? {
        if unreadable.contains(path) { throw FileOpsError(operation: "Reading", path: path, code: EACCES) }
        return entries[path]
    }

    func isWritableDirectory(_ path: String) -> Bool { !unwritable.contains(path) }
    func isReadOnlyVolume(_ path: String) -> Bool { readOnly }
    func makeDirectory(_ path: String) throws { add(path, .directory) }

    func renameExclusive(from source: String, to destination: String) throws {
        guard let info = entries[source] else { throw FileOpsError(operation: "Moving", path: source, code: ENOENT) }
        guard entries[destination] == nil else { throw FileOpsError(operation: "Moving", path: source, code: EEXIST) }
        entries[destination] = info
        entries[source] = nil
    }

    func unlink(_ path: String) throws { entries[path] = nil }
    func removeEmptyDirectory(_ path: String) -> Bool { false }
    func regularFiles(under directory: String) throws -> [String] {
        entries.filter { $0.key.hasPrefix(directory + "/") && $0.value.isRegular }.map(\.key).sorted()
    }
}

/// The real file system, with failures on request.
final class FaultyFileOps: FileOps {
    let real = PosixFileOps()
    /// Error code for a rename of this source path.
    var renameFailure: [String: Int32] = [:]
    /// Paths that look empty to `info` once a rename has happened.
    var invisibleAfterRename: Set<String> = []
    /// From this many calls of `isWritableDirectory` on, the answer is no.
    var unwritableAfter: Int?
    var unlinkFailure: [String: Int32] = [:]
    private(set) var renames: [(from: String, to: String)] = []
    private var writableCalls = 0

    func info(_ path: String) throws -> FileInfo? {
        if invisibleAfterRename.contains(path), renames.contains(where: { $0.to == path }) { return nil }
        return try real.info(path)
    }

    func isWritableDirectory(_ path: String) -> Bool {
        writableCalls += 1
        if let limit = unwritableAfter, writableCalls > limit { return false }
        return real.isWritableDirectory(path)
    }

    func isReadOnlyVolume(_ path: String) -> Bool { real.isReadOnlyVolume(path) }
    func makeDirectory(_ path: String) throws { try real.makeDirectory(path) }

    func renameExclusive(from source: String, to destination: String) throws {
        if let code = renameFailure[source] { throw FileOpsError(operation: "Moving", path: source, code: code) }
        try real.renameExclusive(from: source, to: destination)
        renames.append((source, destination))
    }

    func unlink(_ path: String) throws {
        if let code = unlinkFailure[path] { throw FileOpsError(operation: "Deleting", path: path, code: code) }
        try real.unlink(path)
    }

    func removeEmptyDirectory(_ path: String) -> Bool { real.removeEmptyDirectory(path) }
    func regularFiles(under directory: String) throws -> [String] { try real.regularFiles(under: directory) }
}

/// A ledger that lets the file work happen and then refuses to record it.
struct FailingLedger: QuarantineLedger {
    struct Refused: LocalizedError {
        var errorDescription: String? { "the database is locked" }
    }

    private struct Sink: LedgerTransaction {
        func recordRemoval(_ entry: RemovalEntry) throws { throw Refused() }
        func recordRestore(fileID: Int64, at date: Date) throws { throw Refused() }
        func recordPurge(fileID: Int64, at date: Date) throws { throw Refused() }
        func log(event: String, detail: String, at date: Date) throws {}
    }

    func write(_ body: (LedgerTransaction) throws -> Void) throws {
        try body(Sink())
    }
}

/// A library folder with real files and a database of the engine's shape, in a temporary folder.
final class SelfTestLibrary {
    let base: String
    let root: String
    let databasePath: String
    let setup: DatabaseQueue

    /// The engine's schema (lab/dupelim/db.py), without the two tables the app may have to create.
    static let engineSchema = """
        CREATE TABLE files (
            id INTEGER PRIMARY KEY, path TEXT UNIQUE NOT NULL, root TEXT NOT NULL, rel_path TEXT NOT NULL, name TEXT NOT NULL,
            ext TEXT, size INTEGER NOT NULL, mtime REAL NOT NULL, priority INTEGER NOT NULL DEFAULT 0, duration REAL, container TEXT,
            vcodec TEXT, width INTEGER, height INTEGER, fps REAL, bitrate INTEGER, rotation INTEGER, acodec TEXT, audio_tracks INTEGER,
            channels INTEGER, sample_rate INTEGER, tags_json TEXT, status TEXT NOT NULL DEFAULT 'pending', error TEXT,
            attempts INTEGER NOT NULL DEFAULT 0, started_at REAL, finished_at REAL, extract_seconds REAL, sample_hash TEXT, sha256 TEXT,
            n_frames INTEGER, n_audio_items INTEGER
        );
        CREATE TABLE frames (file_id INTEGER PRIMARY KEY, n INTEGER NOT NULL, width INTEGER, height INTEGER, pts BLOB, pdq BLOB,
            quality BLOB, offsets BLOB, pack_path TEXT);
        CREATE TABLE pairs (
            id INTEGER PRIMARY KEY, a INTEGER NOT NULL, b INTEGER NOT NULL, relation TEXT, confidence REAL, exact INTEGER NOT NULL DEFAULT 0,
            audio_matched REAL, audio_cov_a REAL, audio_cov_b REAL, audio_ber REAL, audio_offset REAL, audio_speed REAL,
            visual_checked INTEGER, visual_agree REAL, evidence_json TEXT, UNIQUE(a, b)
        );
        CREATE TABLE groups (id INTEGER PRIMARY KEY, kind TEXT NOT NULL, n_files INTEGER NOT NULL, total_size INTEGER NOT NULL,
            reclaimable INTEGER NOT NULL, keeper INTEGER, confidence REAL, signals TEXT, summary_json TEXT);
        CREATE TABLE group_members (group_id INTEGER NOT NULL, file_id INTEGER NOT NULL, role TEXT, rank INTEGER, quality_score REAL,
            note TEXT, PRIMARY KEY (group_id, file_id));
        CREATE TABLE decisions (file_id INTEGER PRIMARY KEY, decision TEXT NOT NULL, decided_at REAL NOT NULL);
        CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT);
        CREATE TABLE run_log (ts REAL NOT NULL, event TEXT NOT NULL, detail TEXT);
        """

    init(appTables: Bool = false) throws {
        base = (NSTemporaryDirectory() as NSString).appendingPathComponent("twinframe-selftest-\(UUID().uuidString)")
        // The engine records the path it was given; keep one spelling for both sides.
        let resolved = URL(fileURLWithPath: base).resolvingSymlinksInPath().path
        try FileManager.default.createDirectory(atPath: resolved + "/lib", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: resolved + "/data", withIntermediateDirectories: true)
        root = resolved + "/lib"
        databasePath = resolved + "/data/library.sqlite"
        setup = try DatabaseQueue(path: databasePath)
        // As the engine does: other connections read while one writes.
        try setup.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA journal_mode=WAL") }
        try setup.write { db in
            try db.execute(sql: SelfTestLibrary.engineSchema)
            if appTables { try db.execute(sql: LibraryWriter.appTables) }
            try db.execute(sql: "INSERT INTO meta(key, value) VALUES('root', ?)", arguments: [root])
        }
    }

    deinit {
        try? FileManager.default.removeItem(atPath: base)
    }

    func path(_ relative: String) -> String { root + "/" + relative }

    /// The bytes a test file of this id holds, so a moved file can be told from any other.
    static func content(_ id: Int64, bytes: Int) -> Data {
        Data((0..<bytes).map { UInt8(truncatingIfNeeded: Int(id) &* 31 &+ $0) })
    }

    @discardableResult
    func addFile(_ id: Int64, _ relative: String, bytes: Int = 64, onDisk: Bool = true, recordedSize: Int64? = nil) throws -> PlanFile {
        let path = self.path(relative)
        if onDisk {
            try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try SelfTestLibrary.content(id, bytes: bytes).write(to: URL(fileURLWithPath: path))
        }
        let size = recordedSize ?? Int64(bytes)
        try setup.write { db in
            try db.execute(sql: """
                INSERT INTO files(id, path, root, rel_path, name, ext, size, mtime, status, duration) VALUES(?, ?, ?, ?, ?, 'mp4', ?, 0, 'done', 100)
                """, arguments: [id, path, root, relative, (relative as NSString).lastPathComponent, size])
        }
        return PlanFile(id: id, path: path, relPath: relative, name: (relative as NSString).lastPathComponent, size: size)
    }

    func addGroup(_ id: Int64, kind: String = "same_video", confidence: Double? = 0.9, keeper: Int64?, members: [Int64]) throws {
        try setup.write { db in
            try db.execute(sql: "INSERT INTO groups(id, kind, n_files, total_size, reclaimable, keeper, confidence, signals) VALUES(?, ?, ?, 0, 0, ?, ?, 'audio')",
                           arguments: [id, kind, members.count, keeper, confidence])
            for (rank, member) in members.enumerated() {
                try db.execute(sql: "INSERT INTO group_members(group_id, file_id, role, rank) VALUES(?, ?, ?, ?)",
                               arguments: [id, member, member == keeper ? "keep" : "duplicate", rank])
            }
        }
    }

    func mark(_ ids: [Int64], _ decision: String = "remove") throws {
        try setup.write { db in
            for id in ids {
                try db.execute(sql: "INSERT OR REPLACE INTO decisions(file_id, decision, decided_at) VALUES(?, ?, 1)", arguments: [id, decision])
            }
        }
    }

    func addPair(_ a: Int64, _ b: Int64, confidence: Double, exact: Bool = false, relation: String = "same_video", evidence: String = "{}") throws {
        try setup.write { db in
            try db.execute(sql: "INSERT INTO pairs(a, b, relation, confidence, exact, evidence_json) VALUES(?, ?, ?, ?, ?, ?)",
                           arguments: [min(a, b), max(a, b), relation, confidence, exact ? 1 : 0, evidence])
        }
    }

    func execute(_ sql: String, _ arguments: StatementArguments = []) throws {
        try setup.write { db in try db.execute(sql: sql, arguments: arguments) }
    }

    func int(_ sql: String, _ arguments: StatementArguments = []) -> Int {
        (try? setup.read { db in try Int.fetchOne(db, sql: sql, arguments: arguments) }) ?? -1
    }

    func text(_ sql: String, _ arguments: StatementArguments = []) -> String? {
        (try? setup.read { db in try String.fetchOne(db, sql: sql, arguments: arguments) }) ?? nil
    }

    func exists(_ path: String) -> Bool {
        var st = stat()
        return lstat(path, &st) == 0
    }

    /// True when the path holds exactly the bytes written for file `id`.
    func holds(_ path: String, file id: Int64, bytes: Int = 64) -> Bool {
        (try? Data(contentsOf: URL(fileURLWithPath: path))) == SelfTestLibrary.content(id, bytes: bytes)
    }

    func quarantinePath(_ relative: String) -> String {
        root + "/" + QuarantinePaths.folderName + "/" + relative
    }
}

/// Makes a small WAL database and leaves it the way a program that closed it cleanly does:
/// everything in the main file, no log and no log index beside it.
enum DatabaseMaker {
    static func make(path: String) throws {
        let queue = try DatabaseQueue(path: path)
        try queue.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA journal_mode=WAL") }
        try queue.write { db in
            try db.execute(sql: SelfTestLibrary.engineSchema)
            try db.execute(sql: """
                INSERT INTO files(id, path, root, rel_path, name, size, mtime, status) VALUES
                (1, '/lib/a.mp4', '/lib', 'a.mp4', 'a.mp4', 10, 0, 'done'), (2, '/lib/b.mp4', '/lib', 'b.mp4', 'b.mp4', 20, 0, 'done')
                """)
        }
        try queue.writeWithoutTransaction { db in try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)") }
        try queue.close()
        // The system's SQLite keeps the two files after the last connection has closed; other builds
        // (the engine's Python) delete them, which is the case to reproduce.
        try? FileManager.default.removeItem(atPath: path + "-wal")
        try? FileManager.default.removeItem(atPath: path + "-shm")
    }
}

/// Runs async code from the synchronous self-test and waits for it.
enum Blocking {
    private final class Box<T>: @unchecked Sendable {
        var result: Result<T, Error>?
    }

    static func run<T>(_ body: @escaping () async throws -> T) throws -> T {
        let box = Box<T>()
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            do { box.result = .success(try await body()) } catch { box.result = .failure(error) }
            done.signal()
        }
        done.wait()
        guard let result = box.result else { throw QuarantineError(message: "no result") }
        return try result.get()
    }
}
