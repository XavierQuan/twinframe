import Foundation

// Time alignment between the files of a group.
//
// Pairs are stored with a < b, and a moment t in `a` is at t + audio_offset in `b`. Everything
// here is re-expressed relative to one reference file (the keeper): a `TimeMap` takes a time in
// the reference to the same content in another member. All of it is plain arithmetic, checked by
// `SelfTest`.

/// One matched stretch: reference time r0...r1 is member time m0...m1.
struct MapPiece: Equatable {
    var r0: Double
    var r1: Double
    var m0: Double
    var m1: Double
    var ber: Double?

    /// Member seconds per reference second (1 unless the speed differs).
    var slope: Double { (m1 - m0) / (r1 - r0) }
    var referenceLength: Double { r1 - r0 }

    func memberTime(at r: Double) -> Double { m0 + (r - r0) * slope }
    func referenceTime(at m: Double) -> Double { r0 + (m - m0) / slope }
}

struct TimeMap: Equatable {
    enum Source: Equatable {
        /// From the pair's recorded segments.
        case segments
        /// Same bytes: the whole length matches.
        case identical
        /// No segments recorded; the whole length is assumed to match.
        case wholeLength
        /// No segments recorded; built from the pair's offset alone.
        case offsetOnly
        /// No pair with the reference; chained through another member.
        case chained
        case none
    }

    var pieces: [MapPiece]
    var source: Source
    /// The pieces are sample points of a comparison; what lies between them was not compared.
    var sampled = false

    static let none = TimeMap(pieces: [], source: .none)

    var isEmpty: Bool { pieces.isEmpty }

    static func identity(length: Double, source: Source) -> TimeMap {
        guard length > 0 else { return .none }
        return TimeMap(pieces: [MapPiece(r0: 0, r1: length, m0: 0, m1: length, ber: nil)], source: source)
    }

    /// The same content in the member, or nil when the reference time is outside every matched stretch.
    func memberTime(at r: Double) -> Double? {
        let tolerance = 1e-6
        var best: MapPiece?
        for piece in pieces where r >= piece.r0 - tolerance && r <= piece.r1 + tolerance {
            if best == nil || piece.referenceLength > best!.referenceLength { best = piece }
        }
        return best?.memberTime(at: r)
    }

    var matchedReferenceSeconds: Double { TimeMap.merge(pieces.map { $0.r0...$0.r1 }).reduce(0) { $0 + ($1.upperBound - $1.lowerBound) } }

    /// The map of `pair` seen from `reference`: which of a and b is the reference decides the orientation.
    static func direct(pair: PairRecord, reference: Int64, referenceDuration: Double?, memberDuration: Double?) -> TimeMap {
        guard pair.a == reference || pair.b == reference else { return .none }
        let referenceIsA = pair.a == reference
        let shared = min(referenceDuration ?? .infinity, memberDuration ?? .infinity)
        let length = shared.isFinite ? shared : 0
        // Same bytes: the whole length matches, whatever stretch the audio fingerprint happens to cover.
        if (pair.exact || pair.relation == "identical") && length > 0 {
            return identity(length: length, source: .identical)
        }
        var pieces = pair.segments.compactMap { s -> MapPiece? in
            let piece = referenceIsA
                ? MapPiece(r0: s.a0, r1: s.a1, m0: s.b0, m1: s.b1, ber: s.ber)
                : MapPiece(r0: s.b0, r1: s.b1, m0: s.a0, m1: s.a1, ber: s.ber)
            return piece.r1 > piece.r0 && piece.m1 > piece.m0 ? piece : nil
        }
        pieces.sort { ($0.r0, $0.m0) < ($1.r0, $1.m0) }
        if !pieces.isEmpty { return TimeMap(pieces: pieces, source: .segments, sampled: pair.sampled) }
        if let offset = pair.audioOffset, let dr = referenceDuration, let dm = memberDuration {
            // t_b = t_a + offset. Seen from b, the same moment in a is at t_b - offset.
            let shift = referenceIsA ? offset : -offset
            let r0 = max(0, -shift), r1 = min(dr, dm - shift)
            if r1 - r0 > 0.5 {
                return TimeMap(pieces: [MapPiece(r0: r0, r1: r1, m0: r0 + shift, m1: r1 + shift, ber: pair.audioBER)], source: .offsetOnly)
            }
        }
        if pair.relation == "same_video" {
            return identity(length: length, source: .wholeLength)
        }
        return .none
    }

