import SwiftUI

/// The review queue: uncertain links, one pair at a time, for the user's verdict.
///
/// A link is uncertain when its confidence is at least 0.5 and below 0.7. Such a pair is never
/// grouped by the matcher on its own; "Same video" or "Different" here settles it at the next
/// matcher run.
struct ReviewView: View {
    @Environment(LibraryStore.self) private var store
    @Environment(AppModel.self) private var model
    @Environment(EngineController.self) private var engine
    @Environment(\.openWindow) private var openWindow

    @State private var data = LibraryDatabase.ReviewData()
    @State private var loaded = false
    @State private var failure: String?
    @State private var index = 0
    @State private var detail: GroupDetail?
    @State private var saving = false
    /// Bumped after a verdict is written, so the queue is read again at once.
    @State private var revision = 0

    private struct DetailKey: Equatable {
        var pair: PairKey?
        var groups: Int
    }

    private struct QueueKey: Equatable {
        var groups: Int
        var waiting: Int
        var removed: Int
        var revision: Int
    }

    var body: some View {
        let current = data.items.indices.contains(index) ? data.items[index] : nil
        HStack(spacing: 0) {
            VStack(spacing: 0) {
                if let failure, data.items.isEmpty {
                    EmptyState(symbol: "exclamationmark.triangle", title: "The review queue could not be read", message: failure)
                } else if !loaded {
                    Color.clear
                } else if let current {
                    pair(current)
                    Divider()
                    actions(current)
                } else {
                    EmptyState(symbol: "checkmark.circle", title: "Nothing to review", message: emptyMessage)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            VerdictPanel(data: data, undo: undo)
                .frame(width: 300)
        }
        .navigationTitle("Review")
        .navigationSubtitle(subtitle)
        // S, D and the arrows, whichever control has the focus (the sidebar would take them otherwise).
        .keyCommands([
            KeyCommand(.character("s")) { if let current { decide(.same, current) } },
            KeyCommand(.character("d")) { if let current { decide(.different, current) } },
            KeyCommand(.right) { show(index + 1) },
            KeyCommand(.left) { show(index - 1) },
        ])
        .task(id: QueueKey(groups: store.groupsToken, waiting: store.reviewCount, removed: store.removals.states.count, revision: revision)) {
            await load()
        }
        // Read again when the matcher has rewritten the pairs: the same pair can carry new evidence.
        .task(id: DetailKey(pair: current?.id, groups: store.groupsToken)) {
            await loadDetail(current)
        }
    }

    private var subtitle: String {
        guard loaded, data.total > 0 else { return loaded ? "No uncertain matches" : "" }
        let bytes = data.items.reduce(Int64(0)) { $0 + $1.bytesAtStake }
        let more = data.total > data.items.count ? "  ·  showing the first \(Fmt.count(data.items.count))" : ""
        return "\(Fmt.count(data.total)) uncertain \(data.total == 1 ? "match" : "matches")  ·  up to \(Fmt.bytes(bytes)) to reclaim if they are duplicates\(more)"
    }

    private var emptyMessage: String {
        if data.verdicts.isEmpty {
            return "No link between two files is uncertain right now. Uncertain links appear here when the matcher finds two files that look or sound alike without being sure."
        }
        return "Every uncertain link has your verdict. The verdicts are listed on the right and can be withdrawn there."
    }

    // MARK: Loading

    private func load() async {
        guard let database = store.database else { return }
        do {
            let fresh = try await database.review()
            if Task.isCancelled { return }
            // Stay on the pair that is on screen; when it left the queue, the next one takes its place.
            if let key = model.reviewPair, let at = fresh.items.firstIndex(where: { $0.id == key }) {
                index = at
            } else {
                index = min(index, max(0, fresh.items.count - 1))
            }
            data = fresh
            model.reviewPair = fresh.items.indices.contains(index) ? fresh.items[index].id : nil
            failure = nil
            loaded = true
        } catch {
            if Task.isCancelled { return }
            failure = LibraryStore.describe(error)
            loaded = true
        }
    }

    private func loadDetail(_ item: ReviewItem?) async {
        guard let item, let database = store.database else {
            detail = nil
            return
        }
        model.detailLoading = true
        defer { model.detailLoading = false }
        guard let pairData = try? await database.pairDetail(a: item.pair.a, b: item.pair.b), !Task.isCancelled else { return }
        for member in pairData.members {
            if let frames = member.frames { ThumbnailStore.shared.remember(frames) }
        }
        let loaded = ReviewView.detail(for: item, data: pairData)
        if loaded != detail { detail = loaded }
    }

    /// The pair in the shape the group screens take: the longer file gives the time axis.
    static func detail(for item: ReviewItem, data: LibraryDatabase.GroupDetailData) -> GroupDetail {
        let reference = (item.b.duration ?? 0) > (item.a.duration ?? 0) ? item.b : item.a
        let summary = GroupSummary(
            id: -1, kind: "review", nFiles: 2, totalSize: item.a.size + item.b.size, reclaimable: 0, keeper: reference.id,
            confidence: item.pair.confidence, signals: [], reason: nil, potentialReclaimable: item.bytesAtStake,
            members: [item.a, item.b].map { GroupMemberName(fileID: $0.id, name: $0.name, relPath: $0.relPath) })
        return GroupDetail(group: summary, data: data)
    }

    // MARK: Moving through the queue

    private func show(_ newIndex: Int) {
        guard data.items.indices.contains(newIndex) else { return }
        index = newIndex
        model.reviewPair = data.items[newIndex].id
        note("showing pair \(newIndex + 1) of \(data.items.count)")
    }

    /// With `--verbose`: a line for what the screen just did, for smoke tests that press keys.
    private func note(_ text: String) {
        if Main.arguments.verbose { FileHandle.standardError.write(Data("review: \(text)\n".utf8)) }
    }

    private func decide(_ verdict: Verdict, _ item: ReviewItem) {
        guard !saving, store.canDecide else { return }
        saving = true
        Task {
            // The pair leaves the queue; whatever follows it moves up to this position.
            model.reviewPair = nil
            let saved = await store.setVerdict(verdict, for: item.id, names: (item.a.name, item.b.name))
            note("verdict \(verdict.rawValue) on files \(item.id.a) and \(item.id.b): \(saved ? "saved" : "not saved")")
            revision += 1
            saving = false
        }
    }

    private func undo(_ verdict: VerdictRecord) {
        guard !saving, store.canDecide else { return }
        saving = true
        Task {
            if await store.setVerdict(nil, for: verdict.id, names: (verdict.nameA, verdict.nameB)) {
                // Back in the queue: show it.
                model.reviewPair = verdict.id
            }
            revision += 1
            saving = false
        }
    }

    private func compare(_ item: ReviewItem) {
        guard let detail, let first = detail.referenceID, let second = detail.members.first(where: { $0.id != first })?.id,
              let request = CompareRequest(detail: detail, first: first, second: second) else { return }
        openWindow(id: CompareWindow.id, value: request)
    }

    // MARK: The pair

    private func pair(_ item: ReviewItem) -> some View {
        let explanation = ReviewExplanation.make(pair: item.pair, nameA: item.a.name, nameB: item.b.name)
        return ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                WhyPanel(explanation: explanation, confidence: item.pair.confidence, bytesAtStake: item.bytesAtStake)
                if let detail, detail.members.count == 2, Set(detail.members.map(\.id)) == Set([item.pair.a, item.pair.b]) {
                    HStack(alignment: .top, spacing: 12) {
                        ForEach(detail.members) { member in
                            ReviewFileCard(member: member, letter: detail.letter(for: member.id), isReference: member.id == detail.referenceID)
                        }
                    }
                    AlignmentPanel(detail: detail)
                    ReviewFramesPanel(detail: detail)
                    EvidencePanel(detail: detail)
                } else {
                    Color.clear.frame(height: 300)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
    }

    private func actions(_ item: ReviewItem) -> some View {
        HStack(spacing: 10) {
            Button {
                show(index - 1)
            } label: {
                Label("Back", systemImage: "chevron.left")
            }
            .keyboardShortcut(.leftArrow, modifiers: [])
            .disabled(index == 0)
            .help("The previous pair (←)")
            Button {
                show(index + 1)
            } label: {
                Label("Skip", systemImage: "chevron.right")
            }
            .keyboardShortcut(.rightArrow, modifiers: [])
            .disabled(index >= data.items.count - 1)
            .help("Leave this pair undecided and show the next one (→)")
            Text("Pair \(Fmt.count(index + 1)) of \(Fmt.count(data.items.count))")
                .font(.callout)
                .monospacedDigit()
                .foregroundStyle(.secondary)
            if let error = store.writeError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(Theme.critical)
                    .lineLimit(2)
            } else if store.readOnly {
                Text("Opened read-only: verdicts cannot be given.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 12)
            Button("Compare…") { compare(item) }
                .disabled(detail == nil)
                .help("Play both files side by side, aligned")
            Button {
                decide(.different, item)
            } label: {
                Label("Different", systemImage: "xmark")
            }
            .keyboardShortcut("d", modifiers: [])
            .disabled(!store.canDecide || saving)
            .help("These are two different videos: the link is dropped at the next matcher run (D)")
            Button {
                decide(.same, item)
            } label: {
                Label("Same video", systemImage: "checkmark")
            }
            .keyboardShortcut("s", modifiers: [])
            .buttonStyle(.borderedProminent)
            .disabled(!store.canDecide || saving)
            .help("These are the same video: they are grouped at the next matcher run (S)")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(Theme.subtleFill)
    }
}

// MARK: - Why it is uncertain

private struct WhyPanel: View {
    var explanation: ReviewExplanation
    var confidence: Double?
    var bytesAtStake: Int64

    var body: some View {
        Panel("Why this match is uncertain", subtitle: "\(Fmt.bytes(bytesAtStake)) to reclaim if it is a duplicate") {
            ConfidenceMeter(value: confidence)
                .font(.system(size: 12))
        } content: {
            VStack(alignment: .leading, spacing: 6) {
                Text(explanation.headline)
                    .font(.system(size: 14, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Text(explanation.detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if !explanation.points.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(explanation.points.enumerated()), id: \.offset) { _, point in
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text("•").font(.callout).foregroundStyle(.secondary)
                                Text(point)
                                    .font(.callout)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .padding(.top, 2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - A file's facts

private struct ReviewFileCard: View {
    var member: GroupMember
    var letter: String
    var isReference: Bool

    var body: some View {
        let file = member.file
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .top, spacing: 10) {
                ThumbnailView(request: .representative(fileID: file.id), cornerRadius: 4)
                    .frame(width: 112, height: 63)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        LetterTag(letter: letter, isReference: isReference)
                        Text(file.name)
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(2)
                            .truncationMode(.middle)
                    }
                    Text(file.folder)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                    Spacer(minLength: 0)
                    FileActionButtons(file: file)
                }
                Spacer(minLength: 0)
            }
            .frame(height: 63)
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 4) {
                GridRow {
                    fact("Size", Fmt.bytes(file.size))
                    fact("Duration", Fmt.duration(file.duration))
                }
                GridRow {
                    fact("Resolution", Fmt.resolution(file))
                    fact("Frame rate", Fmt.frameRate(file.fps))
                }
                GridRow {
                    fact("Video", [file.vcodec ?? "–", Fmt.bitrate(file.bitrate)].joined(separator: "  ·  "))
                    fact("Audio", Fmt.audio(file))
                }
            }
            .font(.system(size: 12))
            .monospacedDigit()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.subtleFill, in: RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous).strokeBorder(Color.primary.opacity(0.07)))
        .help(file.path)
    }

    @ViewBuilder
    private func fact(_ label: String, _ value: String) -> some View {
        Text(label).foregroundStyle(.secondary)
        Text(value)
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Frames

/// The same moments in both files, at the thumbnails' full size: one file above the other.
private struct ReviewFramesPanel: View {
    var detail: GroupDetail

    var body: some View {
        let samples = detail.alignment.samples
        Panel("Frames at the same moments", subtitle: subtitle) {
            if samples.isEmpty {
                Text("No thumbnails are stored for these files yet.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 150, maximum: 300), spacing: 12, alignment: .top), count: min(3, samples.count)),
                          alignment: .leading, spacing: 14) {
                    ForEach(samples) { sample in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 5) {
                                Text("\(sample.id + 1)")
                                    .font(.system(size: 9, weight: .bold, design: .rounded))
                                    .frame(width: 14, height: 14)
                                    .background(Color.primary.opacity(0.14), in: Circle())
                                Text(Fmt.duration(sample.referenceTime))
                                    .font(.system(size: 10.5))
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                            ForEach(detail.members) { member in
                                HStack(alignment: .top, spacing: 5) {
                                    LetterTag(letter: detail.letter(for: member.id), isReference: member.id == detail.referenceID)
                                    FrameCell(fileID: member.id, cell: sample.cells[member.id] ?? .notCovered,
                                              aligned: !detail.alignment.unalignedMembers.contains(member.id), aspect: aspect)
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private var aspect: Double {
        guard let frames = detail.members.first?.frames, frames.count > 0 else { return 16.0 / 9.0 }
        return min(16.0 / 9.0, max(0.8, frames.aspectRatio))
    }

    private var subtitle: String {
        if detail.alignment.unalignedMembers.isEmpty {
            return "the nearest stored keyframe within \(Int(GroupAlignment.frameTolerance)) s of each moment"
        }
        return "no alignment is recorded, so the frames are evenly spaced"
    }
}

// MARK: - Verdicts given

private struct VerdictPanel: View {
    var data: LibraryDatabase.ReviewData
    var undo: (VerdictRecord) -> Void

    @Environment(LibraryStore.self) private var store
    @Environment(EngineController.self) private var engine

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("Your verdicts").font(.headline)
                if !data.verdicts.isEmpty {
                    Text(Fmt.count(data.verdicts.count)).font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
                }
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 8)
            if data.pendingChanges > 0 {
                pending
                    .padding(.horizontal, 14)
                    .padding(.bottom, 10)
            }
            Divider()
            if data.verdicts.isEmpty {
                EmptyState(symbol: "rectangle.and.text.magnifyingglass", title: "No verdicts yet",
                           message: "A verdict you give is listed here and can be withdrawn.", compact: true)
                    .padding(.top, 20)
                Spacer(minLength: 0)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(data.verdicts.enumerated()), id: \.element.id) { index, verdict in
                            if index > 0 { Divider().opacity(0.5) }
                            row(verdict)
                        }
                    }
                    .padding(.horizontal, 14)
                }
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Theme.subtleFill.opacity(0.5).ignoresSafeArea())
    }

    private var pending: some View {
        let n = data.pendingChanges
        let running = store.matcherRunning || engine.matcherStarted
        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "clock").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.warning)
                Text("\(Fmt.count(n)) \(n == 1 ? "change takes" : "changes take") effect at the next matcher run.")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Button("Run matcher now") {
                    Task { await engine.runMatcher() }
                }
                .controlSize(.small)
                .disabled(!engine.canRun || running || engine.busy != nil)
                if running {
                    ProgressView().controlSize(.small)
                    Text("Matcher running").font(.caption).foregroundStyle(.secondary)
                }
            }
            if case .refused(let reason) = engine.matcher {
                Text(reason).font(.caption).foregroundStyle(Theme.critical).fixedSize(horizontal: false, vertical: true)
            } else if let reason = engine.availability.reason {
                Text(reason).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if case .missing(let path) = engine.health {
                Text("The engine is not at \(path).").font(.caption).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.warning.opacity(0.10), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func row(_ verdict: VerdictRecord) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verdict.nameA)
                .font(.system(size: 12))
                .lineLimit(1)
                .truncationMode(.middle)
            Text(verdict.nameB)
                .font(.system(size: 12))
                .lineLimit(1)
                .truncationMode(.middle)
            HStack(spacing: 6) {
                if verdict.value == .same {
                    Chip(text: "Same video", symbol: "checkmark", tint: Theme.good, prominent: true)
                } else {
                    Chip(text: "Different", symbol: "xmark", tint: Theme.neutral, prominent: true)
                }
                if verdict.pending {
                    Image(systemName: "clock")
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.warning)
                        .help("Given after the matcher last ran: it takes effect at the next run")
                }
                Text(Fmt.dayAndTime(verdict.decidedAt))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button("Undo") { undo(verdict) }
                    .controlSize(.small)
                    .disabled(!store.canDecide)
                    .help("Withdraw this verdict; the pair returns to the queue")
            }
        }
        .padding(.vertical, 7)
        .help("\(verdict.nameA)\n\(verdict.nameB)")
    }
}
