import SwiftUI

/// Scan progress and headline results.
struct OverviewView: View {
    @Environment(LibraryStore.self) private var store
    @Environment(AppModel.self) private var model
    @Environment(EngineController.self) private var engine

    var body: some View {
        let overview = store.overview
        let now = store.lastRefresh ?? Date()
        // The plan the engine is working through now; after a scan, the plan of that scan.
        let runningSteps = store.engine.runningSteps
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                EngineHealthBanner()
                ScanControlBanner(lastRefresh: store.lastRefresh)
                LostKeptCopiesNotice()
                if let runningSteps {
                    ScanStepsPanel(steps: runningSteps, running: true, now: now)
                }
                StatTiles(overview: overview, steps: runningSteps, engineActive: store.engine.isActive, now: now)
                HStack(alignment: .top, spacing: 14) {
                    ProgressChartPanel(points: store.progress, isScanning: overview.isScanning, now: store.lastRefresh ?? Date())
                    ScopePanel(overview: overview)
                        .frame(width: 360)
                }
                ResultsPanel(overview: overview, kinds: store.openKinds, filesInGroups: store.filesInOpenGroups,
                             removal: store.removal, removals: store.removals, reviewCount: store.reviewCount,
                             matcherRunning: store.matcherRunning || engine.matcherStarted, matcherRefusal: matcherRefusal)
                if !store.engine.isActive, let last = store.engine.steps {
                    ScanStepsPanel(steps: last, running: false, now: now)
                }
            }
            .padding(Theme.pagePadding)
        }
        .navigationTitle("Overview")
        .navigationSubtitle(overview.root ?? "")
    }

    /// Why "Run matcher now" did nothing, when it did nothing.
    private var matcherRefusal: String? {
        if case .refused(let reason) = engine.matcher { return reason }
        return nil
    }
}

// MARK: - Tiles

private struct StatTile: View {
    var label: String
    var value: String
    var captions: [String]
    var fraction: Double?
    var tint: Color = .accentColor

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 24, weight: .semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            ForEach(captions, id: \.self) { caption in
                Text(caption)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            Spacer(minLength: 0)
            if let fraction {
                MeterBar(fraction: fraction, tint: tint, height: 5)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, minHeight: 104, alignment: .topLeading)
        .background(Theme.subtleFill, in: RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous).strokeBorder(Color.primary.opacity(0.07)))
    }
}

private struct StatTiles: View {
    var overview: OverviewStats
    /// The engine's plan while it runs; the time left comes from it.
    var steps: ScanSteps?
    var engineActive = false
    var now: Date

