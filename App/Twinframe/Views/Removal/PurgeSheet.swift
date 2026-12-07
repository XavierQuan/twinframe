import SwiftUI

/// What the user asked to delete for good.
struct PurgeRequest: Identifiable, Equatable {
    var id = UUID()
    var records: [RemovalRecord]
    /// "Empty quarantine" rather than a selection.
    var emptying: Bool
}

/// "Delete permanently" and "Empty quarantine": the count, the size, and that it cannot be undone.
///
/// A quarantined file is only deleted while the copy that stayed in the library is still on disk,
/// unless the user says otherwise in this sheet.
struct PurgeSheet: View {
    enum Phase: Equatable {
        case planning
        /// `strict` holds back files whose kept copy cannot be found; `loose` does not.
        case confirm(strict: QuarantineService.PurgePlan, loose: QuarantineService.PurgePlan)
        case running
        case finished(LedgerOutcome)
    }

    var request: PurgeRequest

    @Environment(LibraryStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var phase: Phase
    @State private var includeHeldBack = false

    init(request: PurgeRequest, phase: Phase = .planning) {
        self.request = request
        _phase = State(initialValue: phase)
    }

    var body: some View {
        Group {
            switch phase {
            case .planning:
                SheetFrame(symbol: "trash", tint: Theme.critical, title: "Checking the quarantined files", subtitle: "Nothing is deleted yet.") {
                    ProgressView().controlSize(.large).frame(maxWidth: .infinity, maxHeight: .infinity)
                } buttons: {
                    Spacer()
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                }
            case .confirm(let strict, let loose):
                confirm(strict: strict, plan: includeHeldBack ? loose : strict)
            case .running:
                SheetFrame(symbol: "trash", tint: Theme.critical, title: "Deleting files for good", subtitle: "Each file is checked again before it is deleted.") {
                    ProgressView().controlSize(.large).frame(maxWidth: .infinity, maxHeight: .infinity)
                } buttons: {
                    Spacer()
                }
            case .finished(let outcome):
                finished(outcome)
            }
        }
        .interactiveDismissDisabled(phase == .running)
        .task {
            guard phase == .planning else { return }
            let strict = await store.purgePlan(request.records, allowWithoutKeptCopy: false)
            let loose = strict.withoutKeptCopy.isEmpty ? strict : await store.purgePlan(request.records, allowWithoutKeptCopy: true)
            phase = .confirm(strict: strict, loose: loose)
        }
    }

    private func files(_ count: Int) -> String {
        "\(Fmt.count(count)) \(count == 1 ? "file" : "files")"
    }

    /// The folder a file came from, as it reads inside the library.
    private func folder(_ record: RemovalRecord) -> String {
        RemovedView.folder(record.originalFolder, root: store.overview.root)
    }

    private func confirm(strict: QuarantineService.PurgePlan, plan: QuarantineService.PurgePlan) -> some View {
        let count = plan.delete.count
        let title: String
        if count == 0 {
            title = plan.alreadyGone.isEmpty ? "No file can be deleted" : "Nothing is left to delete"
        } else {
            title = request.emptying ? "Empty the quarantine folder?" : "Delete \(files(count)) for good?"
        }
        let subtitle = count == 0 ? nil
            : "\(files(count)), \(Fmt.bytes(plan.deleteBytes)), will be deleted from the quarantine folder. This cannot be undone."
        return SheetFrame(symbol: "trash", tint: Theme.critical, title: title, subtitle: subtitle) {
            SheetList {
                VStack(alignment: .leading, spacing: 8) {
                    if count > 0 {
                        Notice(symbol: "exclamationmark.triangle.fill", tint: Theme.critical,
                               text: "Deleted files cannot be put back. The copies that stayed in the library are not touched.")
                    }
                    if !strict.withoutKeptCopy.isEmpty {
                        let held = strict.withoutKeptCopy.count
                        VStack(alignment: .leading, spacing: 6) {
                            Notice(symbol: "hand.raised.fill", tint: Theme.warning,
                                   text: "\(files(held)) \(held == 1 ? "is" : "are") held back: the copy that stayed in the library cannot be found on disk now, "
                                   + "so the quarantined file may be the only one left.")
                            Toggle("Delete \(held == 1 ? "it" : "these \(Fmt.count(held))") as well", isOn: $includeHeldBack)
                                .toggleStyle(.checkbox)
                                .padding(.leading, 4)
                        }
                    }
                }
                .padding(.top, 14)

                if count > 0 {
                    SheetSectionHeader(title: "Will be deleted for good", detail: "\(files(count))  ·  \(Fmt.bytes(plan.deleteBytes))")
                    SheetRows(items: plan.delete) { record in
                        SheetFileRow(name: record.name, folder: folder(record), size: record.size,
                                     note: record.keptName.map { "Stays in the library: \($0)" }, noteSymbol: "checkmark.circle.fill", noteTint: Theme.good)
                    }
                }
                if !plan.withoutKeptCopy.isEmpty {
                    SheetSectionHeader(title: "Held back", detail: "\(files(plan.withoutKeptCopy.count)) \(plan.withoutKeptCopy.count == 1 ? "stays" : "stay") in quarantine")
                    SheetRows(items: plan.withoutKeptCopy) { item in
                        SheetFileRow(name: item.record.name, folder: folder(item.record), size: item.record.size,
                                     note: item.reason, noteSymbol: "hand.raised.fill", noteTint: Theme.warning)
                    }
                }
                if !plan.alreadyGone.isEmpty {
                    SheetSectionHeader(title: "No longer in the quarantine folder", detail: "\(files(plan.alreadyGone.count)); only the record is updated")
                    SheetRows(items: plan.alreadyGone) { record in
                        SheetFileRow(name: record.name, folder: folder(record), size: record.size)
                    }
                }
                if !plan.skipped.isEmpty {
                    SheetSectionHeader(title: "Not deleted", detail: files(plan.skipped.count))
                    SheetRows(items: plan.skipped) { item in
                        SheetFileRow(name: item.record.name, folder: folder(item.record), size: nil,
                                     note: item.reason, noteSymbol: "minus.circle.fill", noteTint: Theme.neutral)
                    }
                }
            }
        } buttons: {
            Spacer()
            Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            if count > 0 {
                Button("Delete \(files(count)) for good") { run(plan) }
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.critical)
                    .disabled(!store.canDecide)
            } else if !plan.alreadyGone.isEmpty {
                Button("Update \(plan.alreadyGone.count == 1 ? "the record" : "\(Fmt.count(plan.alreadyGone.count)) records")") { run(plan) }
                    .disabled(!store.canDecide)
            }
        }
    }

