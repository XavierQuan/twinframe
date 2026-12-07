import SwiftUI

// MARK: - Aligned frames

/// About six moments across the matched range. Each row is a file, each cell the stored keyframe
/// nearest to the same moment in that file.
struct AlignedFramesPanel: View {
    var detail: GroupDetail

    private let labelWidth: CGFloat = 22
    private let spacing: CGFloat = 8
    private let maxCell: CGFloat = 200

    var body: some View {
        Panel("Aligned frames", subtitle: subtitle) {
            let samples = detail.alignment.samples
            if samples.isEmpty {
                Text("No thumbnails are stored for these files yet.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: spacing) {
                        Color.clear.frame(width: labelWidth, height: 1)
                        ForEach(samples) { sample in
                            HStack(spacing: 5) {
                                Text("\(sample.id + 1)")
                                    .font(.system(size: 9, weight: .bold, design: .rounded))
                                    .frame(width: 14, height: 14)
                                    .background(Color.primary.opacity(0.14), in: Circle())
                                Text(Fmt.duration(sample.referenceTime))
                                    .font(.system(size: 10.5))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: maxCell, alignment: .leading)
                        }
                    }
                    ForEach(detail.members) { member in
                        HStack(alignment: .center, spacing: spacing) {
                            LetterTag(letter: detail.letter(for: member.id), isReference: member.id == detail.referenceID)
                                .frame(width: labelWidth)
                                .alignmentGuide(VerticalAlignment.center) { $0[VerticalAlignment.center] + 8 }
                            ForEach(samples) { sample in
                                FrameCell(fileID: member.id, cell: sample.cells[member.id] ?? .notCovered,
                                          aligned: !detail.alignment.unalignedMembers.contains(member.id), aspect: cellAspect)
                                    .frame(maxWidth: maxCell)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    /// Cells follow the shape of the reference's picture; upright video gets taller cells, within limits.
    private var cellAspect: Double {
        let reference = detail.members.first { $0.id == detail.referenceID } ?? detail.members.first
        guard let frames = reference?.frames, frames.count > 0 else { return 16.0 / 9.0 }
        return min(16.0 / 9.0, max(0.8, frames.aspectRatio))
    }

    private var subtitle: String {
        let tolerance = Int(GroupAlignment.frameTolerance)
        if detail.alignment.unalignedMembers.isEmpty {
            return "the same moment in every file, from the nearest stored keyframe within \(tolerance) s"
        }
        return "files without alignment show evenly spaced frames instead"
    }
}

struct FrameCell: View {
    var fileID: Int64
    var cell: SampleCell
    var aligned: Bool
    var aspect: Double = 16.0 / 9.0

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Group {
                switch cell {
                case .frame(let index, _, _):
                    ThumbnailView(request: .frame(fileID: fileID, index: index), cornerRadius: 4)
                case .tooFar:
                    placeholder("No keyframe nearby", symbol: "photo")
                case .notCovered:
                    placeholder("Not in this file", symbol: "minus")
                case .noFrames:
                    placeholder("No thumbnails", symbol: "photo")
                }
            }
            .aspectRatio(aspect, contentMode: .fit)
            caption
                .font(.system(size: 10))
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, minHeight: 13, maxHeight: 13, alignment: .leading)
        }
        .help(help)
    }

    @ViewBuilder
    private var caption: some View {
        switch cell {
        case .frame(_, let time, let delta):
            if aligned && abs(delta) >= 1 {
                Text("\(Fmt.duration(time))  ") + Text("\(delta > 0 ? "+" : "−")\(String(format: "%.0f", abs(delta))) s").foregroundStyle(.tertiary)
            } else {
                Text(Fmt.duration(time))
            }
        case .tooFar(let target):
            Text(Fmt.duration(target))
        case .notCovered, .noFrames:
            Text(" ")
        }
    }

    private var help: String {
        switch cell {
        case .frame(_, let time, let delta):
            if !aligned { return "Keyframe at \(Fmt.duration(time)). This file has no alignment, so the frames are evenly spaced." }
            if abs(delta) < 0.05 { return "Keyframe at \(Fmt.duration(time))" }
            return "Keyframe at \(Fmt.duration(time)), \(String(format: "%.1f", abs(delta))) s \(delta > 0 ? "after" : "before") the aligned moment"
        case .tooFar(let target):
            return "The aligned moment is \(Fmt.duration(target)) in this file, but no stored keyframe is within \(Int(GroupAlignment.frameTolerance)) s of it"
        case .notCovered:
            return "This moment is not part of this file's matched content"
        case .noFrames:
            return "No thumbnails are stored for this file"
        }
    }

    private func placeholder(_ text: String, symbol: String) -> some View {
        let shape = RoundedRectangle(cornerRadius: 4, style: .continuous)
        return ZStack {
            shape.fill(Color.primary.opacity(0.03))
            shape.strokeBorder(Color.primary.opacity(0.22), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
            VStack(spacing: 3) {
                Image(systemName: symbol).font(.system(size: 12)).foregroundStyle(.tertiary)
                Text(text).font(.system(size: 9.5)).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
            }
            .padding(.horizontal, 4)
        }
    }
}

// MARK: - Evidence

/// What the matcher measured for each pair of files in the group.
struct EvidencePanel: View {
    var detail: GroupDetail

    @State private var showAll = false
    private let initialCount = 4

    var body: some View {
        let evidence = detail.evidence
        Panel("Evidence", subtitle: evidence.isEmpty ? nil : (evidence.count == 1 ? "1 pair" : "\(evidence.count) pairs")) {
            if evidence.isEmpty {
                Text(detail.group.kind == GroupKind.identical.rawValue
                     ? "These files have the same bytes: their SHA-256 hashes are equal. No pair measurements are recorded."
                     : "No pair measurements are recorded for this group yet.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array((showAll ? evidence : Array(evidence.prefix(initialCount))).enumerated()), id: \.element.id) { index, item in
                        if index > 0 { Divider() }
                        PairCard(evidence: item, detail: detail)
                    }
                    if evidence.count > initialCount {
                        Button(showAll ? "Show fewer pairs" : "Show all \(evidence.count) pairs") { showAll.toggle() }
                            .buttonStyle(.link)
                            .font(.subheadline)
                    }
                }
            }
        }
    }
}

private struct PairCard: View {
    var evidence: PairEvidence
    var detail: GroupDetail

    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let pair = evidence.pair
        let first = detail.letter(for: evidence.first)
        let second = detail.letter(for: evidence.second)
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                LetterTag(letter: first, isReference: evidence.first == detail.referenceID)
                Image(systemName: "arrow.left.and.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
                LetterTag(letter: second, isReference: evidence.second == detail.referenceID)
                Text(relationText(first: first, second: second))
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Spacer(minLength: 4)
                ConfidenceMeter(value: pair.confidence)
                    .font(.system(size: 12))
                Button {
                    if let request = CompareRequest(detail: detail, first: evidence.first, second: evidence.second) {
                        openWindow(id: CompareWindow.id, value: request)
                    }
                } label: {
                    Image(systemName: "play.rectangle.on.rectangle")
                }
                .buttonStyle(.borderless)
                .help("Compare \(first) and \(second): play both side by side, aligned")
                .accessibilityLabel("Compare \(first) and \(second)")
            }
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 4) {
                row("Audio matched") {
                    if let matched = pair.audioMatched {
                        Text("\(Fmt.duration(matched))") + Text("  \(Fmt.count(Int(matched.rounded()))) s").foregroundStyle(.secondary)
                    } else {
                        Text("–").foregroundStyle(.tertiary)
                    }
                }
                row("Coverage") {
                    if evidence.coverageFirst == nil && evidence.coverageSecond == nil {
                        Text("–").foregroundStyle(.tertiary)
                    } else {
                        HStack(spacing: 10) {
                            coverage(first, evidence.coverageFirst)
                            coverage(second, evidence.coverageSecond)
                        }
                    }
                }
                row("Bit errors") {
                    if let ber = pair.audioBER {
                        Text(Fmt.percent(ber, digits: 1)) + Text("  random is 50%").foregroundStyle(.secondary)
                    } else {
                        Text("–").foregroundStyle(.tertiary)
                    }
                }
                row("Offset") {
                    if let offset = evidence.offsetToSecond {
                        (Text(Fmt.signedSeconds(offset)) + Text("  \(offsetNote(offset, first: first, second: second))").foregroundStyle(.secondary))
                            .help("A moment at time t in \(first) is at t \(offset < 0 ? "−" : "+") \(Fmt.duration(abs(offset))) in \(second)")
                    } else {
                        Text("–").foregroundStyle(.tertiary)
                    }
                }
                row("Speed") {
                    speedText(first: first, second: second)
                }
                row("Picture") {
                    if let checked = pair.visualChecked, checked > 0, let agree = pair.visualAgree {
                        Text(Fmt.percent(agree)) + Text("  of \(Fmt.count(checked)) keyframes agree").foregroundStyle(.secondary)
                    } else {
                        Text("Not compared").foregroundStyle(.secondary)
                    }
                }
                if let moments = pair.exactMoments, moments > 0, let agree = pair.exactAgree {
                    row("Exact check") {
                        (Text("\(agree) of \(moments)") + Text("  moments agree").foregroundStyle(.secondary))
                            .help("Both files were decoded at the same moments, as aligned by the sound, and those frames compared")
                    }
                }
                if let score = pair.nameScore {
                    row("Names") {
                        (Text(pair.nameSameCode ? "Same title code" : "\(Fmt.percent(score)) alike")
                         + Text(pair.nameSameCode ? "  words \(Fmt.percent(score)) alike"
                                : (pair.nameSameNumbers ? "  same numbers" : "  different numbers")).foregroundStyle(.secondary))
                            .help("How alike the two file names are. A hint only: names never link two files, their content does")
                    }
                }
                if pair.exact {
                    row("Hash") { Text("SHA-256 equal") }
                }
                if pair.sampled {
                    row("Method") { Text("Compared at sample points only") }
                }
                if pair.visualOnly {
                    row("Sound") { Text("Differs; matched on pictures alone") }
                }
                if pair.mirrored {
                    row("Mirror") { Text("One picture is mirrored") }
                }
                if !pair.notes.isEmpty {
                    row("Notes") {
                        Text(pair.notes.joined(separator: "; ").capitalizedFirst)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .font(.system(size: 11.5))
            .monospacedDigit()
        }
    }

    private func row<Value: View>(_ label: String, @ViewBuilder value: () -> Value) -> some View {
        GridRow {
            Text(label)
                .foregroundStyle(.secondary)
                .gridColumnAlignment(.leading)
            value()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func coverage(_ letter: String, _ value: Double?) -> some View {
        HStack(spacing: 5) {
            Text(letter).fontWeight(.semibold)
            MeterBar(fraction: value ?? 0, tint: .accentColor, height: 4).frame(width: 40)
            Text(Fmt.percent(value))
        }
        .help("Share of \(letter)'s duration covered by the match")
    }

    private func relationText(first: String, second: String) -> String {
        let pair = evidence.pair
        let a = detail.letter(for: pair.a), b = detail.letter(for: pair.b)
        switch pair.relation {
        case "identical": return "Identical bytes"
        case "same_video": return "Same video, different encode"
        case "a_in_b": return "\(a) is contained in \(b)"
        case "b_in_a": return "\(b) is contained in \(a)"
        case "overlap": return "Partial overlap"
        case "boilerplate": return "Shared intro or outro only"
        case .some(let other) where !other.isEmpty: return other.replacingOccurrences(of: "_", with: " ").capitalizedFirst
        default: return "Related"
        }
    }

    private func offsetNote(_ offset: Double, first: String, second: String) -> String {
        if abs(offset) < 0.05 { return "both start together" }
        return offset > 0 ? "later in \(second)" : "earlier in \(second)"
    }

    private func speedText(first: String, second: String) -> Text {
        let pair = evidence.pair
        let stored = pair.audioSpeed
        let measured = evidence.measuredSpeed
        guard stored != nil || measured != nil else { return Text("–").foregroundStyle(.tertiary) }
        let value = stored ?? 1
        var text = Text(String(format: "%.3f×", value))
        let ratio = measured ?? 1
        if abs(ratio - 1) > 0.004 {
            let faster = ratio > 1 ? second : first
            let percent = abs(ratio > 1 ? ratio - 1 : 1 / ratio - 1) * 100
            text = text + Text("  \(faster) runs \(String(format: "%.1f", percent))% faster").foregroundStyle(.secondary)
        } else if abs(value - 1) < 0.0005 {
            text = text + Text("  same speed").foregroundStyle(.secondary)
        }
        return text
    }
}