    var body: some View {
        let total = overview.totalFiles
        let doneShare = Double(overview.done.files) / Double(max(1, total))
        let byteShare = Double(overview.done.bytes) / Double(max(1, overview.totalBytes))
        let time = timeLeft
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 150), spacing: 12), count: 6), spacing: 12) {
            StatTile(label: "Files analysed", value: Fmt.count(overview.done.files),
                     captions: ["of \(Fmt.count(total))  ·  \(Fmt.share(Double(overview.done.files), of: Double(total)))"],
                     fraction: doneShare)
            StatTile(label: "Data read", value: Fmt.bytes(overview.done.bytes),
                     captions: ["of \(Fmt.bytes(overview.totalBytes))  ·  \(Fmt.share(Double(overview.done.bytes), of: Double(overview.totalBytes)))"],
                     fraction: byteShare)
            StatTile(label: "Video analysed", value: Fmt.hours(overview.done.seconds),
                     captions: [overview.done.files > 0
                                ? "\(Fmt.duration(overview.done.seconds / Double(overview.done.files))) per file on average"
                                : "Nothing analysed yet"])
            StatTile(label: "Current rate", value: overview.bytesPerSecond.map { Fmt.rate(bytesPerSecond: $0) } ?? "–",
                     captions: rateCaptions)
            StatTile(label: "Time left", value: time.value, captions: time.captions)
            StatTile(label: "Failures", value: Fmt.count(overview.failed.files),
                     captions: failureCaptions,
                     tint: Theme.critical)
        }
    }

    private var rateCaptions: [String] {
        guard overview.isScanning else { return [engineActive ? "No file is read in this step" : "Scan is not running"] }
        guard let perMinute = overview.filesPerMinute else {
            return [overview.rateWindow < 20 ? "The scan has just started" : "No file finished in the last \(Fmt.interval(overview.rateWindow))"]
        }
        let files = perMinute >= 10 ? String(format: "%.0f", perMinute) : String(format: "%.1f", perMinute)
        var lines = ["\(files) files per minute"]
        let videoSpeed = overview.rateVideoSeconds / max(1, overview.rateWindow)
        lines.append("\(String(format: "%.0f", videoSpeed))× real time  ·  last \(Fmt.interval(overview.rateWindow))")
        return lines
    }

    private var failureCaptions: [String] {
        var lines: [String] = []
        if overview.failed.files == 0 {
            lines.append("No file has failed")
        } else {
            lines.append("\(Fmt.share(Double(overview.failed.files), of: Double(max(1, overview.done.files + overview.failed.files)))) of finished files")
        }
        if overview.warnings > 0 {
            lines.append(overview.warnings == 1 ? "1 analysed with a warning" : "\(Fmt.count(overview.warnings)) analysed with a warning")
        }
        return lines
    }

    private var timeLeft: (value: String, captions: [String]) {
        if let steps, steps.current != nil {
            // The whole scan, every step that is still to come: the engine's own estimate.
            let seconds = steps.left(now: now)
            var lines = [steps.position ?? "Running"]
            if steps.open {
                // A lower bound: a later step cannot be estimated before the steps ahead of it are done.
                lines.append(seconds >= 60 ? "A later step is not known yet" : "Not known yet")
                return (seconds >= 60 ? "≥ \(Fmt.interval(seconds))" : "–", lines)
            }
            lines.append("Done about \(Fmt.dayAndTime(now.addingTimeInterval(seconds)))")
            return (seconds < 45 ? "< 1 min" : Fmt.interval(seconds), lines)
        }
        guard overview.isScanning else { return ("–", [engineActive ? "Not known for this step" : "Scan is not running"]) }
        let scope = overview.claimLimited ? "in this pass" : "to go"
        let remaining = "\(Fmt.count(overview.claimableFiles)) files  ·  \(Fmt.bytes(overview.claimableBytes)) \(scope)"
        let untilDeadline = overview.scanDeadline.map { $0.timeIntervalSince(now) }
        guard let eta = overview.secondsToFinish else {
            return ("–", [remaining, "Waiting for a first rate"])
        }
        if let untilDeadline, let deadline = overview.scanDeadline, untilDeadline > 0, untilDeadline < eta {
            return (Fmt.interval(untilDeadline),
                    ["Stops at the \(Fmt.clock(deadline)) deadline", "About \(Fmt.percent(untilDeadline / eta)) of \(Fmt.bytes(overview.claimableBytes)) by then"])
        }
        if overview.claimableFiles == 0 {
            return (Fmt.interval(eta), ["Finishing the files in progress"])
        }
        var lines = [remaining]
        lines.append("Done about \(Fmt.dayAndTime(now.addingTimeInterval(eta)))")
        return (Fmt.interval(eta), lines)
    }
}

// MARK: - Scope

/// How the library splits into analysed, queued for this pass, left for later, and failed.
private struct ScopePanel: View {
    var overview: OverviewStats

    @Environment(AppModel.self) private var model

    private struct Part: Identifiable {
        var id: String
        var title: String
        var files: Int
        var bytes: Int64
        var color: Color
    }

