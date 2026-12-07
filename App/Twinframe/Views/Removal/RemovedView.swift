import AppKit
import SwiftUI

/// What an action on the Removed screen did, in a line or a few.
struct ActionReport: Equatable {
    var headline: String
    var problems: [String] = []
    var isError = false

    static func putBack(_ outcome: LedgerOutcome) -> ActionReport {
        let n = outcome.done.count
        var report = ActionReport(headline: n == 0 ? "No file was put back." : "\(Fmt.count(n)) \(n == 1 ? "file is" : "files are") back in the library.")
        report.problems = outcome.skipped.map { "\($0.record.name): \($0.reason)" }
        if let failure = outcome.failure {
            report.isError = true
            report.problems.insert("Stopped at an error. \(failure)", at: 0)
        }
        if !outcome.notAttempted.isEmpty {
            report.problems.append("\(Fmt.count(outcome.notAttempted.count)) more \(outcome.notAttempted.count == 1 ? "file was" : "files were") not attempted and are still in quarantine.")
        }
        return report
    }

    static func orphans(_ outcome: OrphanOutcome) -> ActionReport {
        let n = outcome.done.count
        var report = ActionReport(headline: n == 0 ? "No file was put back." : "\(Fmt.count(n)) unrecorded \(n == 1 ? "file is" : "files are") back in the library.")
        report.problems = outcome.skipped.map { "\($0.orphan.name): \($0.reason)" }
        if let failure = outcome.failure {
            report.isError = true
            report.problems.insert("Stopped at an error. \(failure)", at: 0)
        }
        if !outcome.notAttempted.isEmpty {
            report.problems.append("\(Fmt.count(outcome.notAttempted.count)) more were not attempted.")
        }
        return report
    }
}

/// Every file in the quarantine folder: put it back, or delete it for good.
struct RemovedView: View {
    @Environment(LibraryStore.self) private var store
    @Environment(AppModel.self) private var model
    @State private var scan = QuarantineScan()
    @State private var scanning = false
    @State private var report: ActionReport?
    @State private var purgeRequest: PurgeRequest?
    @State private var working = false
    @AppStorage(LostKeptCopyAcknowledgement.key) private var dismissedLost = ""

    var body: some View {
        let records = store.removals.quarantined.sorted(using: model.removedSort + [KeyPathComparator(\RemovalRecord.fileID)])
        let selected = records.filter { model.removedSelection.contains($0.fileID) }
        VStack(spacing: 0) {
            QuarantineSummary(snapshot: store.removals, root: store.overview.root, missing: scan.missing.count)
            let lost = LostKeptCopyAcknowledgement.unseen(store.removals.lostKeptCopies, stored: dismissedLost)
            if !lost.isEmpty {
                LostKeptCopiesPanel(entries: lost) { dismissedLost = LostKeptCopyAcknowledgement.adding(lost, to: dismissedLost) }
                    .padding(.horizontal, Theme.pagePadding)
                    .padding(.bottom, 12)
            }
            if let report {
                ReportBanner(report: report) { self.report = nil }
                    .padding(.horizontal, Theme.pagePadding)
                    .padding(.bottom, 12)
            }
            if let problem = scan.problem {
                Notice(symbol: "externaldrive.badge.exclamationmark", tint: Theme.warning, text: problem, lineLimit: 2)
                    .padding(.horizontal, Theme.pagePadding)
                    .padding(.bottom, 12)
            }
            Divider()
            if records.isEmpty {
                EmptyState(symbol: "archivebox", title: "Nothing is in quarantine", message: emptyMessage)
            } else {
                table(records)
            }
            if !scan.orphans.isEmpty {
                Divider()
                OrphanPanel(orphans: scan.orphans, root: store.overview.root, enabled: store.canDecide && !working) {
                    await act { ActionReport.orphans(await store.putBackOrphans(scan.orphans.filter { $0.blocked == nil })) }
                }
            }
            Divider()
            footer(records: records, selected: selected)
        }
        .navigationTitle("Removed")
        .navigationSubtitle(subtitle)
        .task(id: store.removals) { await rescan() }
        .onChange(of: store.removals.quarantined.map(\.fileID)) { _, ids in
            model.removedSelection.formIntersection(ids)
        }
        .sheet(item: $purgeRequest, onDismiss: { Task { await rescan() } }) { request in
            PurgeSheet(request: request)
                .environment(store)
        }
    }

    private var subtitle: String {
        let records = store.removals.quarantined
        guard !records.isEmpty else { return "Nothing in quarantine" }
        return "\(Fmt.count(records.count)) \(records.count == 1 ? "file" : "files")  ·  \(Fmt.bytes(store.removals.quarantinedBytes)) in quarantine"
    }

