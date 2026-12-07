import Foundation
import GRDB

// Value types read from the engine's database. Column meanings: docs/DATA_CONTRACT.md.

// MARK: - Files

struct FileRecord: Identifiable, Equatable, Hashable {
    var id: Int64
    var path: String
    var relPath: String
    var name: String
    var size: Int64
    var priority: Int
    var duration: Double?
    var container: String?
    var vcodec: String?
    var width: Int?
    var height: Int?
    var fps: Double?
    var bitrate: Int64?
    var rotation: Int?
    var acodec: String?
    var audioTracks: Int?
    var channels: Int?
    var sampleRate: Int?
    var status: String
    var error: String?
    var attempts: Int
    var startedAt: Double?
    var finishedAt: Double?
    var nFrames: Int?

    static let columns = """
        files.id, files.path, files.rel_path, files.name, files.size, files.priority, files.duration, files.container, \
        files.vcodec, files.width, files.height, files.fps, files.bitrate, files.rotation, files.acodec, files.audio_tracks, \
        files.channels, files.sample_rate, files.status, files.error, files.attempts, files.started_at, files.finished_at, \
        files.n_frames
        """

    init(row: Row) {
        id = row["id"]
        path = row["path"] ?? ""
        relPath = row["rel_path"] ?? ""
        name = row["name"] ?? ""
        size = row["size"] ?? 0
        priority = row["priority"] ?? 0
        duration = row["duration"]
        container = row["container"]
        vcodec = row["vcodec"]
        width = row["width"]
        height = row["height"]
        fps = row["fps"]
        bitrate = row["bitrate"]
        rotation = row["rotation"]
        acodec = row["acodec"]
        audioTracks = row["audio_tracks"]
        channels = row["channels"]
        sampleRate = row["sample_rate"]
        status = row["status"] ?? "pending"
        error = row["error"]
        attempts = row["attempts"] ?? 0
        startedAt = row["started_at"]
        finishedAt = row["finished_at"]
        nFrames = row["n_frames"]
    }

    /// Folder of the file relative to the library root.
    var folder: String {
        let dir = (relPath as NSString).deletingLastPathComponent
        return dir.isEmpty ? "/" : dir
    }

    /// Picture size as displayed, with the rotation flag applied.
    var displaySize: (width: Int, height: Int)? {
        guard let w = width, let h = height, w > 0, h > 0 else { return nil }
        if let r = rotation, abs(r) % 180 == 90 { return (h, w) }
        return (w, h)
    }

    var pixelCount: Int { (width ?? 0) * (height ?? 0) }
}

// MARK: - Frames (thumbnail index)

struct FrameIndex: Equatable {
    var fileID: Int64
    var count: Int
    var width: Int
    var height: Int
    var pts: [Float]
    var offsets: [UInt64]
    var quality: [UInt8]
    var packPath: String?

    init?(row: Row) {
        fileID = row["file_id"]
        let n: Int = row["n"] ?? 0
        width = row["width"] ?? 0
        height = row["height"] ?? 0
        packPath = row["pack_path"]
        pts = FrameIndex.decode(row["pts"] as Data?, as: Float.self)
        offsets = FrameIndex.decode(row["offsets"] as Data?, as: UInt64.self)
        quality = [UInt8](row["quality"] as Data? ?? Data())
        // Trust the shortest consistent length; a truncated blob must not cause out-of-range reads.
        count = max(0, min(n, pts.count, offsets.count - 1))
    }

    init(fileID: Int64, width: Int, height: Int, pts: [Float], offsets: [UInt64], quality: [UInt8], packPath: String?) {
        self.fileID = fileID
        self.width = width
        self.height = height
        self.pts = pts
        self.offsets = offsets
        self.quality = quality
        self.packPath = packPath
        count = max(0, min(pts.count, offsets.count - 1))
    }

