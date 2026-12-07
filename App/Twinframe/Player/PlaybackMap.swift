import Foundation

// The arithmetic of side-by-side playback: where the second file has to be for a time in the
// first, and which stretch of a file a preview clip covers. No players in here; the self-test
// checks it against hand-computed cases.

/// Where the member file should be for a moment in the reference file.
enum MemberPosition: Equatable {
    /// It shows `time` and runs at `rate` of its own seconds per reference second.
    case playing(time: Double, rate: Double)
    /// The reference shows content this file lacks. It waits at `time` until the reference reaches `resumeAt`.
    case waiting(time: Double, resumeAt: Double)
    /// Past the last matched stretch: it rests at `time`.
    case ended(time: Double)

    var time: Double {
        switch self {
        case .playing(let time, _), .waiting(let time, _), .ended(let time): return time
        }
    }

    var isPlaying: Bool {
        if case .playing = self { return true }
        return false
    }
}

struct PlaybackMap: Equatable {
    /// The largest difference between where the member is and where it should be before it is put back in step.
    static let driftTolerance = 0.15

    /// Matched stretches, in reference order.
    var pieces: [MapPiece]
    /// What the scrubber covers, in reference time: from the first matched moment to the last.
    var range: ClosedRange<Double>
    /// Reference times of the sampled frames, ascending.
    var markers: [Double]

    init(map: TimeMap, markers: [Double] = []) {
        pieces = map.pieces.filter { $0.r1 > $0.r0 && $0.m1 > $0.m0 }.sorted { ($0.r0, $0.m0) < ($1.r0, $1.m0) }
        let lower = pieces.map(\.r0).min() ?? 0
        let upper = pieces.map(\.r1).max() ?? 0
        range = lower...max(lower, upper)
        self.markers = markers.filter { $0 >= lower && $0 <= max(lower, upper) }.sorted()
    }

    var isEmpty: Bool { pieces.isEmpty }
    var length: Double { range.upperBound - range.lowerBound }

    func clamp(_ reference: Double) -> Double {
        min(range.upperBound, max(range.lowerBound, reference))
    }

    func position(at reference: Double) -> MemberPosition {
        let tolerance = 1e-6
        // Inside a matched stretch; where two overlap, the longer one counts, as on the timeline.
        var best: MapPiece?
        for piece in pieces where reference >= piece.r0 - tolerance && reference <= piece.r1 + tolerance {
            if best == nil || piece.referenceLength > best!.referenceLength { best = piece }
        }
        if let best {
            return .playing(time: best.memberTime(at: min(best.r1, max(best.r0, reference))), rate: best.slope)
        }
        // Between two stretches, or before the first: the member waits at the start of the next.
        if let next = pieces.first(where: { $0.r0 > reference }) {
            return .waiting(time: next.m0, resumeAt: next.r0)
        }
        return .ended(time: pieces.last?.m1 ?? 0)
    }

    /// The reference time that shows this member time; nil when the member time is not matched.
    func referenceTime(forMember member: Double) -> Double? {
        let tolerance = 1e-6
        var best: MapPiece?
        for piece in pieces where member >= piece.m0 - tolerance && member <= piece.m1 + tolerance {
            if best == nil || piece.referenceLength > best!.referenceLength { best = piece }
        }
        return best?.referenceTime(at: member)
    }

    /// The reference time `seconds` later (or earlier), kept inside the scrubber's range.
    func stepped(from reference: Double, by seconds: Double) -> Double {
        clamp(reference + seconds)
    }

    /// The next sampled-frame marker after `reference`.
    func marker(after reference: Double) -> Double? {
        markers.first { $0 > reference + 0.25 }
    }

    /// The marker before `reference`. Shortly after a marker, this is the one before it, so that
    /// pressing the key twice goes back two.
    func marker(before reference: Double) -> Double? {
        markers.last { $0 < reference - 1.0 }
    }

    /// Where to seek the member to put it back in step, or nil while it is within the tolerance.
    static func correction(memberTime: Double, expected: MemberPosition, tolerance: Double = driftTolerance) -> Double? {
        abs(memberTime - expected.time) > tolerance ? expected.time : nil
    }
}

/// The stretch of a file that a preview clip covers.
///
/// Previews are cut on a 30-second grid and are 60 seconds long, so neighbouring ones overlap by
/// half and a moment that was shown before is found in the cache again.
struct PreviewWindow: Equatable, Hashable {
    static let length = 60.0
    static let grid = 30.0
    /// The clip starts at least this long before the moment that was asked for.
    static let lead = 10.0

    /// File time of the clip's first frame.
    var start: Double
    var duration: Double
    /// The clip runs to the end of the file: there is no later clip to move on to.
    var isLast = false

    var end: Double { start + duration }

    static func around(_ fileTime: Double, fileDuration: Double?) -> PreviewWindow {
        var start = max(0, ((max(0, fileTime) - lead) / grid).rounded(.down) * grid)
        var duration = length
        var isLast = false
        if let fileDuration, fileDuration > 0 {
            // Near the end, start early enough for a clip worth playing.
            while start > 0, fileDuration - start < grid { start = max(0, start - grid) }
            duration = max(1, min(length, fileDuration - start))
            isLast = start + length >= fileDuration - 0.01
        }
        return PreviewWindow(start: start, duration: duration, isLast: isLast)
    }

    /// The clip holds this moment. Except in the file's last clip, the final quarter second
    /// belongs to the next one, so that playback moves on before the clip runs out.
    func contains(_ fileTime: Double) -> Bool {
        guard fileTime >= start - 0.05 else { return false }
        return isLast || fileTime < end - 0.25
    }

    /// The clip that follows this one in playback.
    func next(fileDuration: Double?) -> PreviewWindow? {
        isLast ? nil : PreviewWindow.around(end - 0.25, fileDuration: fileDuration)
    }

    func clipTime(forFile fileTime: Double) -> Double {
        min(max(0, fileTime - start), duration)
    }

    func fileTime(forClip clipTime: Double) -> Double {
        start + clipTime
    }
}
