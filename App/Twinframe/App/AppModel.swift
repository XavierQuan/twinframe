import Foundation
import Observation
import SwiftUI

enum Screen: String, CaseIterable, Identifiable {
    case overview
    case duplicates
    case review
    case removed
    case files
    case activity

    var id: String { rawValue }

    var title: String {
        switch self {
        case .overview: return "Overview"
        case .duplicates: return "Duplicates"
        case .review: return "Review"
        case .removed: return "Removed"
        case .files: return "Files"
        case .activity: return "Activity"
        }
    }

    /// The digit that shows the screen with ⌘. The four screens that came first keep the numbers
    /// they had; the two new ones follow.
    var shortcut: Character {
        switch self {
        case .overview: return "1"
        case .duplicates: return "2"
        case .files: return "3"
        case .activity: return "4"
        case .review: return "5"
        case .removed: return "6"
        }
    }

    var symbol: String {
        switch self {
        case .overview: return "gauge.with.dots.needle.33percent"
        case .duplicates: return "square.on.square"
        case .review: return "rectangle.and.text.magnifyingglass"
        case .removed: return "archivebox"
        case .files: return "film.stack"
        case .activity: return "list.bullet.rectangle"
        }
    }
}

/// Navigation and filter state of the window. The snapshot mode drives the app through this.
@MainActor
@Observable
final class AppModel {
    var screen: Screen = .overview

    // Duplicates
    var kindFilter: String?
    var groupSearch = ""
    var selectedGroupID: Int64?
    /// The first group is selected once, when groups first show up; after that the selection is the user's.
    @ObservationIgnored var didAutoSelectGroup = false
    var groupSort: [KeyPathComparator<GroupSummary>] = [KeyPathComparator(\.reclaimable, order: .reverse)]
    /// Height of the group list above the detail; remembered between launches.
    var groupListHeight: CGFloat = 236 {
        didSet {
            if persistsSettings { UserDefaults.standard.set(Double(groupListHeight), forKey: "groupListHeight") }
        }
    }
    /// True while the selected group's detail is being read; the snapshot mode waits for it.
    var detailLoading = false

    // Files
    var fileStatusFilter: String?
    var fileSearch = ""
    var selectedFileID: Int64?
    var fileSort: [KeyPathComparator<FileRecord>] = [KeyPathComparator(\FileRecord.name)]
    var filesLoading = false

    // Overview
    var progressMetric: ProgressMetric = .files
    var showStartScan = false

    // Removal
    var showRemovalSheet = false
    var removedSelection: Set<Int64> = []
    var removedSort: [KeyPathComparator<RemovalRecord>] = [KeyPathComparator(\RemovalRecord.removedAt, order: .reverse)]

    // Review
    /// The pair on screen; nil shows the first one in the queue.
    var reviewPair: PairKey?

    var blurThumbnails: Bool {
        didSet {
            ThumbnailStore.shared.blur = blurThumbnails
            if persistsSettings { UserDefaults.standard.set(blurThumbnails, forKey: "blurThumbnails") }
        }
    }

    @ObservationIgnored private let persistsSettings: Bool

    init(blurThumbnails: Bool? = nil, persistsSettings: Bool = true) {
        self.persistsSettings = persistsSettings
        self.blurThumbnails = blurThumbnails ?? UserDefaults.standard.bool(forKey: "blurThumbnails")
        ThumbnailStore.shared.blur = self.blurThumbnails
        let savedHeight = UserDefaults.standard.double(forKey: "groupListHeight")
        if persistsSettings, savedHeight >= 110, savedHeight <= 520 { groupListHeight = CGFloat(savedHeight) }
    }

    /// Files of the selected group, to find it again when the matcher rewrites groups with new ids.
    @ObservationIgnored private(set) var selectionAnchor: Set<Int64> = []

    /// Call when the selection changes.
    func rememberSelection(in groups: [GroupSummary]) {
        selectionAnchor = Set(groups.first { $0.id == selectedGroupID }?.memberIDs ?? [])
    }

    /// Call when the groups in the list change. Keeps the selection on the group that holds the same files,
    /// and drops it when that group is gone.
    ///
    /// A group that is still one of the matcher's (`all`) but has left the list was dealt with: its other
    /// files were removed. The selection then moves to the group that followed it in the list as it was
    /// (`before`), so that going through the list one group at a time carries on where it was.
    func reconcileSelection(with groups: [GroupSummary], before: [GroupSummary] = [], all: [GroupSummary] = []) {
        guard let selected = selectedGroupID, !selectionAnchor.isEmpty else { return }
        if let current = groups.first(where: { $0.id == selected }), !selectionAnchor.isDisjoint(with: current.memberIDs) {
            selectionAnchor = Set(current.memberIDs)
            return
        }
        if all.contains(where: { $0.id == selected && !selectionAnchor.isDisjoint(with: $0.memberIDs) }) {
            let visible = visibleGroups(groups)
            let open = Set(visible.map(\.id))
            let order = visibleGroups(before).map(\.id)
            var next: Int64?
            if let index = order.firstIndex(of: selected) {
                next = order[(index + 1)...].first(where: open.contains) ?? order[..<index].last(where: open.contains)
            }
            selectedGroupID = next ?? visible.first?.id
            selectionAnchor = Set(groups.first { $0.id == selectedGroupID }?.memberIDs ?? [])
            return
        }
        let best = groups
            .map { (group: $0, shared: selectionAnchor.intersection($0.memberIDs).count) }
            .filter { $0.shared > 0 }
            .max { $0.shared < $1.shared }
        selectedGroupID = best?.group.id
        selectionAnchor = Set(best?.group.memberIDs ?? [])
    }

    /// Groups after the kind filter and the name search, in the table's sort order.
    func visibleGroups(_ groups: [GroupSummary]) -> [GroupSummary] {
        groups
            .filter { kindFilter == nil || $0.kind == kindFilter }
            .filter { $0.matches(search: groupSearch) }
            .sorted(using: groupSort + [KeyPathComparator(\.id)])
    }
}

enum ProgressMetric: String, CaseIterable, Identifiable {
    case files
    case data
    case video

    var id: String { rawValue }

    var title: String {
        switch self {
        case .files: return "Files"
        case .data: return "Data"
        case .video: return "Video hours"
        }
    }
}