    private static func decode<T>(_ data: Data?, as type: T.Type) -> [T] {
        guard let data, !data.isEmpty else { return [] }
        let stride = MemoryLayout<T>.stride
        let n = data.count / stride
        guard n > 0 else { return [] }
        // The engine writes little-endian values; every Mac this app runs on is little-endian.
        return data.withUnsafeBytes { raw in
            (0..<n).map { raw.loadUnaligned(fromByteOffset: $0 * stride, as: T.self) }
        }
    }

    var aspectRatio: Double {
        width > 0 && height > 0 ? Double(width) / Double(height) : 16.0 / 9.0
    }

    /// Byte range of thumbnail `k` in the pack.
    func byteRange(of k: Int) -> (offset: UInt64, length: Int)? {
        guard k >= 0, k < count else { return nil }
        let start = offsets[k], end = offsets[k + 1]
        guard end > start, end - start < 4_000_000 else { return nil }
        return (start, Int(end - start))
    }

    func time(of k: Int) -> Double? {
        guard k >= 0, k < count else { return nil }
        return Double(pts[k])
    }

    func quality(of k: Int) -> Int {
        k >= 0 && k < quality.count ? Int(quality[k]) : 50
    }

    /// The stored keyframe nearest to `time`, when it lies within `tolerance` seconds.
    func nearestFrame(to time: Double, tolerance: Double) -> (index: Int, delta: Double)? {
        guard count > 0 else { return nil }
        // Timestamps increase; binary search for the insertion point.
        var lo = 0, hi = count
        while lo < hi {
            let mid = (lo + hi) / 2
            if Double(pts[mid]) < time { lo = mid + 1 } else { hi = mid }
        }
        var best: (Int, Double)?
        for k in [lo - 1, lo] where k >= 0 && k < count {
            let d = Double(pts[k]) - time
            if best == nil || abs(d) < abs(best!.1) { best = (k, d) }
        }
        guard let best, abs(best.1) <= tolerance else { return nil }
        return (best.0, best.1)
    }

    /// A frame that represents the file in lists: not the opening seconds, and not a featureless frame.
    var representativeIndex: Int? {
        guard count > 0 else { return nil }
        let start = min(count - 1, max(0, Int(Double(count) * 0.2)))
        for step in 0..<count {
            for k in [start + step, start - step] where k >= 0 && k < count {
                if quality(of: k) >= 40 { return k }
            }
        }
        return start
    }
}

// MARK: - Groups

enum GroupKind: String, CaseIterable, Identifiable {
    case identical
    case sameVideo = "same_video"
    case contained
    case overlap

    var id: String { rawValue }

    var title: String {
        switch self {
        case .identical: return "Identical"
        case .sameVideo: return "Same video"
        case .contained: return "Contained"
        case .overlap: return "Overlap"
        }
    }

    var explanation: String {
        switch self {
        case .identical: return "Same bytes"
        case .sameVideo: return "Whole length matches, different encode"
        case .contained: return "One file is a trimmed or extended version of another"
        case .overlap: return "Partial overlap"
        }
    }

    var symbol: String {
        switch self {
        case .identical: return "equal.square.fill"
        case .sameVideo: return "film.stack.fill"
        case .contained: return "rectangle.inset.filled"
        case .overlap: return "square.on.square.intersection.dashed"
        }
    }

    /// Order used for sorting and for the overview table.
    var rank: Int { GroupKind.allCases.firstIndex(of: self) ?? 99 }
}

struct GroupMemberName: Equatable {
    var fileID: Int64
    var name: String
    var relPath: String
    /// Bytes, and the role the engine gave the file in this group (`group_members.role`).
    var size: Int64 = 0
    var role: String?
}

struct GroupSummary: Identifiable, Equatable {
    var id: Int64
    var kind: String
    var nFiles: Int
    var totalSize: Int64
    var reclaimable: Int64
    var keeper: Int64?
    var confidence: Double?
    var signals: [String]
    var reason: String?
    /// Bytes that would be freed if a match that is not confirmed yet turns out right (`summary_json`).
    var potentialReclaimable: Int64?
    var members: [GroupMemberName]
    /// Members that are out of the library: in the quarantine folder, or deleted for good. Set by `open(without:)`.
    var removed: Set<Int64> = []