    /// reference → x followed by x → member.
    static func chain(_ first: TimeMap, _ second: TimeMap) -> TimeMap {
        var pieces: [MapPiece] = []
        for p in first.pieces {
            for q in second.pieces {
                let x0 = max(p.m0, q.r0), x1 = min(p.m1, q.r1)
                guard x1 - x0 > 0.5 else { continue }
                let ber: Double? = [p.ber, q.ber].compactMap { $0 }.max()
                pieces.append(MapPiece(r0: p.referenceTime(at: x0), r1: p.referenceTime(at: x1),
                                       m0: q.memberTime(at: x0), m1: q.memberTime(at: x1), ber: ber))
            }
        }
        pieces.sort { ($0.r0, $0.m0) < ($1.r0, $1.m0) }
        return pieces.isEmpty ? .none : TimeMap(pieces: pieces, source: .chained, sampled: first.sampled || second.sampled)
    }

    /// Sorted, non-overlapping union of the ranges.
    static func merge(_ ranges: [ClosedRange<Double>]) -> [ClosedRange<Double>] {
        var result: [ClosedRange<Double>] = []
        for range in ranges.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if let last = result.last, range.lowerBound <= last.upperBound + 1e-6 {
                result[result.count - 1] = last.lowerBound...max(last.upperBound, range.upperBound)
            } else {
                result.append(range)
            }
        }
        return result
    }
}

// MARK: - Timeline

struct TimelineSpan: Identifiable, Equatable {
    enum Kind: Equatable {
        case matched
        case unmatched
        /// Between the sample points of a sampled comparison: not compared, not known to differ.
        case notCompared
        /// The file has no alignment with the reference.
        case unaligned
    }

    var id: Int
    /// Position on the shared axis, in seconds of the reference file.
    var x0: Double
    var x1: Double
    var kind: Kind
    /// The stretch of the file itself that the span shows.
    var fileStart: Double
    var fileEnd: Double
    var ber: Double?
}

struct TimelineExtra: Identifiable, Equatable {
    var id: Int
    var x: Double
    /// Seconds of this file's own content that have no room on the shared axis.
    var seconds: Double
}

struct TimelineRow: Identifiable, Equatable {
    var id: Int64
    var spans: [TimelineSpan]
    /// Reference content this file skips between two matched stretches.
    var cuts: [ClosedRange<Double>]
    var extras: [TimelineExtra]
    var aligned: Bool

    var extent: ClosedRange<Double>? {
        guard let lo = spans.map(\.x0).min(), let hi = spans.map(\.x1).max() else { return nil }
        return lo...hi
    }
}

// MARK: - Aligned thumbnails

enum SampleCell: Equatable {
    /// A stored keyframe: its index, its time in the file, and how far it is from the aligned time.
    case frame(index: Int, time: Double, delta: Double)
    /// The aligned time exists in the file, but no keyframe is close enough.
    case tooFar(target: Double)
    /// The content at this time is not in the file.
    case notCovered
    /// The file has no stored thumbnails.
    case noFrames
}

struct SampleColumn: Identifiable, Equatable {
    var id: Int
    /// Time in the reference file.
    var referenceTime: Double
    var cells: [Int64: SampleCell]
}

// MARK: - Group alignment

struct GroupAlignment: Equatable {
    static let sampleCount = 6
    /// A keyframe further than this from the aligned time is not shown.
    static let frameTolerance = 5.0

    var referenceID: Int64?
    var maps: [Int64: TimeMap] = [:]
    var rows: [TimelineRow] = []
    var axis: ClosedRange<Double> = 0...1
    var samples: [SampleColumn] = []
    /// Members whose thumbnails could not be aligned and are spaced evenly instead.
    var unalignedMembers: Set<Int64> = []

    static let empty = GroupAlignment()

    init() {}

