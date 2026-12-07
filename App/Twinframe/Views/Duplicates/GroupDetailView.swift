import SwiftUI

/// Everything the detail of one group shows, computed once per load.
struct GroupDetail: Equatable {
    var group: GroupSummary
    /// The reference (keeper) first, then by rank.
    var members: [GroupMember]
    var pairs: [PairRecord]
    var alignment: GroupAlignment
    var evidence: [PairEvidence]
    /// A for the reference, then B, C, … in member order.
    var letters: [Int64: String]

    var referenceID: Int64? { alignment.referenceID }

    init(group: GroupSummary, data: LibraryDatabase.GroupDetailData) {
        self.group = group
        var members = data.members
        if let keeper = group.keeper, let index = members.firstIndex(where: { $0.id == keeper }), index != 0 {
            members.insert(members.remove(at: index), at: 0)
        }
        self.members = members
        pairs = data.pairs
        alignment = GroupAlignment(members: members, pairs: data.pairs, keeper: group.keeper, kind: group.kind)
        var letters: [Int64: String] = [:]
        for (index, member) in members.enumerated() {
            letters[member.id] = GroupDetail.letter(index)
        }
        self.letters = letters
        let order = members.map(\.id)
        let reference = alignment.referenceID
        evidence = data.pairs
            .map { PairEvidence(pair: $0, reference: reference, order: order) }
            .sorted { lhs, rhs in
                let l = (lhs.first == reference ? 0 : 1, order.firstIndex(of: lhs.first) ?? 0, order.firstIndex(of: lhs.second) ?? 0)
                let r = (rhs.first == reference ? 0 : 1, order.firstIndex(of: rhs.first) ?? 0, order.firstIndex(of: rhs.second) ?? 0)
                return l < r
            }
    }

    /// A, B, … Z, then AA, AB, …
    static func letter(_ index: Int) -> String {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ")
        if index < 26 { return String(alphabet[index]) }
        return String(alphabet[(index / 26 - 1) % 26]) + String(alphabet[index % 26])
    }

    func letter(for fileID: Int64) -> String { letters[fileID] ?? "?" }
    func member(_ fileID: Int64) -> GroupMember? { members.first { $0.id == fileID } }

    /// What accepting the engine's roles means for each file. Related files are never suggested for removal.
    var suggestions: [(fileID: Int64, decision: Decision)] {
        members.compactMap { member in
            switch member.role {
            case "keep", "related": return (member.id, .keep)
            case "duplicate", "contained": return (member.id, .remove)
            default: return nil
            }
        }
    }
}

struct GroupDetailView: View {
    var group: GroupSummary

    @Environment(LibraryStore.self) private var store
    @Environment(AppModel.self) private var model
    @State private var detail: GroupDetail?
    @State private var failure: String?

    private struct LoadKey: Equatable {
        var group: GroupSummary
        var token: Int
    }

