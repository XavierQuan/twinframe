import SwiftUI

/// The list of duplicate groups on top, the selected group's evidence below.
struct DuplicatesView: View {
    @Environment(LibraryStore.self) private var store
    @Environment(AppModel.self) private var model
    @Environment(EngineController.self) private var engine
    var body: some View {
        @Bindable var model = model
        // Open groups only: a group whose other files were removed has nothing left to decide.
        let visible = model.visibleGroups(store.openGroups)
        let selected = store.openGroups.first { $0.id == model.selectedGroupID }
        VStack(spacing: 0) {
            if store.groups.isEmpty {
                EmptyState(symbol: "square.on.square.dashed", title: "No duplicate groups yet",
                           message: emptyMessage)
            } else if store.openGroups.isEmpty {
                EmptyState(symbol: "checkmark.circle", title: "Every group is dealt with",
                           message: "The files you removed are on the Removed screen. New groups appear here after the next scan.")
            } else {
                GroupFilterBar(visibleCount: visible.count)
                Divider()
                if visible.isEmpty {
                    VStack(spacing: 10) {
                        EmptyState(symbol: "line.3.horizontal.decrease.circle", title: "No groups match",
                                   message: "No group fits the kind filter and the search text.", compact: true)
                        Button("Clear filters") {
                            model.kindFilter = nil
                            model.groupSearch = ""
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    GroupTable(groups: visible)
                        .frame(height: model.groupListHeight)
                    SplitHandle(height: $model.groupListHeight, range: 110...520)
                    if let selected {
                        GroupDetailView(group: selected)
                    } else {
                        EmptyState(symbol: "rectangle.and.hand.point.up.left", title: "Select a group",
                                   message: "Its files, their alignment and the evidence appear here.")
                    }
                }
            }
            Divider()
            DecisionFooter()
        }
        .navigationTitle("Duplicates")
        .navigationSubtitle(subtitle)
        .searchable(text: $model.groupSearch, placement: .toolbar, prompt: "Search file names")
        .onAppear { selectFirstGroupOnce(visible) }
        .onChange(of: store.openGroupsToken) { selectFirstGroupOnce(visible) }
        .sheet(isPresented: $model.showRemovalSheet) {
            RemovalSheet()
                .environment(store)
                .environment(model)
                .environment(engine)
        }
    }

    /// At launch the groups arrive a moment after the screen: select the first one when they do.
    private func selectFirstGroupOnce(_ visible: [GroupSummary]) {
        guard !model.didAutoSelectGroup, let first = visible.first else { return }
        model.didAutoSelectGroup = true
        if model.selectedGroupID == nil { model.selectedGroupID = first.id }
    }

    private var subtitle: String {
        guard !store.groups.isEmpty else { return "No groups yet" }
        let reclaimable = store.openGroups.reduce(Int64(0)) { $0 + $1.reclaimable }
        let count = store.openGroups.count
        var text = "\(Fmt.count(count)) \(count == 1 ? "group" : "groups")  ·  \(Fmt.bytes(reclaimable)) reclaimable"
        let dealtWith = store.groups.count - count
        if dealtWith > 0 { text += "  ·  \(Fmt.count(dealtWith)) dealt with" }
        return text
    }

    private var emptyMessage: String {
        let done = store.overview.done.files
        if done == 0 {
            return "Nothing has been analysed yet. Groups appear here once the scan has fingerprinted some files and the matcher has compared them."
        }
        return "\(Fmt.count(done)) files are analysed so far. Groups appear here as the matcher compares them; this list refreshes every few seconds."
    }
}

// MARK: - Filter bar

private struct GroupFilterBar: View {
    var visibleCount: Int

    @Environment(LibraryStore.self) private var store
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        HStack(spacing: 12) {
            Picker("Kind", selection: $model.kindFilter) {
                Text("All  \(Fmt.count(store.openGroups.count))").tag(String?.none)
                ForEach(store.kindCounts) { item in
                    Text("\(GroupKind(rawValue: item.kind)?.title ?? item.kind.capitalizedFirst)  \(Fmt.count(item.count))")
                        .tag(String?.some(item.kind))
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            Spacer()
            if visibleCount != store.openGroups.count {
                Text("\(Fmt.count(visibleCount)) of \(Fmt.count(store.openGroups.count)) groups")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }
}

// MARK: - Group list

private struct GroupTable: View {
    var groups: [GroupSummary]

    @Environment(LibraryStore.self) private var store
    @Environment(AppModel.self) private var model

    var body: some View {
        // Keeps the selected group in view when it is selected from elsewhere (at launch, or after
        // the matcher rewrote the groups).
        ScrollViewReader { proxy in
            table
                .onAppear { reveal(with: proxy) }
                .onChange(of: model.selectedGroupID) { reveal(with: proxy) }
                // A new filter, search or sort order gets a new table. Changing hundreds of rows of one
                // table at once makes AppKit log a warning about its row-height bookkeeping.
                .id(Arrangement(kind: model.kindFilter, search: model.groupSearch, sort: model.groupSort))
        }
    }

    private struct Arrangement: Hashable {
        var kind: String?
        var search: String
        var sort: [KeyPathComparator<GroupSummary>]
    }

    private func reveal(with proxy: ScrollViewProxy) {
        if let id = model.selectedGroupID, groups.contains(where: { $0.id == id }) { proxy.scrollTo(id) }
    }

    private var table: some View {
        @Bindable var model = model
        return Table(groups, selection: $model.selectedGroupID, sortOrder: $model.groupSort) {
            TableColumn("Keeper", value: \.referenceName) { group in
                HStack(spacing: 9) {
                    ThumbnailView(request: group.reference.map { .representative(fileID: $0.fileID) }, cornerRadius: 3)
                        .frame(width: 50, height: 28)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(group.referenceName)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(group.reason ?? group.referenceFolder)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(group.reason == nil ? .middle : .tail)
                    }
                }
                .padding(.vertical, 1)
            }
            .width(min: 200, ideal: 330)

            TableColumn("Kind", value: \.kindRank) { group in
                KindBadge(kind: group.kind)
            }
            .width(104)

            TableColumn("Files", value: \.nFiles) { group in
                Text(Fmt.count(group.nFiles)).monospacedDigit()
            }
            .width(34)
            .alignment(.trailing)

            TableColumn("Total size", value: \.totalSize) { group in
                Text(Fmt.bytes(group.totalSize)).monospacedDigit()
            }
            .width(72)
            .alignment(.trailing)

            TableColumn("Reclaimable", value: \.reclaimable) { group in
                Text(group.reclaimable > 0 ? Fmt.bytes(group.reclaimable) : "None")
                    .monospacedDigit()
                    .foregroundStyle(group.reclaimable > 0 ? .primary : .secondary)
            }
            .width(96)
            .alignment(.trailing)

            TableColumn("Confidence", value: \.confidenceValue) { group in
                ConfidenceMeter(value: group.confidence)
            }
            .width(92)

            TableColumn("Signals", value: \.signalCount) { group in
                SignalBadges(signals: group.signals)
            }
            .width(min: 150, ideal: 240)

            TableColumn("Decisions") { group in
                DecisionSummary(group: group, decisions: store.decisions, removed: store.removals.states)
            }
            .width(min: 90, ideal: 118)
        }
    }
}

/// How far the review of a group has got.
private struct DecisionSummary: View {
    var group: GroupSummary
    var decisions: [Int64: Decision]
    var removed: [Int64: RemovalState] = [:]

    var body: some View {
        let ids = group.memberIDs.filter { removed[$0] == nil }
        let gone = group.memberIDs.count - ids.count
        let keep = ids.filter { decisions[$0] == .keep }.count
        let remove = ids.filter { decisions[$0] == .remove }.count
        if keep + remove == 0 {
            if gone > 0 {
                HStack(spacing: 4) {
                    Image(systemName: "archivebox").font(.system(size: 9.5)).foregroundStyle(Theme.neutral)
                    Text("\(gone) removed").foregroundStyle(.secondary)
                }
                .lineLimit(1)
                .help("\(gone) of this group's files \(gone == 1 ? "is" : "are") removed already. The group is updated when the matcher runs again.")
            } else {
                Text("–").foregroundStyle(.tertiary)
            }
        } else {
            let complete = keep + remove == ids.count
            HStack(spacing: 8) {
                Image(systemName: complete ? "checkmark.circle.fill" : "circle.lefthalf.filled")
                    .font(.system(size: 10.5))
                    .foregroundStyle(complete ? Theme.good : Theme.neutral)
                if keep > 0 {
                    Text("Keep \(keep)")
                }
                if remove > 0 {
                    HStack(spacing: 3) {
                        Image(systemName: "trash").font(.system(size: 9.5)).foregroundStyle(Theme.critical)
                        Text("\(remove)")
                    }
                }
            }
            .monospacedDigit()
            .lineLimit(1)
            .help("\(keep) to keep, \(remove) to remove. " + (complete ? "Every file in this group has a decision." : "Some files in this group have no decision yet."))
        }
    }
}

// MARK: - Split handle

/// A draggable divider between the list and the detail.
struct SplitHandle: View {
    @Binding var height: CGFloat
    var range: ClosedRange<CGFloat>

    @State private var start: CGFloat?
    @State private var hovering = false

    var body: some View {
        ZStack {
            Rectangle().fill(Theme.subtleFill)
            Rectangle().fill(Theme.hairline).frame(height: 1).frame(maxHeight: .infinity, alignment: .top)
            Rectangle().fill(Theme.hairline).frame(height: 1).frame(maxHeight: .infinity, alignment: .bottom)
            Capsule().fill(Color.primary.opacity(hovering || start != nil ? 0.35 : 0.18)).frame(width: 36, height: 3)
        }
        .frame(height: 9)
        .contentShape(Rectangle())
        .onHover { inside in
            hovering = inside
            if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
        }
        .gesture(
            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                .onChanged { value in
                    let origin = start ?? height
                    if start == nil { start = height }
                    height = min(range.upperBound, max(range.lowerBound, origin + value.translation.height))
                }
                .onEnded { _ in start = nil }
        )
        .help("Drag to resize the list")
    }
}

// MARK: - Footer

/// Totals of what is marked for removal, and the way to carry it out.
struct DecisionFooter: View {
    @Environment(LibraryStore.self) private var store
    @Environment(AppModel.self) private var model

    var body: some View {
        let removal = store.removal
        HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Marked for removal")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    Text(removal.files == 0 ? "Nothing yet" : "\(Fmt.count(removal.files)) \(removal.files == 1 ? "file" : "files")  ·  \(Fmt.bytes(removal.bytes))")
                        .font(.system(size: 13, weight: .semibold))
                        .monospacedDigit()
                    if removal.kept > 0 {
                        Text("\(Fmt.count(removal.kept)) marked to keep")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
            }
            if let error = store.writeError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(Theme.critical)
                    .lineLimit(2)
            }
            Spacer(minLength: 12)
            Text(note)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
                .lineLimit(2)
            Button {
                model.showRemovalSheet = true
            } label: {
                Label("Remove marked files…", systemImage: "trash")
            }
            .disabled(!store.canDecide || removal.files == 0 || store.fileWorkRunning)
            .help(help)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Theme.subtleFill)
    }

    private var note: String {
        if store.readOnly { return "Opened read-only: decisions cannot be changed and no file is moved." }
        let waiting = store.removals.quarantined.count
        if waiting > 0 {
            return "Removed files go to a quarantine folder in the library. \(Fmt.count(waiting)) \(waiting == 1 ? "waits" : "wait") there now."
        }
        return "Removed files go to a quarantine folder in the library and can be put back."
    }

    private var help: String {
        if store.readOnly { return "The database is open read-only." }
        if store.removal.files == 0 { return "Mark files with Remove in a group first." }
        return "Shows what would be moved to the quarantine folder, and asks before moving anything"
    }
}