    private func run(_ plan: QuarantineService.PurgePlan) {
        let records = plan.delete + plan.alreadyGone
        let allow = includeHeldBack
        phase = .running
        Task {
            phase = .finished(await store.purge(records, allowWithoutKeptCopy: allow))
        }
    }

    private func finished(_ outcome: LedgerOutcome) -> some View {
        let complete = outcome.failure == nil && outcome.notAttempted.isEmpty
        let done = outcome.done.count
        let title = complete ? (done == 0 ? "No file was deleted" : "\(files(done)) deleted for good")
            : "Stopped after \(Fmt.count(done)) of \(Fmt.count(done + outcome.skipped.count + outcome.notAttempted.count + 1)) files"
        return SheetFrame(symbol: complete ? "checkmark.circle.fill" : "exclamationmark.triangle.fill", tint: complete ? Theme.good : Theme.critical,
                          title: title, subtitle: done > 0 ? "\(Fmt.bytes(outcome.doneBytes)) freed." : nil) {
            SheetList {
                if let failure = outcome.failure {
                    Notice(symbol: "xmark.octagon.fill", tint: Theme.critical, text: "The run stopped at an error. \(failure)")
                        .padding(.top, 14)
                }
                if !outcome.notAttempted.isEmpty {
                    SheetSectionHeader(title: "Not attempted", detail: "\(files(outcome.notAttempted.count)), still in quarantine")
                    SheetRows(items: outcome.notAttempted) { record in
                        SheetFileRow(name: record.name, folder: folder(record), size: record.size)
                    }
                }
                if !outcome.skipped.isEmpty {
                    SheetSectionHeader(title: "Not deleted", detail: "\(files(outcome.skipped.count)), still in quarantine")
                    SheetRows(items: outcome.skipped) { item in
                        SheetFileRow(name: item.record.name, folder: folder(item.record), size: nil,
                                     note: item.reason, noteSymbol: "minus.circle.fill", noteTint: Theme.neutral)
                    }
                }
                if done > 0 {
                    SheetSectionHeader(title: "Deleted", detail: "\(files(done))  ·  \(Fmt.bytes(outcome.doneBytes))")
                    SheetRows(items: outcome.done) { record in
                        SheetFileRow(name: record.name, folder: folder(record), size: record.size)
                    }
                }
            }
        } buttons: {
            Spacer()
            Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
        }
    }
}