    init(members: [GroupMember], pairs: [PairRecord], keeper: Int64?, kind: String) {
        guard let reference = members.first(where: { $0.id == keeper }) ?? members.first else { return }
        referenceID = reference.id
        let durations = Dictionary(uniqueKeysWithValues: members.map { ($0.id, $0.file.duration) })
        let referenceDuration = reference.file.duration

        // 1. A map from the reference to every other member.
        var maps: [Int64: TimeMap] = [:]
        if let d = referenceDuration, d > 0 { maps[reference.id] = .identity(length: d, source: .identical) }
        for member in members where member.id != reference.id {
            var map = TimeMap.none
            if kind == GroupKind.identical.rawValue {
                // Same bytes: the whole length matches, with or without recorded segments.
                let shared = min(referenceDuration ?? .infinity, member.file.duration ?? .infinity)
                map = .identity(length: shared.isFinite ? shared : 0, source: .identical)
            }
            if map.isEmpty, let pair = pairs.first(where: { $0.involves(reference.id, member.id) }) {
                map = .direct(pair: pair, reference: reference.id, referenceDuration: referenceDuration, memberDuration: member.file.duration)
            }
            maps[member.id] = map
        }
        // Members without a pair to the reference: chain through a member that has one.
        for member in members where member.id != reference.id && (maps[member.id]?.isEmpty ?? true) {
            for via in members where via.id != reference.id && via.id != member.id {
                guard let first = maps[via.id], !first.isEmpty, first.source != .chained,
                      let pair = pairs.first(where: { $0.involves(via.id, member.id) }) else { continue }
                let second = TimeMap.direct(pair: pair, reference: via.id, referenceDuration: durations[via.id] ?? nil,
                                            memberDuration: member.file.duration)
                let chained = TimeMap.chain(first, second)
                if !chained.isEmpty {
                    maps[member.id] = chained
                    break
                }
            }
        }
        self.maps = maps

        // 2. Timeline rows.
        var rows: [TimelineRow] = []
        let others = members.filter { $0.id != reference.id }
        let matchedOnReference = TimeMap.merge(others.flatMap { (maps[$0.id]?.pieces ?? []).map { $0.r0...$0.r1 } })
        let aligned = others.compactMap { maps[$0.id] }.filter { !$0.isEmpty }
        rows.append(GroupAlignment.referenceRow(id: reference.id, duration: referenceDuration, matched: matchedOnReference,
                                                sampled: !aligned.isEmpty && aligned.allSatisfy(\.sampled)))
        for member in others {
            rows.append(GroupAlignment.memberRow(id: member.id, map: maps[member.id] ?? .none, duration: member.file.duration))
        }
        self.rows = rows
        let extents = rows.compactMap(\.extent)
        if let lo = extents.map(\.lowerBound).min(), let hi = extents.map(\.upperBound).max(), hi > lo {
            axis = min(lo, 0)...hi
        }
        unalignedMembers = Set(others.filter { maps[$0.id]?.isEmpty ?? true }.map(\.id))

        // 3. Sample times for the aligned thumbnails.
        samples = GroupAlignment.samples(members: members, reference: reference, maps: maps, matched: matchedOnReference)
    }

    // MARK: Rows

    static func referenceRow(id: Int64, duration: Double?, matched: [ClosedRange<Double>], sampled: Bool = false) -> TimelineRow {
        let end = max(duration ?? 0, matched.last?.upperBound ?? 0)
        guard end > 0 else { return TimelineRow(id: id, spans: [], cuts: [], extras: [], aligned: true) }
        let gap: TimelineSpan.Kind = sampled ? .notCompared : .unmatched
        var spans: [TimelineSpan] = []
        var cursor = 0.0
        func add(_ x0: Double, _ x1: Double, _ kind: TimelineSpan.Kind) {
            guard x1 - x0 > 1e-3 else { return }
            spans.append(TimelineSpan(id: spans.count, x0: x0, x1: x1, kind: kind, fileStart: x0, fileEnd: x1, ber: nil))
        }
        for range in matched {
            let lo = max(0, range.lowerBound), hi = min(end, range.upperBound)
            guard hi > lo else { continue }
            add(cursor, lo, gap)
            add(lo, hi, .matched)
            cursor = hi
        }
        add(cursor, end, gap)
        return TimelineRow(id: id, spans: spans, cuts: [], extras: [], aligned: true)
    }