    var kindValue: GroupKind? { GroupKind(rawValue: kind) }
    var kindRank: Int { kindValue?.rank ?? 99 }

    /// Members that are still in the library.
    var remaining: [GroupMemberName] {
        removed.isEmpty ? members : members.filter { !removed.contains($0.fileID) }
    }

    /// The file shown for the group: the keeper, or the first member that is still in the library.
    var reference: GroupMemberName? {
        let present = remaining
        if let keeper, let m = present.first(where: { $0.fileID == keeper }) { return m }
        return present.first ?? members.first
    }

    /// Roles whose files the engine counts as reclaimable.
    static let reclaimableRoles: Set<String> = ["duplicate", "contained"]

    /// The group as it stands when `gone` files are out of the library. Nil when fewer than two of its files
    /// are left: nothing remains to decide, and the group leaves the Duplicates list at once instead of waiting
    /// for the matcher to run again. With two or more left, the files, the bytes and what removing the rest
    /// would free are worked out here until the matcher does it again.
    func open(without gone: Set<Int64>) -> GroupSummary? {
        let out = Set(members.map(\.fileID)).intersection(gone)
        if out.isEmpty { return self }
        let left = members.filter { !out.contains($0.fileID) }
        guard left.count >= 2 else { return nil }
        var group = self
        group.removed = out
        group.nFiles = left.count
        group.totalSize = left.reduce(0) { $0 + $1.size }
        if reclaimable > 0 {
            let counted = { (member: GroupMemberName) in GroupSummary.reclaimableRoles.contains(member.role ?? "") }
            let freed = members.filter { out.contains($0.fileID) && counted($0) }.reduce(Int64(0)) { $0 + $1.size }
            let still = left.filter(counted).map(\.size)
            var most = still.reduce(0, +)
            // With the suggested keeper gone, one of the others has to stay.
            if let keeper, out.contains(keeper) { most -= still.max() ?? 0 }
            group.reclaimable = max(0, min(reclaimable - freed, most))
        }
        return group
    }

    var referenceName: String { reference?.name ?? "Group \(id)" }
    var referenceFolder: String {
        guard let rel = reference?.relPath else { return "" }
        return (rel as NSString).deletingLastPathComponent
    }
    var memberIDs: [Int64] { members.map(\.fileID) }
    var confidenceValue: Double { confidence ?? -1 }
    var signalCount: Int { signals.count }

    func matches(search: String) -> Bool {
        let needle = search.trimmingCharacters(in: .whitespaces)
        if needle.isEmpty { return true }
        return members.contains { $0.name.localizedCaseInsensitiveContains(needle) }
    }
}

struct GroupMember: Identifiable, Equatable {
    var file: FileRecord
    var role: String?
    var rank: Int?
    var qualityScore: Double?
    var note: String?
    var frames: FrameIndex?

    var id: Int64 { file.id }
}

// MARK: - Pairs

struct Segment: Equatable {
    var a0: Double
    var a1: Double
    var b0: Double
    var b1: Double
    var ber: Double?
}

struct PairRecord: Identifiable, Equatable {
    var id: Int64
    var a: Int64
    var b: Int64
    var relation: String?
    var confidence: Double?
    var exact: Bool
    var audioMatched: Double?
    var audioCovA: Double?
    var audioCovB: Double?
    var audioBER: Double?
    var audioOffset: Double?
    var audioSpeed: Double?
    var visualChecked: Int?
    var visualAgree: Double?
    var segments: [Segment]
    var notes: [String]
    /// The files were compared at sample points only; the stretches between the segments were not compared.
    var sampled = false
    /// Matched on pictures alone; the sound differs or is missing.
    var visualOnly = false
    /// One picture is the mirror image of the other.
    var mirrored = false
    /// Both files were decoded at the same moments: how many moments were compared, and how many look alike.
    var exactMoments: Int?
    var exactAgree: Int?
    /// What the pictures say about a sound match: agree, differ, partial or unknown. Nil when the
    /// engine recorded none (hash-identical and picture-only pairs).
    var picture: String?
    /// How alike the two file names are, 0 to 1. A hint only: a name never links two files.
    var nameScore: Double?
    /// The numbers in the two names are the same (episode 12 and episode 13 are not).
    var nameSameNumbers = false
    /// Both names carry the same title code, such as ABCD-123.
    var nameSameCode = false