    var body: some View {
        Group {
            if let detail, detail.group.id == group.id {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        GroupHeader(detail: detail)
                        MemberTable(detail: detail)
                        AlignmentPanel(detail: detail)
                        HStack(alignment: .top, spacing: 12) {
                            AlignedFramesPanel(detail: detail)
                            EvidencePanel(detail: detail)
                                .frame(width: 348)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
            } else if let failure {
                EmptyState(symbol: "exclamationmark.triangle", title: "The group could not be read", message: failure)
            } else {
                Color.clear
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: LoadKey(group: group, token: store.groupsToken)) {
            await load()
        }
    }

    private func load() async {
        guard let database = store.database else { return }
        model.detailLoading = true
        defer { model.detailLoading = false }
        do {
            let data = try await database.groupDetail(groupID: group.id)
            if Task.isCancelled { return }
            for member in data.members {
                if let frames = member.frames { ThumbnailStore.shared.remember(frames) }
            }
            let loaded = GroupDetail(group: group, data: data)
            if loaded != detail { detail = loaded }
            failure = nil
        } catch {
            if Task.isCancelled { return }
            failure = (error as? LocalizedError)?.errorDescription ?? "\(error)"
        }
    }
}

// MARK: - Header

private struct GroupHeader: View {
    var detail: GroupDetail

    @Environment(LibraryStore.self) private var store

    /// Members that are still in the library. A removed file stays in its group until the matcher runs again.
    private var remaining: [GroupMember] {
        detail.members.filter { store.removedState(of: $0.id) == nil }
    }

    /// What accepting the engine's roles means for the files that are still there. Nothing is
    /// suggested once the keeper itself is gone.
    private var suggestions: [(fileID: Int64, decision: Decision)] {
        let present = Set(remaining.map(\.id))
        if let keeper = detail.group.keeper, !present.contains(keeper) { return [] }
        return detail.suggestions.filter { present.contains($0.fileID) }
    }

    var body: some View {
        let group = detail.group
        let remaining = self.remaining
        let decided = remaining.filter { store.decisions[$0.id] != nil }.count
        let allRemoved = !remaining.isEmpty && remaining.allSatisfy { store.decisions[$0.id] == .remove }
        HStack(alignment: .center, spacing: 10) {
            KindBadge(kind: group.kind)
            VStack(alignment: .leading, spacing: 1) {
                Text(summary(group))
                    .font(.system(size: 13, weight: .semibold))
                    .monospacedDigit()
                    .lineLimit(1)
                Text(group.reason ?? group.kindValue?.explanation ?? "")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 10)
            if allRemoved {
                Label(remaining.count < detail.members.count ? "Every remaining copy is marked for removal" : "Every copy is marked for removal",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline)
                    .foregroundStyle(Theme.warning)
                    .help("Keep at least one file of a group. A file is only removed while another copy stays.")
            }
            if decided > 0 {
                Button("Clear decisions") {
                    Task { await store.setDecision(nil, for: remaining.map(\.id)) }
                }
                .disabled(!store.canDecide)
            }
            Button {
                Task { await acceptSuggestions() }
            } label: {
                Label("Accept suggestions", systemImage: "checkmark.circle")
            }
            .buttonStyle(.borderedProminent)
            .disabled(!store.canDecide || suggestions.isEmpty || suggestionsApplied)
            .help(acceptHelp)
        }
    }

    private func summary(_ group: GroupSummary) -> String {
        var parts = ["\(Fmt.count(detail.members.count)) files", "\(Fmt.bytes(group.totalSize)) in total"]
        let gone = detail.members.count - remaining.count
        // The group's size and what can be reclaimed count the files that are left.
        if gone > 0 { parts[0] = "\(Fmt.count(remaining.count)) files left, \(Fmt.count(gone)) removed" }
        if group.reclaimable > 0 {
            parts.append("\(Fmt.bytes(group.reclaimable)) reclaimable")
        } else if let potential = group.potentialReclaimable, potential > 0 {
            parts.append("nothing to reclaim yet, \(Fmt.bytes(potential)) if confirmed")
        } else {
            parts.append("nothing to reclaim")
        }
        if let confidence = group.confidence { parts.append("confidence \(Fmt.percent(confidence))") }
        return parts.joined(separator: "  ·  ")
    }

    private var suggestionsApplied: Bool {
        !suggestions.isEmpty && suggestions.allSatisfy { store.decisions[$0.fileID] == $0.decision }
    }

    private var acceptHelp: String {
        if store.readOnly { return "The database is open read-only." }
        if suggestions.isEmpty && remaining.count < detail.members.count { return "The suggested keeper of this group is removed; decide the remaining files by hand." }
        let remove = suggestions.filter { $0.decision == .remove }.count
        let keep = suggestions.count - remove
        return "Marks \(keep) to keep and \(remove) to remove, following the suggested roles. Related files are kept."
    }

    private func acceptSuggestions() async {
        let keep = suggestions.filter { $0.decision == .keep }.map(\.fileID)
        let remove = suggestions.filter { $0.decision == .remove }.map(\.fileID)
        await store.setDecision(.keep, for: keep)
        await store.setDecision(.remove, for: remove)
    }
}

// MARK: - Members

private struct MemberColumns {
    static let spacing: CGFloat = 8
    let letter: CGFloat = 18
    let thumbnail: CGFloat = 56
    let size: CGFloat = 60
    let duration: CGFloat = 52
    let resolution: CGFloat = 72
    let codec: CGFloat = 42
    let bitrate: CGFloat = 72
    let frameRate: CGFloat = 34
    let audio: CGFloat = 80
    let role: CGFloat = 86
    let decision: CGFloat = 146
    let actions: CGFloat = 64
    var name: CGFloat = 200
    var note: CGFloat = 110

    init(total: CGFloat) {
        let fixed = letter + thumbnail + size + duration + resolution + codec + bitrate + frameRate + audio + role + decision + actions
        let flexible = max(220, total - fixed - MemberColumns.spacing * 13)
        note = min(260, max(96, flexible * 0.32))
        name = flexible - note
    }
}

private struct MemberTable: View {
    var detail: GroupDetail

    private let rowHeight: CGFloat = 46
    private let headerHeight: CGFloat = 22

    var body: some View {
        GeometryReader { proxy in
            let columns = MemberColumns(total: proxy.size.width - 20)
            VStack(spacing: 0) {
                header(columns)
                    .frame(height: headerHeight)
                ForEach(detail.members) { member in
                    Divider().opacity(0.6)
                    MemberRow(member: member, letter: detail.letter(for: member.id),
                              isReference: member.id == detail.referenceID, columns: columns,
                              compare: detail.referenceID.flatMap { CompareRequest(detail: detail, first: $0, second: member.id) })
                        .frame(height: rowHeight - 1)
                }
            }
            .padding(.horizontal, 10)
        }
        .frame(height: headerHeight + CGFloat(detail.members.count) * rowHeight)
        .background(Theme.subtleFill, in: RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous).strokeBorder(Color.primary.opacity(0.07)))
    }

    private func header(_ c: MemberColumns) -> some View {
        HStack(spacing: MemberColumns.spacing) {
            Text("").frame(width: c.letter)
            Text("").frame(width: c.thumbnail)
            Text("Name and folder").frame(width: c.name, alignment: .leading)
            Text("Size").frame(width: c.size, alignment: .trailing)
            Text("Duration").frame(width: c.duration, alignment: .trailing)
            Text("Resolution").frame(width: c.resolution, alignment: .trailing)
            Text("Codec").frame(width: c.codec, alignment: .leading)
            Text("Bitrate").frame(width: c.bitrate, alignment: .trailing)
            Text("Fps").frame(width: c.frameRate, alignment: .trailing)
            Text("Audio").frame(width: c.audio, alignment: .leading)
            Text("Role").frame(width: c.role, alignment: .leading)
            Text("Quality note").frame(width: c.note, alignment: .leading)
            Text("Decision").frame(width: c.decision, alignment: .leading)
            Text("").frame(width: c.actions)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }
}

private struct MemberRow: View {
    var member: GroupMember
    var letter: String
    var isReference: Bool
    var columns: MemberColumns
    /// This file beside the reference, for the Compare window; nil for the reference itself.
    var compare: CompareRequest?

    @Environment(LibraryStore.self) private var store
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let file = member.file
        let c = columns
        let removed = store.removedState(of: file.id)
        HStack(spacing: MemberColumns.spacing) {
            LetterTag(letter: letter, isReference: isReference)
                .frame(width: c.letter)
            ThumbnailView(request: .representative(fileID: file.id), cornerRadius: 3)
                .frame(width: c.thumbnail, height: 32)
            VStack(alignment: .leading, spacing: 1) {
                Text(file.name)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(file.folder)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            .frame(width: c.name, alignment: .leading)
            .help(file.path)
            Text(Fmt.bytes(file.size)).frame(width: c.size, alignment: .trailing)
            Text(Fmt.duration(file.duration)).frame(width: c.duration, alignment: .trailing)
            Text(Fmt.resolution(file)).frame(width: c.resolution, alignment: .trailing)
            Text(file.vcodec ?? "–").frame(width: c.codec, alignment: .leading)
            Text(Fmt.bitrate(file.bitrate)).frame(width: c.bitrate, alignment: .trailing)
            Text(Fmt.frameRate(file.fps)).frame(width: c.frameRate, alignment: .trailing)
            Text(Fmt.audio(file)).frame(width: c.audio, alignment: .leading)
            RoleBadge(role: member.role)
                .frame(width: c.role, alignment: .leading)
            Text((member.note ?? "").capitalizedFirst)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .frame(width: c.note, alignment: .leading)
                .help(noteHelp)
            Group {
                if let removed {
                    RemovedBadge(state: removed)
                } else {
                    DecisionControl(fileID: file.id)
                }
            }
            .frame(width: c.decision, alignment: .leading)
            HStack(spacing: 2) {
                Button {
                    if let compare { openWindow(id: CompareWindow.id, value: compare) }
                } label: {
                    Image(systemName: "play.rectangle.on.rectangle")
                }
                .buttonStyle(.borderless)
                .font(.system(size: 13))
                .disabled(compare == nil)
                .opacity(compare == nil ? 0 : 1)
                .help("Compare with \(compare?.reference.letter ?? "the reference"): play both side by side, aligned")
                .accessibilityLabel("Compare with the reference")
                FileActionButtons(file: file)
            }
            .frame(width: c.actions, alignment: .trailing)
            .disabled(removed != nil)
            .opacity(removed == nil ? 1 : 0.35)
        }
        .font(.system(size: 12))
        .monospacedDigit()
        .lineLimit(1)
        .foregroundStyle(removed == nil ? Color.primary : Color.secondary)
        .contentShape(Rectangle())
        .contextMenu {
            if removed == nil { FileContextMenu(file: file) }
        }
    }

    private var noteHelp: String {
        var parts: [String] = []
        if let note = member.note, !note.isEmpty { parts.append(note) }
        if let score = member.qualityScore { parts.append("Quality score \(String(format: "%.2f", score))") }
        if let rank = member.rank { parts.append("Rank \(rank)") }
        return parts.joined(separator: "\n")
    }
}

/// Shown in place of the decision buttons for a file that has left the library.
struct RemovedBadge: View {
    var state: RemovalState

    var body: some View {
        switch state {
        case .quarantined:
            Chip(text: "In quarantine", symbol: "archivebox.fill", tint: Theme.neutral, prominent: true)
                .help("Removed: the file is in the quarantine folder. Put it back or delete it for good on the Removed screen. It leaves this group when the matcher runs again.")
        case .purged:
            Chip(text: "Deleted", symbol: "trash.fill", tint: Theme.neutral, prominent: true)
                .help("Removed and deleted for good. It leaves this group when the matcher runs again.")
        case .restored:
            EmptyView()
        }
    }
}

/// Keep or Remove for one file. Pressing the active choice again clears it.
struct DecisionControl: View {
    var fileID: Int64

    @Environment(LibraryStore.self) private var store

    var body: some View {
        let current = store.decisions[fileID]
        HStack(spacing: 4) {
            choice("Keep", symbol: "checkmark", decision: .keep, current: current, tint: Theme.good)
            choice("Remove", symbol: "trash", decision: .remove, current: current, tint: Theme.critical)
        }
        .disabled(!store.canDecide)
        .opacity(store.canDecide ? 1 : 0.6)
    }

    private func choice(_ title: String, symbol: String, decision: Decision, current: Decision?, tint: Color) -> some View {
        let active = current == decision
        return Button {
            Task { await store.setDecision(active ? nil : decision, for: [fileID]) }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: symbol).font(.system(size: 9, weight: .bold))
                Text(title).font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(active ? Color.white : Color.primary)
            .padding(.horizontal, 7)
            .frame(height: 21)
            .background(active ? tint : Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(active ? "Clear this decision" : "Mark this file to \(title.lowercased())")
    }
}
