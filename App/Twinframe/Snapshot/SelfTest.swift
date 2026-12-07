import AppKit
import Foundation

/// `Twinframe --selftest`: checks the app's logic against hand-computed cases, and confirms
/// that every SF Symbol the app names exists on this system. Prints the checks that fail, and all
/// of them with `--verbose`.
///
/// The alignment arithmetic is in this file; removal, put back and deletion are in
/// SelfTestRemoval.swift (on real files in a temporary folder); the review queue, the engine's
/// replies and the player's time mapping are in SelfTestReview.swift.
enum SelfTest {
    private static var failed = 0
    private static var passed = 0

    /// With `--verbose`, every check is printed, not only the ones that fail.
    private static var verbose = false

    static func check(_ name: String, _ condition: Bool, _ detail: @autoclosure () -> String = "") {
        if condition {
            passed += 1
            if verbose { print("ok    \(name)") }
        } else {
            failed += 1
            print("FAIL  \(name)  \(detail())")
        }
    }

    static func close(_ a: Double?, _ b: Double, _ tolerance: Double = 1e-6) -> Bool {
        guard let a else { return false }
        return abs(a - b) <= tolerance
    }

    static func run(verbose: Bool = false) -> Int32 {
        self.verbose = verbose
        orientation()
        speed()
        cutsAndInsertions()
        chaining()
        fallbacks()
        frames()
        evidence()
        samples()
        MainActor.assumeIsolated { selection() }
        MainActor.assumeIsolated { openGroups() }
        formats()
        symbols()
        removalTests()
        reviewEngineAndPlayerTests()
        print("\(passed) checks passed, \(failed) failed")
        return failed == 0 ? 0 : 1
    }

    private static func segment(_ a0: Double, _ a1: Double, _ b0: Double, _ b1: Double) -> Segment {
        Segment(a0: a0, a1: a1, b0: b0, b1: b1, ber: 0.03)
    }

    // A pair is stored with a < b; a moment t in a is at t + offset in b.
    private static func orientation() {
        // File 1 (400 s) contains file 2 (200 s) from 100 s on: offset is -100.
        let pair = PairRecord(id: 1, a: 1, b: 2, relation: "b_in_a", segments: [segment(100, 300, 0, 200)], audioOffset: -100)

        let fromA = TimeMap.direct(pair: pair, reference: 1, referenceDuration: 400, memberDuration: 200)
        check("reference a: time 150 in a is 50 in b", close(fromA.memberTime(at: 150), 50))
        check("reference a: time 50 in a is outside the match", fromA.memberTime(at: 50) == nil)
        let rowB = GroupAlignment.memberRow(id: 2, map: fromA, duration: 200)
        check("reference a: b is drawn from 100 to 300", rowB.spans.count == 1 && rowB.spans[0].x0 == 100 && rowB.spans[0].x1 == 300 && rowB.spans[0].kind == .matched, "\(rowB.spans)")
        let rowA = GroupAlignment.referenceRow(id: 1, duration: 400, matched: [100...300])
        check("reference a: a is unmatched, matched, unmatched",
              rowA.spans.map(\.kind) == [.unmatched, .matched, .unmatched] && rowA.spans.map(\.x1) == [100, 300, 400], "\(rowA.spans)")

        let fromB = TimeMap.direct(pair: pair, reference: 2, referenceDuration: 200, memberDuration: 400)
        check("reference b: time 50 in b is 150 in a", close(fromB.memberTime(at: 50), 150))
        let rowA2 = GroupAlignment.memberRow(id: 1, map: fromB, duration: 400)
        let kinds = rowA2.spans.sorted { $0.x0 < $1.x0 }
        check("reference b: a runs from -100 to 300 on b's axis",
              kinds.map(\.x0) == [-100, 0, 200] && kinds.map(\.x1) == [0, 200, 300]
              && kinds.map(\.kind) == [.unmatched, .matched, .unmatched], "\(kinds)")
        check("reference b: the lead-in is a's first 100 s", kinds.first?.fileStart == 0 && kinds.first?.fileEnd == 100)
    }

