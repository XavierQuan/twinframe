import Charts
import SwiftUI

/// Cumulative progress of the scan over time: one series, so no legend; the title names it.
struct ProgressChartPanel: View {
    var points: [ProgressPoint]
    var isScanning: Bool
    var now: Date

    @Environment(AppModel.self) private var model
    @State private var hover: ProgressPoint?

    var body: some View {
        @Bindable var model = model
        Panel("Progress over time", subtitle: subtitle) {
            Picker("Measure", selection: $model.progressMetric) {
                ForEach(ProgressMetric.allCases) { metric in
                    Text(metric.title).tag(metric)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .fixedSize()
        } content: {
            if points.count < 2 {
                EmptyState(symbol: "chart.xyaxis.line", title: "No progress to chart yet",
                           message: "The curve starts when the first files are analysed.", compact: true)
                    .frame(height: 210)
            } else {
                chart
                    .frame(height: 210)
            }
        }
    }

    private var subtitle: String {
        switch model.progressMetric {
        case .files: return "files analysed, cumulative"
        case .data: return "data read, cumulative"
        case .video: return "hours of video analysed, cumulative"
        }
    }

    private func value(_ point: ProgressPoint) -> Double {
        switch model.progressMetric {
        case .files: return Double(point.files)
        case .data: return Double(point.bytes)
        case .video: return point.videoSeconds / 3600
        }
    }

    private func label(_ value: Double) -> String {
        switch model.progressMetric {
        case .files: return Fmt.count(Int(value.rounded()))
        case .data: return Fmt.bytes(Int64(value))
        case .video: return value >= 100 ? "\(Fmt.count(Int(value.rounded()))) h" : String(format: "%.1f h", value)
        }
    }

    private var domain: ClosedRange<Date> {
        let first = points.first?.time ?? now
        let last = points.last?.time ?? now
        let end = isScanning ? max(last, now) : last
        return first...max(end, first.addingTimeInterval(60))
    }

    private var chart: some View {
        let last = points[points.count - 1]
        let span = domain.upperBound.timeIntervalSince(domain.lowerBound)
        return Chart {
            ForEach(points) { point in
                AreaMark(x: .value("Time", point.time), y: .value("Total", value(point)))
                    .foregroundStyle(Color.accentColor.opacity(0.12))
                LineMark(x: .value("Time", point.time), y: .value("Total", value(point)))
                    .foregroundStyle(Color.accentColor)
                    .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
            }
            if let hover {
                RuleMark(x: .value("Time", hover.time))
                    .foregroundStyle(Color.primary.opacity(0.25))
                    .lineStyle(StrokeStyle(lineWidth: 1))
                    .annotation(position: .top, spacing: 2, overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) {
                        VStack(alignment: .leading, spacing: 0) {
                            Text(label(value(hover))).font(.caption.weight(.semibold)).monospacedDigit()
                            Text(Fmt.dayAndTime(hover.time)).font(.caption2).foregroundStyle(.secondary).monospacedDigit()
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 5))
                    }
                PointMark(x: .value("Time", hover.time), y: .value("Total", value(hover)))
                    .symbolSize(50)
                    .foregroundStyle(Color.accentColor)
            } else {
                // The only direct label: where the curve stands now.
                PointMark(x: .value("Time", last.time), y: .value("Total", value(last)))
                    .symbolSize(50)
                    .foregroundStyle(Color.accentColor)
                    .annotation(position: .topLeading, spacing: 3) {
                        Text(label(value(last)))
                            .font(.caption.weight(.medium))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
            }
        }
        .chartXScale(domain: domain)
        .chartYScale(domain: .automatic(includesZero: true))
        .chartXAxis {
            AxisMarks(preset: .aligned, values: .automatic(desiredCount: 8)) { _ in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(Color.primary.opacity(0.10))
                AxisValueLabel(format: span > 36 * 3600 ? .dateTime.day().month(.abbreviated) : .dateTime.hour().minute())
                    .foregroundStyle(Color.secondary)
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { mark in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(Color.primary.opacity(0.10))
                AxisValueLabel {
                    if let v = mark.as(Double.self) {
                        Text(label(v)).monospacedDigit().foregroundStyle(Color.secondary)
                    }
                }
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geometry in
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let location):
                            guard let plot = proxy.plotFrame else { return }
                            let x = location.x - geometry[plot].origin.x
                            guard let date: Date = proxy.value(atX: x) else { return }
                            hover = points.min { abs($0.time.timeIntervalSince(date)) < abs($1.time.timeIntervalSince(date)) }
                        case .ended:
                            hover = nil
                        }
                    }
            }
        }
    }
}