    /// Lays a member out in reference time: every matched stretch sits exactly under the same content
    /// of the reference, and the file's own unmatched parts are attached around the stretches.
    static func memberRow(id: Int64, map: TimeMap, duration: Double?) -> TimelineRow {
        let epsilon = 0.25
        guard !map.isEmpty else {
            let end = duration ?? 0
            let spans = end > 0 ? [TimelineSpan(id: 0, x0: 0, x1: end, kind: .unaligned, fileStart: 0, fileEnd: end, ber: nil)] : []
            return TimelineRow(id: id, spans: spans, cuts: [], extras: [], aligned: false)
        }
        var spans: [TimelineSpan] = []
        var cuts: [ClosedRange<Double>] = []
        var extras: [TimelineExtra] = []
        let gap: TimelineSpan.Kind = map.sampled ? .notCompared : .unmatched
        func add(_ x0: Double, _ x1: Double, _ kind: TimelineSpan.Kind, _ f0: Double, _ f1: Double, _ ber: Double? = nil) {
            guard x1 - x0 > 1e-3 else { return }
            spans.append(TimelineSpan(id: spans.count, x0: x0, x1: x1, kind: kind, fileStart: f0, fileEnd: f1, ber: ber))
        }
        for piece in map.pieces {
            add(piece.r0, piece.r1, .matched, piece.m0, piece.m1, piece.ber)
        }
        // The file's own timeline, in its own order.
        let ordered = map.pieces.sorted { $0.m0 < $1.m0 }
        if let first = ordered.first, first.m0 > epsilon {
            add(first.r0 - first.m0 / first.slope, first.r0, gap, 0, first.m0)
        }
        if let last = ordered.last, let duration, duration - last.m1 > epsilon {
            add(last.r1, last.r1 + (duration - last.m1) / last.slope, gap, last.m1, duration)
        }
        for (p, q) in zip(ordered, ordered.dropFirst()) {
            let fileGap = q.m0 - p.m1
            let axisGap = q.r0 - p.r1
            if fileGap > epsilon {
                let needed = fileGap / p.slope
                if axisGap >= needed - epsilon {
                    add(p.r1, p.r1 + needed, gap, p.m1, q.m0)
                    if axisGap - needed > epsilon { cuts.append((p.r1 + needed)...q.r0) }
                } else if axisGap > epsilon {
                    // More unmatched content than the axis has room for.
                    add(p.r1, q.r0, gap, p.m1, q.m0)
                    extras.append(TimelineExtra(id: extras.count, x: (p.r1 + q.r0) / 2, seconds: fileGap - axisGap * p.slope))
                } else {
                    extras.append(TimelineExtra(id: extras.count, x: axisGap < 0 ? p.r1 : (p.r1 + q.r0) / 2, seconds: fileGap))
                }
            } else if axisGap > epsilon {
                cuts.append(p.r1...q.r0)
            }
        }
        return TimelineRow(id: id, spans: spans, cuts: cuts, extras: extras, aligned: true)
    }

    // MARK: Samples