    init(row: Row) {
        id = row["id"]
        a = row["a"]
        b = row["b"]
        relation = row["relation"]
        confidence = row["confidence"]
        exact = (row["exact"] as Int? ?? 0) != 0
        audioMatched = row["audio_matched"]
        audioCovA = row["audio_cov_a"]
        audioCovB = row["audio_cov_b"]
        audioBER = row["audio_ber"]
        audioOffset = row["audio_offset"]
        audioSpeed = row["audio_speed"]
        visualChecked = row["visual_checked"]
        visualAgree = row["visual_agree"]
        let evidence = PairRecord.parseEvidence(row["evidence_json"] as String?)
        segments = evidence.segments
        notes = evidence.notes
        sampled = evidence.flags.contains("sampled")
        visualOnly = evidence.flags.contains("visual_only")
        mirrored = evidence.flags.contains("mirrored")
        exactMoments = evidence.exact?.moments
        exactAgree = evidence.exact?.agree
        picture = PairRecord.pictureVerdict(row["evidence_json"] as String?)
        if let name = PairRecord.nameEvidence(row["evidence_json"] as String?) {
            nameScore = name.score
            nameSameNumbers = name.sameNumbers
            nameSameCode = name.sameCode
        }
    }

    /// The `name` key of `evidence_json`: `{"score": 0.83, "same_numbers": true, "same_code": false}`.
    static func nameEvidence(_ json: String?) -> (score: Double, sameNumbers: Bool, sameCode: Bool)? {
        guard let json, let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let name = object["name"] as? [String: Any],
              let score = (name["score"] as? NSNumber)?.doubleValue, score.isFinite else { return nil }
        return (min(1, max(0, score)), (name["same_numbers"] as? NSNumber)?.boolValue ?? false, (name["same_code"] as? NSNumber)?.boolValue ?? false)
    }

    /// The `picture` key of `evidence_json`.
    static func pictureVerdict(_ json: String?) -> String? {
        guard let json, let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let value = object["picture"] as? String, !value.isEmpty else { return nil }
        return value
    }

    init(id: Int64, a: Int64, b: Int64, relation: String?, segments: [Segment],
         audioOffset: Double? = nil, audioSpeed: Double? = nil, exact: Bool = false) {
        self.id = id
        self.a = a
        self.b = b
        self.relation = relation
        self.segments = segments
        self.audioOffset = audioOffset
        self.audioSpeed = audioSpeed
        self.exact = exact
        notes = []
    }

    /// `flags` holds the names of the keys that are set to true, for example "sampled".
    static func parseEvidence(_ json: String?) -> (segments: [Segment], notes: [String], flags: Set<String>, exact: (moments: Int, agree: Int)?) {
        guard let json, let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return ([], [], [], nil) }
        func number(_ value: Any?) -> Double? {
            if let n = value as? NSNumber { return n.doubleValue.isFinite ? n.doubleValue : nil }
            if let s = value as? String { return Double(s) }
            return nil
        }
        var segments: [Segment] = []
        for item in object["segments"] as? [[String: Any]] ?? [] {
            guard let a0 = number(item["a0"]), let a1 = number(item["a1"]),
                  let b0 = number(item["b0"]), let b1 = number(item["b1"]),
                  a1 > a0, b1 > b0 else { continue }
            segments.append(Segment(a0: a0, a1: a1, b0: b0, b1: b1, ber: number(item["ber"])))
        }
        let notes = (object["notes"] as? [Any] ?? []).compactMap { $0 as? String }
        var flags: Set<String> = []
        for (key, value) in object {
            // Only real booleans count; a number such as 1.0 is a measurement, not a flag.
            if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID(), number.boolValue { flags.insert(key) }
        }
        var exact: (moments: Int, agree: Int)?
        if let check = object["exact_check"] as? [String: Any], let n = number(check["n"]), n >= 1, let agree = number(check["agree"]) {
            exact = (Int(n), Int(agree))
        }
        return (segments, notes, flags, exact)
    }

    func involves(_ x: Int64, _ y: Int64) -> Bool {
        (a == x && b == y) || (a == y && b == x)
    }
}