    private static func speed() {
        // b is the same 2400 s of content played 25/24 faster: 2304 s.
        let pair = PairRecord(id: 2, a: 1, b: 2, relation: "same_video", segments: [segment(0, 2400, 0, 2304)], audioOffset: 0, audioSpeed: 25.0 / 24.0)
        let fromA = TimeMap.direct(pair: pair, reference: 1, referenceDuration: 2400, memberDuration: 2304)
        check("speed: 1200 in a is 1152 in b", close(fromA.memberTime(at: 1200), 1152))
        let row = GroupAlignment.memberRow(id: 2, map: fromA, duration: 2304)
        check("speed: b is stretched over a's whole length", row.spans.count == 1 && row.spans[0].x0 == 0 && close(row.spans[0].x1, 2400), "\(row.spans)")
        let fromB = TimeMap.direct(pair: pair, reference: 2, referenceDuration: 2304, memberDuration: 2400)
        check("speed: 1152 in b is 1200 in a", close(fromB.memberTime(at: 1152), 1200))
        let evidence = PairEvidence(pair: pair, reference: 1, order: [1, 2])
        check("speed: the second file runs 25/24 faster", close(evidence.measuredSpeed, 25.0 / 24.0, 1e-9))
        let swapped = PairEvidence(pair: pair, reference: 2, order: [2, 1])
        check("speed: seen from b, a runs slower", close(swapped.measuredSpeed, 24.0 / 25.0, 1e-9))
    }

    private static func cutsAndInsertions() {
        // b lacks a's 600...900.
        let cut = PairRecord(id: 3, a: 1, b: 2, relation: "b_in_a", segments: [segment(0, 600, 0, 600), segment(900, 1500, 600, 1200)])
        let map = TimeMap.direct(pair: cut, reference: 1, referenceDuration: 1500, memberDuration: 1200)
        let row = GroupAlignment.memberRow(id: 2, map: map, duration: 1200)
        check("cut: two matched stretches under the same content", row.spans.map(\.x0) == [0, 900] && row.spans.map(\.x1) == [600, 1500], "\(row.spans)")
        check("cut: one gap from 600 to 900", row.cuts == [600...900] && row.extras.isEmpty, "\(row.cuts)")
        check("cut: 1000 in a is 700 in b", close(map.memberTime(at: 1000), 700))
        check("cut: 700 in a is not in b", map.memberTime(at: 700) == nil)
        check("cut: 1200 s of a are matched", close(map.matchedReferenceSeconds, 1200))

        // b has 60 s of its own between two stretches that are contiguous in a.
        let inserted = PairRecord(id: 4, a: 1, b: 2, relation: "a_in_b", segments: [segment(0, 600, 0, 600), segment(600, 1200, 660, 1260)])
        let map2 = TimeMap.direct(pair: inserted, reference: 1, referenceDuration: 1200, memberDuration: 1260)
        let row2 = GroupAlignment.memberRow(id: 2, map: map2, duration: 1260)
        check("insertion: a marker for 60 s at 600", row2.extras.count == 1 && close(row2.extras.first?.seconds, 60) && close(row2.extras.first?.x, 600), "\(row2.extras)")
        check("insertion: no cut", row2.cuts.isEmpty)

        // b has a 45 s intro and a 30 s outro around a.
        let padded = PairRecord(id: 5, a: 1, b: 2, relation: "a_in_b", segments: [segment(0, 1000, 45, 1045)], audioOffset: 45)
        let row3 = GroupAlignment.memberRow(id: 2, map: .direct(pair: padded, reference: 1, referenceDuration: 1000, memberDuration: 1075), duration: 1075)
        let sorted = row3.spans.sorted { $0.x0 < $1.x0 }
        check("intro and outro: b runs from -45 to 1030", sorted.map(\.x0) == [-45, 0, 1000] && sorted.map(\.x1) == [0, 1000, 1030], "\(sorted)")
    }