    private var emptyMessage: String {
        if store.removals.purgedFiles > 0 {
            return "Every removed file has been deleted for good or put back. Files you remove on the Duplicates screen wait here first."
        }
        return "Files you remove on the Duplicates screen are moved to a quarantine folder inside the library and listed here. From here they can be put back or deleted for good."
    }

    private func rescan() async {
        scanning = true
        scan = await store.scanQuarantine()
        scanning = false
    }

    private func act(_ work: () async -> ActionReport) async {
        working = true
        report = await work()
        working = false
        await rescan()
    }

    // MARK: Table

    private func table(_ records: [RemovalRecord]) -> some View {
        @Bindable var model = model
        let root = store.overview.root
        return Table(records, selection: $model.removedSelection, sortOrder: $model.removedSort) {
            TableColumn("Name", value: \RemovalRecord.name) { record in
                HStack(spacing: 9) {
                    ThumbnailView(request: .representative(fileID: record.fileID), cornerRadius: 3)
                        .frame(width: 50, height: 28)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(record.name)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if scan.missing.contains(record.fileID) {
                            Label("Not in the quarantine folder any more", systemImage: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(Theme.warning)
                                .lineLimit(1)
                        }
                    }
                }
                .padding(.vertical, 1)
                .help(record.quarantinePath)
            }
            .width(min: 200, ideal: 320)

            TableColumn("Original folder", value: \RemovalRecord.originalFolder) { record in
                Text(RemovedView.folder(record.originalFolder, root: root))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .help(record.originalPath)
            }
            .width(min: 120, ideal: 220)

            TableColumn("Size", value: \RemovalRecord.size) { record in
                Text(Fmt.bytes(record.size)).monospacedDigit()
            }
            .width(72)
            .alignment(.trailing)

            TableColumn("Removed", value: \RemovalRecord.removedAt) { record in
                Text(Fmt.dayAndTime(record.removedAt)).monospacedDigit().foregroundStyle(.secondary)
            }
            .width(min: 90, ideal: 120)

            TableColumn("Copy that stays", value: \RemovalRecord.keptLabel) { record in
                HStack(spacing: 5) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(record.keptName == nil ? Theme.neutral : Theme.good)
                    Text(record.keptLabel)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .help(record.keptPath ?? "No kept copy is recorded")
            }
            .width(min: 160, ideal: 280)
        }
        .contextMenu(forSelectionType: Int64.self) { ids in
            if let id = ids.first, let record = records.first(where: { $0.fileID == id }) {
                Button("Show in Finder") { RemovedView.reveal(record.quarantinePath) }
                if let kept = record.keptPath {
                    Button("Show the copy that stays in Finder") { RemovedView.reveal(kept) }
                }
            }
        }
    }

    /// The folder as it reads inside the library.
    static func folder(_ folder: String, root: String?) -> String {
        guard let root, !root.isEmpty else { return folder }
        if folder == root { return "/" }
        return folder.hasPrefix(root + "/") ? String(folder.dropFirst(root.count + 1)) : folder
    }

    static func reveal(_ path: String) {
        guard FileManager.default.fileExists(atPath: path) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    // MARK: Footer

    private func footer(records: [RemovalRecord], selected: [RemovalRecord]) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Text(selected.isEmpty ? "No file selected" : "\(Fmt.count(selected.count)) selected  ·  \(Fmt.bytes(selected.reduce(0) { $0 + $1.size }))")
                    .font(.system(size: 13, weight: .semibold))
                    .monospacedDigit()
                Text(store.readOnly ? "Opened read-only: nothing can be put back or deleted."
                     : "Put back moves a file to where it was. Deleting frees the space and cannot be undone.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if working || scanning {
                ProgressView().controlSize(.small)
            }
            Spacer(minLength: 12)
            Button {
                Task { await act { ActionReport.putBack(await store.putBack(selected)) } }
            } label: {
                Label("Put back", systemImage: "arrow.uturn.backward")
            }
            .disabled(selected.isEmpty || !store.canDecide || working)
            .help("Moves the selected files back to their original folders")
            Button {
                purgeRequest = PurgeRequest(records: selected, emptying: false)
            } label: {
                Label("Delete permanently…", systemImage: "trash")
            }
            .disabled(selected.isEmpty || !store.canDecide || working)
            Button {
                purgeRequest = PurgeRequest(records: records, emptying: true)
            } label: {
                Label("Empty quarantine…", systemImage: "trash.slash")
            }
            .disabled(records.isEmpty || !store.canDecide || working)
            .help("Deletes every file in the quarantine folder for good, after a confirmation")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Theme.subtleFill)
    }
}

extension RemovalRecord {
    var keptLabel: String { keptName ?? "Not recorded" }
}

