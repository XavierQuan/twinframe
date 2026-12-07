import SwiftUI

/// Every file of the group as a bar on one time axis. The reference starts at 0; each other file is
/// placed so that matching content sits directly under the same content of the reference.
struct AlignmentPanel: View {
    var detail: GroupDetail

    var body: some View {
        Panel("Alignment", subtitle: subtitle) {
            HStack(spacing: 12) {
                legend(color: .accentColor, outlined: false, "Matched")
                if has(.notCompared) {
                    legend(color: Color.accentColor.opacity(0.28), outlined: false, "Between samples, not compared")
                }
                if has(.unmatched) || !has(.notCompared) {
                    legend(color: Color.primary.opacity(0.12), outlined: true, "Not matched")
                }
                if detail.alignment.rows.contains(where: { !$0.aligned }) {
                    legend(color: .clear, outlined: true, dashed: true, "No alignment recorded")
                }
            }
        } content: {
            if detail.alignment.rows.allSatisfy({ $0.spans.isEmpty }) {
                Text("The durations of these files are not known yet, so there is nothing to draw.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                AlignmentTimeline(detail: detail)
            }
        }
    }

    private var subtitle: String {
        let letter = detail.referenceID.map { detail.letter(for: $0) } ?? "A"
        return "time in \(letter), which starts at 0:00:00"
    }

    private func has(_ kind: TimelineSpan.Kind) -> Bool {
        detail.alignment.rows.contains { $0.spans.contains { $0.kind == kind } }
    }

    private func legend(color: Color, outlined: Bool, dashed: Bool = false, _ text: String) -> some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 2.5)
                .fill(color)
                .overlay(
                    RoundedRectangle(cornerRadius: 2.5)
                        .strokeBorder(Color.primary.opacity(outlined ? 0.35 : 0), style: StrokeStyle(lineWidth: 1, dash: dashed ? [2.5, 2] : []))
                )
                .frame(width: 16, height: 9)
            Text(text).font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct AlignmentTimeline: View {
    var detail: GroupDetail

    private let labelWidth: CGFloat = 196
    private let rulerHeight: CGFloat = 18
    private let rowHeight: CGFloat = 24
    private let barHeight: CGFloat = 14
    private let markerHeight: CGFloat = 18

    var body: some View {
        let rows = detail.alignment.rows
        let hasSamples = !detail.alignment.samples.isEmpty
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 0) {
                Color.clear.frame(height: rulerHeight)
                ForEach(rows) { row in
                    label(for: row.id)
                        .frame(height: rowHeight)
                }
                if hasSamples {
                    Text("Sampled frames")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(height: markerHeight)
                }
            }
            .frame(width: labelWidth, alignment: .leading)

            GeometryReader { proxy in
                plot(width: proxy.size.width, rows: rows)
            }
            .frame(height: rulerHeight + CGFloat(rows.count) * rowHeight + (hasSamples ? markerHeight : 0))
        }
    }

    private func label(for fileID: Int64) -> some View {
        let member = detail.member(fileID)
        return HStack(spacing: 6) {
            LetterTag(letter: detail.letter(for: fileID), isReference: fileID == detail.referenceID)
            Text(member?.file.name ?? "File \(fileID)")
                .font(.system(size: 11))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 4)
            Text(Fmt.duration(member?.file.duration))
                .font(.system(size: 10.5))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Plot

    private func plot(width: CGFloat, rows: [TimelineRow]) -> some View {
        let axis = detail.alignment.axis
        let span = max(axis.upperBound - axis.lowerBound, 1)
        // Leave room at the right edge for the last tick label.
        let usable = max(50, width - 4)
        func x(_ t: Double) -> CGFloat { CGFloat((t - axis.lowerBound) / span) * usable }
        let ticks = AlignmentTicks.ticks(axis: axis, width: usable)
        let rowsHeight = CGFloat(rows.count) * rowHeight

        return ZStack(alignment: .topLeading) {
            // Grid lines and ruler labels.
            ForEach(ticks, id: \.self) { tick in
                Rectangle()
                    .fill(Color.primary.opacity(tick == 0 ? 0.22 : 0.08))
                    .frame(width: 1, height: rowsHeight + rulerHeight - 12)
                    .offset(x: x(tick), y: 12)
                if x(tick) + 46 <= width {
                    Text(Fmt.duration(tick))
                        .font(.system(size: 9.5))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .fixedSize()
                        .offset(x: x(tick) + 3, y: 0)
                }
            }
            // Thin guides from the sampled-frame markers, behind the bars.
            ForEach(detail.alignment.samples) { sample in
                Rectangle()
                    .fill(Color.primary.opacity(0.22))
                    .frame(width: 1, height: rowsHeight + 3)
                    .offset(x: x(sample.referenceTime), y: rulerHeight)
            }
            // Bars.
            ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                let y = rulerHeight + CGFloat(index) * rowHeight + (rowHeight - barHeight) / 2
                ForEach(row.cuts.indices, id: \.self) { i in
                    let cut = row.cuts[i]
                    Rectangle()
                        .fill(Color.primary.opacity(0.3))
                        .frame(width: max(1, x(cut.upperBound) - x(cut.lowerBound)), height: 1)
                        .help("This file skips \(Fmt.duration(cut.upperBound - cut.lowerBound)) of the reference here")
                        .offset(x: x(cut.lowerBound), y: y + barHeight / 2)
                }
                ForEach(row.spans) { span in
                    let left = x(span.x0), right = x(span.x1)
                    // A one-point gap on each side keeps neighbouring stretches apart.
                    let w = max(2, right - left - 1)
                    bar(span)
                        .frame(width: w, height: barHeight)
                        .help(help(for: span, row: row))
                        .offset(x: left + 0.5, y: y)
                }
                ForEach(row.extras) { extra in
                    HStack(spacing: 2) {
                        Image(systemName: "arrowtriangle.down.fill")
                            .font(.system(size: 6.5))
                            .foregroundStyle(Theme.warning)
                        Text("+\(Fmt.duration(extra.seconds))")
                            .font(.system(size: 8.5, weight: .medium))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    .fixedSize()
                    .help("\(Fmt.duration(extra.seconds)) of this file's own content sits here; it is not in the reference, so it has no room on the axis")
                    .offset(x: x(extra.x) - 4, y: y - 10)
                }
            }
            // Where the aligned frames below were taken.
            ForEach(detail.alignment.samples) { sample in
                let cx = x(sample.referenceTime)
                Text("\(sample.id + 1)")
                    .font(.system(size: 9, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(Color.primary)
                    .frame(width: 14, height: 14)
                    .background(Color.primary.opacity(0.14), in: Circle())
                    .help("Frame \(sample.id + 1): \(Fmt.duration(sample.referenceTime)) in the reference")
                    .offset(x: cx - 7, y: rulerHeight + rowsHeight + 3)
            }
        }
        .frame(width: width, alignment: .topLeading)
    }

    @ViewBuilder
    private func bar(_ span: TimelineSpan) -> some View {
        let shape = RoundedRectangle(cornerRadius: 3, style: .continuous)
        switch span.kind {
        case .matched:
            shape.fill(Color.accentColor)
        case .unmatched:
            shape.fill(Color.primary.opacity(0.10))
                .overlay(shape.strokeBorder(Color.primary.opacity(0.30), lineWidth: 1))
        case .notCompared:
            shape.fill(Color.accentColor.opacity(0.28))
        case .unaligned:
            shape.fill(Color.primary.opacity(0.03))
                .overlay(shape.strokeBorder(Color.primary.opacity(0.40), style: StrokeStyle(lineWidth: 1, dash: [3, 2.5])))
        }
    }

    private func help(for span: TimelineSpan, row: TimelineRow) -> String {
        let letter = detail.letter(for: row.id)
        let own = "\(letter) \(Fmt.duration(span.fileStart)) to \(Fmt.duration(span.fileEnd))"
        switch span.kind {
        case .matched:
            var text = "Matched: \(own)"
            if row.id != detail.referenceID, let reference = detail.referenceID {
                text += " is \(detail.letter(for: reference)) \(Fmt.duration(span.x0)) to \(Fmt.duration(span.x1))"
            }
            if let ber = span.ber { text += "\nBit errors \(Fmt.percent(ber, digits: 1))" }
            return text
        case .unmatched:
            return "Not matched: \(own) (\(Fmt.duration(span.fileEnd - span.fileStart)))"
        case .notCompared:
            return "Not compared: \(own). The files were compared at sample points only; a full scan will confirm the rest."
        case .unaligned:
            return "No alignment with the reference is recorded for this file"
        }
    }
}

enum AlignmentTicks {
    /// Round tick times that leave about 70 points between labels.
    static func ticks(axis: ClosedRange<Double>, width: CGFloat) -> [Double] {
        let span = axis.upperBound - axis.lowerBound
        guard span > 0, width > 0 else { return [] }
        let steps: [Double] = [1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 900, 1800, 3600, 7200, 10800, 21600, 43200, 86400]
        let wanted = max(2, Double(width) / 78)
        let step = steps.first { span / $0 <= wanted } ?? steps[steps.count - 1]
        var ticks: [Double] = []
        var t = (axis.lowerBound / step).rounded(.up) * step
        while t <= axis.upperBound + 1e-6 {
            ticks.append(t == 0 ? 0 : t)
            t += step
        }
        return ticks
    }
}