    var body: some View {
        let parts = self.parts
        let total = Double(max(1, parts.reduce(0) { $0 + $1.bytes }))
        Panel("Library", subtitle: "by size") {
            VStack(alignment: .leading, spacing: 10) {
                GeometryReader { proxy in
                    let visible = parts.filter { $0.bytes > 0 }
                    let gaps = CGFloat(max(0, visible.count - 1)) * 2
                    HStack(spacing: 2) {
                        ForEach(visible) { part in
                            Capsule().fill(part.color)
                                .frame(width: max(3, (proxy.size.width - gaps) * Double(part.bytes) / total))
                        }
                    }
                }
                .frame(height: 8)
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 7) {
                    ForEach(parts) { part in
                        GridRow {
                            HStack(spacing: 7) {
                                RoundedRectangle(cornerRadius: 2).fill(part.color).frame(width: 9, height: 9)
                                Text(part.title)
                            }
                            Text(Fmt.count(part.files) + (part.files == 1 ? " file" : " files"))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                                .gridColumnAlignment(.trailing)
                            Text(part.files == 0 ? "–" : Fmt.bytes(part.bytes))
                                .monospacedDigit()
                                .foregroundStyle(part.files == 0 ? .secondary : .primary)
                                .gridColumnAlignment(.trailing)
                        }
                    }
                }
                .font(.callout)
                if overview.claimLimited, let note = passNote {
                    Text(note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let top = overview.topErrors.first {
                    Divider()
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Most common failure").font(.caption).foregroundStyle(.secondary)
                            Text("\(top.message)  (×\(top.count))")
                                .font(.caption)
                                .lineLimit(2)
                        }
                        Spacer()
                        Button("Show failed files") {
                            model.fileStatusFilter = "failed"
                            model.screen = .files
                        }
                        .controlSize(.small)
                    }
                }
            }
        }
    }

    private var parts: [Part] {
        let pending = overview.pending
        let queuedFiles = overview.claimLimited ? overview.claimableFiles : pending.files
        let queuedBytes = overview.claimLimited ? overview.claimableBytes : pending.bytes
        var parts = [
            Part(id: "done", title: "Analysed", files: overview.done.files, bytes: overview.done.bytes, color: .accentColor),
            Part(id: "queued", title: overview.claimLimited ? "Queued for this pass" : "Waiting",
                 files: queuedFiles + overview.running.files, bytes: queuedBytes + overview.running.bytes,
                 color: Color.accentColor.opacity(0.45)),
        ]
        if overview.claimLimited {
            let laterFiles = max(0, pending.files - queuedFiles)
            let laterBytes = max(0, pending.bytes - queuedBytes)
            let sampledFiles = min(laterFiles, overview.sampledLaterFiles)
            let sampledBytes = min(laterBytes, overview.sampledLaterBytes)
            if sampledFiles > 0 {
                parts.append(Part(id: "sampled", title: "Sampled, full read later", files: sampledFiles, bytes: sampledBytes,
                                  color: Theme.neutral.opacity(0.8)))
            }
            parts.append(Part(id: "later", title: sampledFiles > 0 ? "Not read yet" : "Left for a later pass",
                              files: laterFiles - sampledFiles, bytes: laterBytes - sampledBytes, color: Theme.neutral.opacity(0.35)))
        }
        parts.append(Part(id: "failed", title: "Failed", files: overview.failed.files, bytes: overview.failed.bytes, color: Theme.critical))
        return parts
    }

    private var passNote: String? {
        if overview.isConfirmPass {
            return "This pass reads in full the large files that matched on samples or whose names carry the same title code, to settle those matches."
        }
        guard let limit = overview.scanMaxSize, limit > 0 else { return nil }
        let sampled = overview.sampledLaterFiles > 0 ? " Sampled files were compared at a few points only." : ""
        return "This pass takes files up to \(Fmt.bytes(limit)), and likely duplicates of any size first. Larger files wait for a later pass.\(sampled)"
    }
}

// MARK: - Results

private struct ResultsPanel: View {
    var overview: OverviewStats
    /// The open groups by kind: groups whose other files were removed are not counted any more.
    var kinds: [KindStats]
    var filesInGroups: Int
    var removal: RemovalTotals
    var removals = RemovalSnapshot()
    var reviewCount = 0
    /// A matcher run is in progress, whoever started it.
    var matcherRunning = false
    /// Why the last "Run matcher now" was refused.
    var matcherRefusal: String?

    @Environment(AppModel.self) private var model