// MARK: - Decisions

enum Decision: String, Equatable {
    case keep
    case remove
}

struct RemovalTotals: Equatable {
    var files = 0
    var bytes: Int64 = 0
    var kept = 0
}

/// The `removals` table as the screens need it.
/// A removed file whose kept copy has left the library since: the last scan did not find that copy at its place
/// and recognised no moved copy of it. Unless the owner moved or deleted that copy on purpose, the video may now
/// exist nowhere but in the quarantine folder, or nowhere at all.
struct LostKeptCopy: Equatable, Identifiable {
    var fileID: Int64
    var originalPath: String
    var size: Int64
    var purged: Bool
    /// The copy that was kept: the one recorded at removal or, when that one was removed later, the copy kept for it.
    var keptFileID: Int64
    var keptName: String
    var keptPath: String

    var id: Int64 { fileID }
    var name: String { (originalPath as NSString).lastPathComponent }
}

struct RemovalSnapshot: Equatable {
    /// Files in the quarantine folder, newest first.
    var quarantined: [RemovalRecord] = []
    /// Every file that is out of the library: in quarantine, or deleted from it.
    var states: [Int64: RemovalState] = [:]
    var purgedFiles = 0
    var purgedBytes: Int64 = 0
    /// Removed files whose kept copy is no longer in the library, by original path.
    var lostKeptCopies: [LostKeptCopy] = []

    var quarantinedBytes: Int64 { quarantined.reduce(0) { $0 + $1.size } }
}

// MARK: - Review

enum Verdict: String, Equatable {
    case same
    case different

    var title: String {
        switch self {
        case .same: return "Same video"
        case .different: return "Different"
        }
    }
}

/// An uncertain link waiting for the user's verdict.
struct ReviewItem: Identifiable, Equatable {
    static let pageSize = 2000

    var pair: PairRecord
    var a: FileRecord
    var b: FileRecord

    var id: PairKey { PairKey(a: pair.a, b: pair.b) }
    /// What would be freed if the two turn out to be the same video.
    var bytesAtStake: Int64 { min(a.size, b.size) }
}

/// A pair of files, smaller id first, as in the `pairs` and `verdicts` tables.
struct PairKey: Hashable, Equatable {
    var a: Int64
    var b: Int64

    init(a: Int64, b: Int64) {
        self.a = min(a, b)
        self.b = max(a, b)
    }
}

struct VerdictRecord: Identifiable, Equatable {
    var a: Int64
    var b: Int64
    var verdict: String
    var decidedAt: Date
    var nameA: String
    var nameB: String
    /// Given after the matcher last ran: it takes effect at the next run.
    var pending: Bool

    var id: PairKey { PairKey(a: a, b: b) }
    var value: Verdict? { Verdict(rawValue: verdict) }
}

// MARK: - Overview

struct StatusCount: Equatable {
    var files = 0
    var bytes: Int64 = 0
    var seconds: Double = 0
}

struct KindStats: Equatable, Identifiable {
    var kind: String
    var groups = 0
    var files = 0
    var totalSize: Int64 = 0
    var reclaimable: Int64 = 0

    var id: String { kind }

    /// Totals per kind of the given groups, known kinds first.
    static func of(_ groups: [GroupSummary]) -> [KindStats] {
        var byKind: [String: KindStats] = [:]
        for group in groups {
            var stats = byKind[group.kind] ?? KindStats(kind: group.kind)
            stats.groups += 1
            stats.files += group.nFiles
            stats.totalSize += group.totalSize
            stats.reclaimable += group.reclaimable
            byKind[group.kind] = stats
        }
        return byKind.values.sorted { (GroupKind(rawValue: $0.kind)?.rank ?? 99, $0.kind) < (GroupKind(rawValue: $1.kind)?.rank ?? 99, $1.kind) }
    }
}