    static func samples(members: [GroupMember], reference: GroupMember, maps: [Int64: TimeMap],
                        matched: [ClosedRange<Double>]) -> [SampleColumn] {
        // Sample where content is shared; with no alignment at all, sample the reference's whole length.
        var ranges = matched
        if ranges.isEmpty, let d = reference.file.duration ?? reference.frames?.time(of: (reference.frames?.count ?? 1) - 1), d > 0 {
            ranges = [0...d]
        }
        let total = ranges.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) }
        guard total > 0 else { return [] }
        let count = max(1, min(sampleCount, Int(total / 4)))
        let half = total / Double(count) / 2

        /// Position `distance` seconds into the matched ranges, skipping the gaps between them.
        func position(_ distance: Double) -> (time: Double, range: ClosedRange<Double>) {
            var left = distance
            for range in ranges {
                let length = range.upperBound - range.lowerBound
                if left <= length { return (range.lowerBound + left, range) }
                left -= length
            }
            return (ranges[ranges.count - 1].upperBound, ranges[ranges.count - 1])
        }

        func cost(at time: Double) -> Double {
            var cost = 0.0
            for member in members {
                let map = member.id == reference.id ? nil : maps[member.id]
                if let map, map.isEmpty { continue }
                guard let target = member.id == reference.id ? time : map?.memberTime(at: time) else {
                    cost += 6
                    continue
                }
                guard let frames = member.frames, let hit = frames.nearestFrame(to: target, tolerance: .infinity) else {
                    cost += 6
                    continue
                }
                // The reference counts a little more, so that ties go to one of its own keyframes.
                cost += min(abs(hit.delta), 6) * (member.id == reference.id ? 1.25 : 1)
                if frames.quality(of: hit.index) < 25 { cost += 1.5 }
            }
            return cost
        }

        /// How far into the matched ranges a reference time lies; nil when it is outside all of them.
        func distance(of time: Double) -> Double? {
            var before = 0.0
            for range in ranges {
                if time >= range.lowerBound - 0.01 && time <= range.upperBound + 0.01 {
                    return before + min(max(time - range.lowerBound, 0), range.upperBound - range.lowerBound)
                }
                before += range.upperBound - range.lowerBound
            }
            return nil
        }

        // Prefer moments where the reference has a stored keyframe, so its own thumbnail is exact, and
        // among those the ones where every other file has a keyframe close to the same moment.
        struct Candidate {
            var time: Double
            var distance: Double
            var cost: Double
        }
        var candidates: [Candidate] = []
        if let frames = reference.frames {
            for k in 0..<frames.count {
                guard let time = frames.time(of: k), let d = distance(of: time) else { continue }
                candidates.append(Candidate(time: time, distance: d, cost: cost(at: time)))
            }
        }
        var times: [Double] = []
        if candidates.isEmpty {
            times = (0..<count).map { position((Double($0) + 0.5) / Double(count) * total).time }
        } else {
            // One per stretch of the matched length where possible, so the samples spread out.
            let bucket = total / Double(count)
            var chosen: [Candidate] = []
            for i in 0..<count {
                let centre = (Double(i) + 0.5) * bucket
                let inside = candidates.filter { $0.distance >= Double(i) * bucket && ($0.distance < Double(i + 1) * bucket || i == count - 1) }
                if let best = inside.min(by: { $0.cost + 0.5 * abs($0.distance - centre) / half < $1.cost + 0.5 * abs($1.distance - centre) / half }) {
                    chosen.append(best)
                }
            }
            // Stretches without a keyframe: fill up from the best of the rest, keeping some distance.
            if chosen.count < count {
                let spacing = min(bucket / 2, 4)
                for candidate in candidates.sorted(by: { $0.cost < $1.cost }) {
                    if chosen.count >= count { break }
                    if chosen.allSatisfy({ abs($0.distance - candidate.distance) >= spacing }) { chosen.append(candidate) }
                }
            }
            times = chosen.map(\.time).sorted()
        }

        var columns: [SampleColumn] = []
        for (i, best) in times.enumerated() {
            var cells: [Int64: SampleCell] = [:]
            for member in members {
                let map = maps[member.id] ?? .none
                let target: Double?
                if member.id == reference.id {
                    target = best
                } else if map.isEmpty {
                    // Not aligned: the same fraction of the file's own length.
                    let fraction = (Double(i) + 0.5) / Double(times.count)
                    let length = member.file.duration ?? member.frames.flatMap { $0.time(of: $0.count - 1) } ?? 0
                    target = length > 0 ? fraction * length : nil
                } else {
                    target = map.memberTime(at: best)
                }
                guard let frames = member.frames, frames.count > 0 else {
                    cells[member.id] = .noFrames
                    continue
                }
                guard let target else {
                    cells[member.id] = .notCovered
                    continue
                }
                let tolerance = map.isEmpty && member.id != reference.id ? Double.infinity : frameTolerance
                if let hit = frames.nearestFrame(to: target, tolerance: tolerance) {
                    cells[member.id] = .frame(index: hit.index, time: target + hit.delta, delta: hit.delta)
                } else {
                    cells[member.id] = .tooFar(target: target)
                }
            }
            columns.append(SampleColumn(id: i, referenceTime: best, cells: cells))
        }
        return columns
    }
}

// MARK: - Evidence, oriented for display

/// A pair with its two files in display order (the reference first when it is part of the pair).
struct PairEvidence: Identifiable, Equatable {
    var pair: PairRecord
    var first: Int64
    var second: Int64

    var id: Int64 { pair.id }
    var firstIsA: Bool { pair.a == first }

    init(pair: PairRecord, reference: Int64?, order: [Int64]) {
        self.pair = pair
        let rankA = order.firstIndex(of: pair.a) ?? Int.max
        let rankB = order.firstIndex(of: pair.b) ?? Int.max
        if pair.b == reference || (pair.a != reference && rankB < rankA) {
            first = pair.b
            second = pair.a
        } else {
            first = pair.a
            second = pair.b
        }
    }

    var coverageFirst: Double? { firstIsA ? pair.audioCovA : pair.audioCovB }
    var coverageSecond: Double? { firstIsA ? pair.audioCovB : pair.audioCovA }

    /// Seconds to add to a time in the first file to reach the same moment in the second.
    var offsetToSecond: Double? {
        guard let offset = pair.audioOffset else { return nil }
        return firstIsA ? offset : -offset
    }

    /// Length of the second file's matched content relative to the first's, from the main segment.
    var measuredSpeed: Double? {
        guard let main = pair.segments.max(by: { ($0.a1 - $0.a0) < ($1.a1 - $1.a0) }) else { return nil }
        let a = main.a1 - main.a0, b = main.b1 - main.b0
        guard a > 0, b > 0 else { return nil }
        // A file that plays the same content in less time runs faster.
        return firstIsA ? a / b : b / a
    }
}