    private static func chaining() {
        let first = PairRecord(id: 6, a: 1, b: 2, relation: "same_video", segments: [segment(0, 100, 10, 110)])
        let second = PairRecord(id: 7, a: 2, b: 3, relation: "same_video", segments: [segment(10, 110, 0, 100)])
        let oneToTwo = TimeMap.direct(pair: first, reference: 1, referenceDuration: 100, memberDuration: 120)
        let twoToThree = TimeMap.direct(pair: second, reference: 2, referenceDuration: 120, memberDuration: 100)
        let chained = TimeMap.chain(oneToTwo, twoToThree)
        check("chain: 50 in file 1 is 50 in file 3", close(chained.memberTime(at: 50), 50) && chained.source == .chained, "\(chained)")
        check("no pair with the reference gives no map", TimeMap.direct(pair: second, reference: 1, referenceDuration: 100, memberDuration: 100).isEmpty)
    }

    private static func fallbacks() {
        let offsetOnly = PairRecord(id: 8, a: 1, b: 2, relation: "a_in_b", segments: [], audioOffset: 45)
        let fromA = TimeMap.direct(pair: offsetOnly, reference: 1, referenceDuration: 1000, memberDuration: 1045)
        check("offset only, reference a", fromA.pieces.count == 1 && fromA.pieces[0].r0 == 0 && fromA.pieces[0].r1 == 1000
              && fromA.pieces[0].m0 == 45 && fromA.source == .offsetOnly, "\(fromA)")
        let fromB = TimeMap.direct(pair: offsetOnly, reference: 2, referenceDuration: 1045, memberDuration: 1000)
        check("offset only, reference b", fromB.pieces.count == 1 && fromB.pieces[0].r0 == 45 && fromB.pieces[0].r1 == 1045
              && fromB.pieces[0].m0 == 0, "\(fromB)")
        let exact = PairRecord(id: 9, a: 1, b: 2, relation: "identical", segments: [], exact: true)
        let identical = TimeMap.direct(pair: exact, reference: 2, referenceDuration: 300, memberDuration: 300)
        check("identical: whole length", identical.pieces.count == 1 && identical.pieces[0].r1 == 300 && identical.source == .identical)
        // The matcher records the stretch the audio fingerprint covers; same bytes still means the whole length.
        let exactWithSegment = PairRecord(id: 13, a: 1, b: 2, relation: "identical", segments: [segment(0, 113, 0, 113)], exact: true)
        let whole = TimeMap.direct(pair: exactWithSegment, reference: 1, referenceDuration: 115.7, memberDuration: 115.7)
        check("identical with a shorter segment: still the whole length", whole.pieces.count == 1 && whole.pieces[0].r1 == 115.7, "\(whole)")
        check("merge", TimeMap.merge([5...9, 0...3, 2...6, 20...30]) == [0...9, 20...30])
        let evidence = PairRecord.parseEvidence(#"{"segments": [{"a0": 1, "a1": 5.5, "b0": 0, "b1": 4.5, "ber": 0.02}, {"a0": 9, "a1": 9, "b0": 1, "b1": 2}], "notes": ["x"], "sampled": true, "mirrored": false, "visual_close": 1.0}"#)
        check("evidence json", evidence.segments.count == 1 && evidence.segments[0].a1 == 5.5 && evidence.notes == ["x"], "\(evidence)")
        check("evidence flags: only true booleans", evidence.flags == ["sampled"], "\(evidence.flags)")

        // A sampled comparison: two 20 s samples of two equal files; the rest was not compared.
        var sampledPair = PairRecord(id: 12, a: 1, b: 2, relation: "same_video", segments: [segment(100, 120, 100, 120), segment(500, 520, 500, 520)])
        sampledPair.sampled = true
        let sampledMap = TimeMap.direct(pair: sampledPair, reference: 1, referenceDuration: 600, memberDuration: 600)
        let sampledRow = GroupAlignment.memberRow(id: 2, map: sampledMap, duration: 600).spans.sorted { $0.x0 < $1.x0 }
        check("sampled: gaps are not compared, not unmatched",
              sampledRow.map(\.kind) == [.notCompared, .matched, .notCompared, .matched, .notCompared] && sampledRow.last?.x1 == 600, "\(sampledRow)")
        let sampledReference = GroupAlignment.referenceRow(id: 1, duration: 600, matched: [100...120, 500...520], sampled: true)
        check("sampled: the reference too", sampledReference.spans.map(\.kind) == [.notCompared, .matched, .notCompared, .matched, .notCompared])
    }

    private static func frames() {
        let index = FrameIndex(fileID: 1, width: 288, height: 162, pts: [0, 4, 8, 12], offsets: [0, 10, 25, 45, 70], quality: [5, 80, 80, 80], packPath: nil)
        check("nearest frame", index.nearestFrame(to: 5.1, tolerance: 5)?.index == 1 && close(index.nearestFrame(to: 5.1, tolerance: 5)?.delta, -1.1, 1e-5))
        check("nearest frame beyond the tolerance", index.nearestFrame(to: 30, tolerance: 5) == nil)
        check("nearest frame before the first", index.nearestFrame(to: -2, tolerance: 5)?.index == 0)
        check("byte range", index.byteRange(of: 2)?.offset == 25 && index.byteRange(of: 2)?.length == 20 && index.byteRange(of: 4) == nil)
        check("representative frame skips the featureless one", index.representativeIndex == 1, "\(String(describing: index.representativeIndex))")
    }

    private static func evidence() {
        var pair = PairRecord(id: 10, a: 1, b: 2, relation: "a_in_b", segments: [], audioOffset: 45)
        pair.audioCovA = 1.0
        pair.audioCovB = 0.6
        let keeperIsB = PairEvidence(pair: pair, reference: 2, order: [2, 1])
        check("evidence: the reference comes first", keeperIsB.first == 2 && keeperIsB.second == 1)
        check("evidence: coverage follows the files", keeperIsB.coverageFirst == 0.6 && keeperIsB.coverageSecond == 1.0)
        check("evidence: offset is reversed", keeperIsB.offsetToSecond == -45)
        let keeperIsA = PairEvidence(pair: pair, reference: 1, order: [1, 2])
        check("evidence: offset as stored", keeperIsA.offsetToSecond == 45 && keeperIsA.coverageFirst == 1.0)
    }

    private static func samples() {
        // Two files, the second shifted by 10 s; keyframes every 5 s in both.
        func member(_ id: Int64, duration: Double) -> GroupMember {
            let row = FrameIndex(fileID: id, width: 288, height: 162, pts: stride(from: 0, to: Float(duration), by: 5).map { $0 },
                                 offsets: (0...Int(duration / 5)).map { UInt64($0 * 100) }, quality: [], packPath: nil)
            var file = FileRecord.placeholder(id: id, name: "file \(id)")
            file.duration = duration
            return GroupMember(file: file, role: nil, rank: nil, qualityScore: nil, note: nil, frames: row)
        }
        let members = [member(1, duration: 600), member(2, duration: 300)]
        let pair = PairRecord(id: 11, a: 1, b: 2, relation: "b_in_a", segments: [segment(110, 410, 0, 300)], audioOffset: -110)
        let alignment = GroupAlignment(members: members, pairs: [pair], keeper: 1, kind: "contained")
        check("samples: six columns", alignment.samples.count == 6, "\(alignment.samples.count)")
        check("samples: inside the matched range", alignment.samples.allSatisfy { $0.referenceTime >= 110 && $0.referenceTime <= 410 })
        var aligned = true
        for column in alignment.samples {
            guard case .frame(_, let t1, _) = column.cells[1] ?? .noFrames, case .frame(_, let t2, _) = column.cells[2] ?? .noFrames else {
                aligned = false
                continue
            }
            if abs((t1 - 110) - t2) > 0.001 { aligned = false }
        }
        check("samples: both rows show the same moment", aligned, "\(alignment.samples)")
        check("axis covers both files", alignment.axis == 0...600, "\(alignment.axis)")

        // Sparse keyframes: the reference has only three, all inside the match; the samples use them.
        var sparse = members
        sparse[0].frames = FrameIndex(fileID: 1, width: 288, height: 162, pts: [130, 250, 395], offsets: [0, 1, 2, 3], quality: [], packPath: nil)
        let sparseAlignment = GroupAlignment(members: sparse, pairs: [pair], keeper: 1, kind: "contained")
        check("samples: sparse keyframes are all used", sparseAlignment.samples.map(\.referenceTime) == [130, 250, 395], "\(sparseAlignment.samples.map(\.referenceTime))")

        let swapped = GroupAlignment(members: members.reversed(), pairs: [pair], keeper: 2, kind: "contained")
        check("keeper b: a starts 110 s before b", swapped.axis.lowerBound == -110 && swapped.axis.upperBound == 490, "\(swapped.axis)")

        let unrelated = GroupAlignment(members: members, pairs: [], keeper: 1, kind: "overlap")
        check("no pair: the member is unaligned", unrelated.unalignedMembers == [2] && unrelated.rows[1].aligned == false)
        let identical = GroupAlignment(members: [member(1, duration: 300), member(2, duration: 300)], pairs: [], keeper: 1, kind: "identical")
        check("identical without pairs: full-length match", identical.rows.allSatisfy { $0.spans.count == 1 && $0.spans[0].kind == .matched })
    }

    @MainActor
    private static func selection() {
        func group(_ id: Int64, _ files: [Int64]) -> GroupSummary {
            GroupSummary(id: id, kind: "identical", nFiles: files.count, totalSize: 0, reclaimable: 0, keeper: files.first, confidence: 1,
                         signals: [], reason: nil, potentialReclaimable: nil,
                         members: files.map { GroupMemberName(fileID: $0, name: "f\($0)", relPath: "f\($0)") })
        }
        let model = AppModel(blurThumbnails: false, persistsSettings: false)
        let before = [group(1, [10, 11]), group(2, [20, 21, 22])]
        model.selectedGroupID = 2
        model.rememberSelection(in: before)
        // The matcher rewrote the groups: new ids, the selected group gained a file.
        model.reconcileSelection(with: [group(7, [20, 21, 22, 23]), group(8, [10, 11])])
        check("selection follows the files to the new id", model.selectedGroupID == 7, "\(String(describing: model.selectedGroupID))")
        // Same id, but now a different group: follow the files, not the number.
        model.reconcileSelection(with: [group(7, [10, 11]), group(9, [20, 21, 22, 23])])
        check("selection ignores a reused id", model.selectedGroupID == 9, "\(String(describing: model.selectedGroupID))")
        model.reconcileSelection(with: [group(7, [10, 11])])
        check("selection is dropped when the group is gone", model.selectedGroupID == nil)
        model.reconcileSelection(with: [group(7, [10, 11]), group(9, [20, 21])])
        check("a dropped selection does not come back", model.selectedGroupID == nil)

        // A group that was dealt with (its other files removed) leaves the list while it is still one of the
        // matcher's groups: the selection goes on with the group that followed it in the list.
        let list = [group(1, [10, 11]), group(2, [20, 21]), group(3, [30, 31]), group(4, [40, 41])]
        let walk = AppModel(blurThumbnails: false, persistsSettings: false)
        walk.selectedGroupID = 2
        walk.rememberSelection(in: list)
        walk.reconcileSelection(with: [list[0], list[2], list[3]], before: list, all: list)
        check("a dealt-with group hands the selection to the next in the list", walk.selectedGroupID == 3, "\(String(describing: walk.selectedGroupID))")
        walk.selectedGroupID = 4
        walk.rememberSelection(in: list)
        walk.reconcileSelection(with: [list[0], list[2]], before: [list[0], list[2], list[3]], all: list)
        check("the last group in the list hands it to the one before", walk.selectedGroupID == 3, "\(String(describing: walk.selectedGroupID))")
        walk.selectedGroupID = 1
        walk.rememberSelection(in: list)
        walk.reconcileSelection(with: [list[3]], before: [list[0], list[2], list[3]], all: list)
        check("several groups dealt with at once: the next one that is still open", walk.selectedGroupID == 4, "\(String(describing: walk.selectedGroupID))")
        walk.rememberSelection(in: list)
        walk.reconcileSelection(with: [], before: [list[3]], all: list)
        check("the last open group dealt with: nothing is selected", walk.selectedGroupID == nil)
        // The list is shown filtered: the neighbour is the next group of the kind on screen.
        var other = group(5, [50, 51])
        other.kind = "overlap"
        let mixed = [list[0], other, list[1], list[2]]
        walk.kindFilter = "identical"
        walk.selectedGroupID = 1
        walk.rememberSelection(in: mixed)
        walk.reconcileSelection(with: [other, list[1], list[2]], before: mixed, all: mixed)
        check("with a kind filter on, the next group of that kind", walk.selectedGroupID == 2, "\(String(describing: walk.selectedGroupID))")
    }

    @MainActor
    private static func openGroups() {
        func member(_ id: Int64, _ size: Int64, _ role: String) -> GroupMemberName {
            GroupMemberName(fileID: id, name: "f\(id)", relPath: "f\(id)", size: size, role: role)
        }
        func group(_ id: Int64, _ kind: String, reclaimable: Int64, _ members: [GroupMemberName]) -> GroupSummary {
            GroupSummary(id: id, kind: kind, nFiles: members.count, totalSize: members.reduce(0) { $0 + $1.size }, reclaimable: reclaimable,
                         keeper: members.first?.fileID, confidence: 1, signals: [], reason: nil, potentialReclaimable: nil, members: members)
        }
        let pair = group(1, "identical", reclaimable: 100, [member(10, 100, "keep"), member(11, 100, "duplicate")])
        check("open groups: nothing removed leaves a group as the matcher wrote it", pair.open(without: []) == pair && pair.open(without: [99]) == pair)
        check("open groups: a pair with one file removed is dealt with", pair.open(without: [11]) == nil && pair.open(without: [10]) == nil)
        let three = group(2, "same_video", reclaimable: 300, [member(20, 300, "keep"), member(21, 200, "duplicate"), member(22, 100, "duplicate")])
        let left = three.open(without: [22])
        check("open groups: one of two duplicates removed leaves two files and the other duplicate to reclaim",
              left?.nFiles == 2 && left?.totalSize == 500 && left?.reclaimable == 200 && left?.removed == [22] && left?.reference?.fileID == 20
              && left?.memberIDs == [20, 21, 22] && left?.remaining.map(\.fileID) == [20, 21], "\(String(describing: left))")
        let keeperGone = three.open(without: [20])
        check("open groups: with the suggested keeper removed, one of the others has to stay",
              keeperGone?.nFiles == 2 && keeperGone?.totalSize == 300 && keeperGone?.reclaimable == 100 && keeperGone?.reference?.fileID == 21,
              "\(String(describing: keeperGone))")
        check("open groups: two of three removed is dealt with", three.open(without: [21, 22]) == nil && three.open(without: [20, 21, 22]) == nil)
        let overlap = group(3, "overlap", reclaimable: 0, [member(30, 300, "keep"), member(31, 200, "related")])
        check("open groups: an overlap pair with a file removed is dealt with too", overlap.open(without: [31]) == nil)
        let contained = group(4, "contained", reclaimable: 400, [member(40, 500, "keep"), member(41, 300, "contained"), member(42, 100, "contained")])
        check("open groups: a contained group counts what is left of its shorter files", contained.open(without: [42])?.reclaimable == 300
              && contained.open(without: [41])?.reclaimable == 100)
        let related = group(5, "contained", reclaimable: 0, [member(50, 500, "keep"), member(51, 300, "related"), member(52, 100, "related")])
        check("open groups: nothing was reclaimable, nothing becomes reclaimable", related.open(without: [52])?.reclaimable == 0)

        let all = [pair, three, overlap, contained]
        check("open groups: the list is the matcher's when nothing is removed", LibraryStore.openGroups(of: all, removed: []) == all)
        let open = LibraryStore.openGroups(of: all, removed: [11, 22, 42])
        check("open groups: the list keeps the groups with two or more files left", open.map(\.id) == [2, 3, 4], "\(open.map(\.id))")
        let stats = KindStats.of(open)
        check("open groups: totals per kind, known kinds in their order",
              stats.map(\.kind) == ["same_video", "contained", "overlap"] && stats[0] == KindStats(kind: "same_video", groups: 1, files: 2, totalSize: 500, reclaimable: 200)
              && stats[1] == KindStats(kind: "contained", groups: 1, files: 2, totalSize: 800, reclaimable: 300), "\(stats)")
        check("open groups: totals of everything", KindStats.of(all).reduce(0) { $0 + $1.reclaimable } == 800 && KindStats.of([]).isEmpty)
    }

    private static func formats() {
        check("duration", Fmt.duration(3723.4) == "1:02:03" && Fmt.duration(59.6) == "0:01:00" && Fmt.duration(-45) == "−0:00:45")
        check("interval", Fmt.interval(11520) == "3 h 12 min" && Fmt.interval(59) == "59 s" && Fmt.interval(600) == "10 min")
        check("frame rate", Fmt.frameRate(29.97) == "29.97" && Fmt.frameRate(30) == "30")
        check("bitrate", Fmt.bitrate(8_157_003) == "8.2 Mbit/s" && Fmt.bitrate(640_000) == "640 kbit/s")
        check("letters", GroupDetail.letter(0) == "A" && GroupDetail.letter(25) == "Z" && GroupDetail.letter(26) == "AA")
        check("screens: ⌘1 to ⌘4 as before, the new screens on ⌘5 and ⌘6",
              [Screen.overview, .duplicates, .files, .activity, .review, .removed].map(\.shortcut) == ["1", "2", "3", "4", "5", "6"]
              && Set(Screen.allCases.map(\.shortcut)).count == Screen.allCases.count)
        let ticks = AlignmentTicks.ticks(axis: -100...300, width: 800)
        check("ticks include zero and are round", ticks.contains(0) && ticks.allSatisfy { $0.truncatingRemainder(dividingBy: 60) == 0 }, "\(ticks)")
    }

    private static func symbols() {
        var names: Set<String> = [
            "circle.fill", "film", "checkmark.seal.fill", "doc.on.doc.fill", "rectangle.inset.filled", "link",
            "exclamationmark.triangle.fill", "magnifyingglass.circle", "play.circle", "number", "waveform", "photo", "textformat",
            "checkmark.circle.fill", "xmark.octagon.fill", "arrow.triangle.2.circlepath", "clock", "questionmark.square.dashed",
            "externaldrive.badge.exclamationmark", "stop.fill", "moon.zzz.fill", "square.on.square.dashed", "chart.xyaxis.line",
            "line.3.horizontal.decrease.circle", "rectangle.and.hand.point.up.left", "circle.lefthalf.filled", "trash",
            "exclamationmark.triangle", "checkmark.circle", "checkmark", "arrowtriangle.down.fill", "minus", "arrow.left.and.right",
            "magnifyingglass", "list.bullet.rectangle", "play.circle.fill", "stop.circle.fill", "tray.full.fill", "square.on.square",
            // Removal, review, compare, scan control, settings.
            "archivebox", "archivebox.fill", "arrow.uturn.backward", "trash.slash", "trash.fill", "hand.raised.fill", "minus.circle.fill",
            "questionmark.folder.fill", "xmark", "xmark.octagon.fill", "play.rectangle.on.rectangle", "wand.and.stars", "speaker.slash.fill",
            "speaker.wave.2.fill", "backward.end.fill", "forward.end.fill", "gobackward.5", "goforward.5", "pause.fill", "play.fill",
            "pause.circle", "largecircle.fill.circle", "circle", "chevron.left", "chevron.right", "questionmark.circle",
            "rectangle.and.text.magnifyingglass", "checkmark.circle", "exclamationmark.triangle",
            // Scan steps.
            "minus.circle",
        ]
        for state in [ScanSteps.Step.State.pending, .running, .done, .skipped, .stopped] { names.insert(ScanStepsPanel.symbol(state)) }
        for screen in Screen.allCases { names.insert(screen.symbol) }
        for kind in GroupKind.allCases { names.insert(kind.symbol) }
        for name in names.sorted() {
            check("symbol \(name)", NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil, "not available on this system")
        }
    }
}

extension FileRecord {
    /// A record with only an id and a name, for the self-test.
    static func placeholder(id: Int64, name: String) -> FileRecord {
        FileRecord(id: id, name: name)
    }

    private init(id: Int64, name: String) {
        self.id = id
        self.name = name
        path = "/\(name)"
        relPath = name
        size = 0
        priority = 0
        status = "done"
        attempts = 1
    }
}
