import Foundation

/// What a Compare window is opened with: two files and how their times correspond.
///
/// Plain values only, so SwiftUI can hand it to a window and bring the same window forward when
/// the same two files are asked for again.
struct CompareRequest: Codable, Hashable, Identifiable {
    struct Side: Codable, Hashable {
        var fileID: Int64
        var path: String
        var name: String
        var duration: Double?
        var letter: String
    }

    struct Piece: Codable, Hashable {
        var r0: Double
        var r1: Double
        var m0: Double
        var m1: Double
    }

    /// The file whose time the scrubber shows.
    var reference: Side
    var member: Side
    /// Reference time r0...r1 is member time m0...m1.
    var pieces: [Piece]
    /// Reference times of the sampled frames.
    var markers: [Double]
    /// False when no alignment is recorded and both files simply start together.
    var aligned: Bool

    var id: String { "\(reference.fileID)-\(member.fileID)" }

    var map: TimeMap {
        TimeMap(pieces: pieces.map { MapPiece(r0: $0.r0, r1: $0.r1, m0: $0.m0, m1: $0.m1, ber: nil) }, source: aligned ? .segments : .wholeLength)
    }

    /// Two files of a group. `first` gives the time axis.
    init?(detail: GroupDetail, first: Int64, second: Int64) {
        guard first != second, let a = detail.member(first), let b = detail.member(second) else { return nil }
        var map = TimeMap.none
        var markers: [Double] = []
        if first == detail.referenceID {
            map = detail.alignment.maps[second] ?? .none
            markers = detail.alignment.samples.map(\.referenceTime)
        }
        if map.isEmpty {
            // Not the group's reference, or no map from it: align the two files by their own pair.
            let pairs = detail.pairs.filter { $0.involves(first, second) }
            let alignment = GroupAlignment(members: [a, b], pairs: pairs, keeper: first, kind: detail.group.kind)
            map = alignment.maps[second] ?? .none
            markers = alignment.samples.map(\.referenceTime)
        }
        self.init(reference: a, member: b, letters: (detail.letter(for: first), detail.letter(for: second)), map: map, markers: markers)
    }

    init(reference: GroupMember, member: GroupMember, letters: (String, String), map: TimeMap, markers: [Double]) {
        self.reference = Side(fileID: reference.id, path: reference.file.path, name: reference.file.name, duration: reference.file.duration, letter: letters.0)
        self.member = Side(fileID: member.id, path: member.file.path, name: member.file.name, duration: member.file.duration, letter: letters.1)
        if map.isEmpty {
            // Nothing recorded: both start at 0 and run for the shorter one's length.
            let length = min(reference.file.duration ?? .infinity, member.file.duration ?? .infinity)
            let shared = length.isFinite && length > 0 ? length : max(reference.file.duration ?? 0, member.file.duration ?? 0, 1)
            pieces = [Piece(r0: 0, r1: shared, m0: 0, m1: shared)]
            aligned = false
        } else {
            pieces = map.pieces.map { Piece(r0: $0.r0, r1: $0.r1, m0: $0.m0, m1: $0.m1) }
            aligned = true
        }
        let range = (pieces.map(\.r0).min() ?? 0)...(pieces.map(\.r1).max() ?? 0)
        self.markers = markers.filter { range.contains($0) }.sorted()
    }
}