// MARK: - Summary

private struct QuarantineSummary: View {
    var snapshot: RemovalSnapshot
    var root: String?
    var missing: Int

    var body: some View {
        let quarantine = root.flatMap { QuarantinePaths.quarantineRoot(library: $0) }
        HStack(alignment: .top, spacing: 12) {
            figure("Waiting in quarantine", snapshot.quarantined.isEmpty ? "Nothing" : Fmt.bytes(snapshot.quarantinedBytes),
                   snapshot.quarantined.isEmpty ? "No file is in the quarantine folder"
                   : "\(Fmt.count(snapshot.quarantined.count)) \(snapshot.quarantined.count == 1 ? "file" : "files"); still takes up space"
                   + (missing > 0 ? "  ·  \(Fmt.count(missing)) not found there" : ""))
            figure("Freed for good", snapshot.purgedFiles == 0 ? "Nothing yet" : Fmt.bytes(snapshot.purgedBytes),
                   snapshot.purgedFiles == 0 ? "No file has been deleted"
                   : "\(Fmt.count(snapshot.purgedFiles)) \(snapshot.purgedFiles == 1 ? "file" : "files") deleted permanently")
            VStack(alignment: .leading, spacing: 3) {
                Text("Quarantine folder").font(.subheadline).foregroundStyle(.secondary)
                Text(quarantine ?? "No library folder is set")
                    .font(.system(size: 12))
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .help(quarantine ?? "")
                Spacer(minLength: 0)
                Button("Show in Finder") {
                    if let quarantine { RemovedView.reveal(quarantine) }
                }
                .controlSize(.small)
                .disabled(quarantine == nil || snapshot.quarantined.isEmpty)
            }
            .padding(12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Theme.subtleFill, in: RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous).strokeBorder(Color.primary.opacity(0.07)))
        }
        .frame(height: 96)
        .padding(.horizontal, Theme.pagePadding)
        .padding(.vertical, 14)
    }

    private func figure(_ label: String, _ value: String, _ caption: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.subheadline).foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 24, weight: .semibold))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            Text(caption)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.subtleFill, in: RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous).strokeBorder(Color.primary.opacity(0.07)))
    }
}

private struct ReportBanner: View {
    var report: ActionReport
    var dismiss: () -> Void

    var body: some View {
        let tint = report.isError ? Theme.critical : (report.problems.isEmpty ? Theme.good : Theme.warning)
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: report.isError ? "xmark.octagon.fill" : (report.problems.isEmpty ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"))
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(tint)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                Text(report.headline).font(.callout.weight(.medium))
                ForEach(Array(report.problems.prefix(4).enumerated()), id: \.offset) { _, problem in
                    Text(problem)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .textSelection(.enabled)
                }
                if report.problems.count > 4 {
                    Text("and \(Fmt.count(report.problems.count - 4)) more").font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            Button(action: dismiss) {
                Image(systemName: "xmark")
            }
            .buttonStyle(.borderless)
            .help("Dismiss")
            .accessibilityLabel("Dismiss")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(tint.opacity(0.25)))
    }
}

// MARK: - Files without a record

/// Files found in the quarantine folder that the ledger does not know about.
private struct OrphanPanel: View {
    var orphans: [QuarantineOrphan]
    var root: String?
    var enabled: Bool
    var putBack: () async -> Void

    var body: some View {
        let movable = orphans.filter { $0.blocked == nil }.count
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "questionmark.folder.fill").foregroundStyle(Theme.warning)
                Text("\(Fmt.count(orphans.count)) \(orphans.count == 1 ? "file" : "files") in the quarantine folder without a record")
                    .font(.headline)
                Spacer(minLength: 8)
                Button("Put \(movable == 1 ? "it" : "them") back") {
                    Task { await putBack() }
                }
                .disabled(!enabled || movable == 0)
            }
            // No free-growing text here: this panel sits outside a scroll view (see Notice).
            Text("The app stopped between moving \(orphans.count == 1 ? "this file" : "these files") and recording it. Putting \(orphans.count == 1 ? "it" : "them") back moves \(orphans.count == 1 ? "it" : "each one") to the folder it came from.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(orphans.enumerated()), id: \.element.id) { index, orphan in
                        if index > 0 { Divider().opacity(0.5) }
                        SheetFileRow(name: orphan.name, folder: RemovedView.folder(orphan.originalFolder, root: root), size: orphan.size,
                                     note: orphan.blocked.map { "Cannot be put back now. \($0)" },
                                     noteSymbol: "exclamationmark.triangle.fill", noteTint: Theme.warning)
                    }
                }
            }
            .frame(height: min(132, CGFloat(orphans.count) * 44))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Theme.warning.opacity(0.06))
    }
}