struct OverviewStats: Equatable {
    var meta: [String: String] = [:]
    var byStatus: [String: StatusCount] = [:]
    var warnings = 0

    /// Completions used for the current rate.
    var rateWindow: Double = 0
    var rateFiles = 0
    var rateBytes: Int64 = 0
    var rateVideoSeconds: Double = 0

    /// Pending work that the running scan will still claim.
    var claimableFiles = 0
    var claimableBytes: Int64 = 0
    var claimLimited = false

    /// Pending files outside the running pass that have been sampled but not read in full.
    var sampledLaterFiles = 0
    var sampledLaterBytes: Int64 = 0

    var kinds: [KindStats] = []
    var filesInGroups = 0
    var topErrors: [ErrorCount] = []

    struct ErrorCount: Equatable, Identifiable {
        var message: String
        var count: Int
        var id: String { message }
    }

    func count(_ status: String) -> StatusCount { byStatus[status] ?? StatusCount() }

    var totalFiles: Int { byStatus.values.reduce(0) { $0 + $1.files } }
    var totalBytes: Int64 { byStatus.values.reduce(0) { $0 + $1.bytes } }
    var done: StatusCount { count("done") }
    var failed: StatusCount { count("failed") }
    var running: StatusCount { count("running") }
    var pending: StatusCount { count("pending") }

    /// False when nothing is running although `scan_state` still says so (a scan that was killed).
    var engineActive = true

    var scanState: String? { meta["scan_state"] }
    var isScanning: Bool { scanState == "running" && engineActive }
    var root: String? { meta["root"] }
    var scanStartedAt: Date? { date("scan_started_at") }
    var scanDeadline: Date? { date("scan_deadline") }
    var scanStoppedAt: Date? { date("scan_stopped_at") }
    var matchUpdatedAt: Date? { date("match_updated_at") }
    var scanWorkers: Int? { meta["scan_workers"].flatMap { Double($0) }.map { Int($0) } }
    var scanMaxSize: Int64? { meta["scan_max_size"].flatMap { Double($0) }.map { Int64($0) } }
    var scanMinPriority: Int { meta["scan_min_priority"].flatMap { Double($0) }.map { Int($0) } ?? 0 }
    /// The running pass reads in full the files that matched on samples only or share a title code (priority 200).
    var isConfirmPass: Bool { scanMinPriority >= 200 }

    private func date(_ key: String) -> Date? {
        guard let text = meta[key], let seconds = Double(text), seconds > 0 else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    var groupCount: Int { kinds.reduce(0) { $0 + $1.groups } }
    var reclaimable: Int64 { kinds.reduce(0) { $0 + $1.reclaimable } }

    /// Bytes per second over the rate window; nil when nothing finished recently.
    var bytesPerSecond: Double? {
        guard isScanning, rateWindow > 0, rateBytes > 0 else { return nil }
        return Double(rateBytes) / rateWindow
    }

    var filesPerMinute: Double? {
        guard isScanning, rateWindow > 0, rateFiles > 0 else { return nil }
        return Double(rateFiles) / rateWindow * 60
    }

    /// Seconds until the scan has read everything it will still claim, at the current rate.
    var secondsToFinish: Double? {
        guard let rate = bytesPerSecond, rate > 0 else { return nil }
        return Double(claimableBytes + running.bytes / 2) / rate
    }
}

struct ProgressPoint: Equatable, Identifiable {
    var time: Date
    var files: Int
    var bytes: Int64
    var videoSeconds: Double

    var id: Date { time }
}

struct LogEvent: Identifiable, Equatable {
    var id: Int64
    var time: Date
    var event: String
    var detail: String
}

extension String {
    var capitalizedFirst: String {
        guard let first else { return self }
        return first.uppercased() + dropFirst()
    }
}