    var body: some View {
        Panel("Duplicates found", subtitle: subtitle) {
            if matcherRunning {
                ProgressView().controlSize(.small)
                Text("Matcher running")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else if let matcherRefusal {
                Text("The matcher was not started. \(matcherRefusal)")
                    .font(.subheadline)
                    .foregroundStyle(Theme.critical)
                    .lineLimit(1)
                    .help(matcherRefusal)
            }
            if groupCount > 0 {
                Button("Review duplicates") { model.screen = .duplicates }
                    .controlSize(.small)
            }
        } content: {
            if groupCount == 0 && overview.groupCount > 0 {
                EmptyState(symbol: "checkmark.circle", title: "Every group is dealt with",
                           message: "The files you removed are on the Removed screen. New groups appear after the next scan.",
                           compact: true)
                    .padding(.vertical, 6)
            } else if groupCount == 0 {
                EmptyState(symbol: "square.on.square.dashed", title: "No duplicate groups yet",
                           message: "Groups appear here as the matcher works through the analysed files. Identical files come first; re-encoded, trimmed and overlapping copies follow.",
                           compact: true)
                    .padding(.vertical, 6)
            } else {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(alignment: .top, spacing: 36) {
                        figure("Groups", Fmt.count(groupCount))
                        figure("Files in groups", Fmt.count(filesInGroups))
                        figure("Reclaimable", Fmt.bytes(kinds.reduce(0) { $0 + $1.reclaimable }))
                        if removal.files > 0 {
                            figure("Marked for removal", "\(Fmt.count(removal.files)) files  ·  \(Fmt.bytes(removal.bytes))")
                        }
                        if !removals.quarantined.isEmpty {
                            figure("In quarantine", "\(Fmt.count(removals.quarantined.count)) files  ·  \(Fmt.bytes(removals.quarantinedBytes))")
                        }
                        if removals.purgedFiles > 0 {
                            figure("Freed for good", Fmt.bytes(removals.purgedBytes))
                        }
                        if reviewCount > 0 {
                            figure("To review", "\(Fmt.count(reviewCount)) uncertain")
                        }
                    }
                    kindTable
                }
            }
        }
    }

    private var subtitle: String? {
        guard let updated = overview.matchUpdatedAt else { return nil }
        var text = "matcher last ran \(Fmt.dayAndTime(updated))"
        // `match_files` is written by the matcher; shown when present.
        if let files = overview.meta["match_files"].flatMap({ Int($0) }) { text += "  ·  \(Fmt.count(files)) files compared" }
        return text
    }

    private func figure(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.subheadline).foregroundStyle(.secondary)
            Text(value).font(.system(size: 20, weight: .semibold)).monospacedDigit()
        }
    }

    private var groupCount: Int { kinds.reduce(0) { $0 + $1.groups } }

    private var rows: [KindStats] {
        var rows = GroupKind.allCases.map { kind in
            kinds.first { $0.kind == kind.rawValue } ?? KindStats(kind: kind.rawValue)
        }
        rows += kinds.filter { GroupKind(rawValue: $0.kind) == nil }
        return rows
    }

    private var kindTable: some View {
        let most = Double(max(1, rows.map(\.reclaimable).max() ?? 1))
        return Grid(alignment: .leading, horizontalSpacing: 22, verticalSpacing: 8) {
            GridRow {
                Text("Kind")
                Text("Groups").gridColumnAlignment(.trailing)
                Text("Files").gridColumnAlignment(.trailing)
                Text("Total size").gridColumnAlignment(.trailing)
                Text("Reclaimable").gridColumnAlignment(.trailing)
                Text("")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            Divider().gridCellUnsizedAxes(.horizontal)
            ForEach(rows) { row in
                let empty = row.groups == 0
                GridRow {
                    HStack(spacing: 8) {
                        KindBadge(kind: row.kind)
                        Text(GroupKind(rawValue: row.kind)?.explanation ?? "")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Text(empty ? "–" : Fmt.count(row.groups))
                    Text(empty ? "–" : Fmt.count(row.files))
                    Text(empty ? "–" : Fmt.bytes(row.totalSize))
                    Text(empty ? "–" : (row.reclaimable > 0 ? Fmt.bytes(row.reclaimable) : "None"))
                    MeterBar(fraction: Double(row.reclaimable) / most, tint: Theme.kindColor(row.kind), height: 6)
                        .frame(minWidth: 120, maxWidth: 320)
                        .opacity(row.reclaimable > 0 ? 1 : 0.35)
                }
                .monospacedDigit()
                .foregroundStyle(empty ? .secondary : .primary)
            }
        }
        .font(.callout)
    }
}
