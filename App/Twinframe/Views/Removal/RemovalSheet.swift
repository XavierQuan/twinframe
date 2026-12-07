import SwiftUI

/// "Remove marked files": what would happen, the user's go-ahead, the run, and its result.
///
/// Nothing is moved before the user has seen the list and pressed the button. The list is made by
/// looking at the disk; every file is checked once more at the moment it is moved.
struct RemovalSheet: View {
    enum Phase: Equatable {
        case planning
        /// `strict` holds back files of which only an incomplete copy would stay; `loose` moves them too.
        case confirm(strict: RemovalPlan, loose: RemovalPlan)
        case running(RemovalProgress?)
        case finished(RemovalOutcome)
        case unavailable(String)
    }

    @Environment(LibraryStore.self) private var store
    @Environment(AppModel.self) private var model
    @Environment(EngineController.self) private var engine
    @Environment(\.dismiss) private var dismiss
    @State private var phase: Phase
    @State private var stop = StopFlag()
    @State private var stopRequested = false
    @State private var includeHeldBack = false

    init(phase: Phase = .planning) {
        _phase = State(initialValue: phase)
    }

    var body: some View {
        Group {
            switch phase {
            case .planning:
                SheetFrame(symbol: "archivebox", title: "Checking the marked files", subtitle: "Looking at every file on disk. Nothing is moved yet.") {
                    ProgressView().controlSize(.large).frame(maxWidth: .infinity, maxHeight: .infinity)
                } buttons: {
                    Spacer()
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                }
            case .unavailable(let message):
                SheetFrame(symbol: "exclamationmark.triangle.fill", tint: Theme.critical, title: "The marked files could not be checked") {
                    Notice(symbol: "exclamationmark.triangle.fill", tint: Theme.critical, text: message).padding(20)
                } buttons: {
                    Spacer()
                    Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                }
            case .confirm(let strict, let loose):
                confirm(strict: strict, plan: includeHeldBack ? loose : strict)
            case .running(let progress):
                running(progress)
            case .finished(let outcome):
                finished(outcome)
            }
        }
        .interactiveDismissDisabled(isRunning)
        .task {
            guard phase == .planning else { return }
            switch await store.planRemoval() {
            case .failure(let problem):
                phase = .unavailable(problem.message)
            case .success(let strict):
                var loose = strict
                if !strict.heldBack.isEmpty, case .success(let plan) = await store.planRemoval(allowPartialCopies: true) { loose = plan }
                phase = .confirm(strict: strict, loose: loose)
            }
        }
    }

    private var isRunning: Bool {
        if case .running = phase { return true }
        return false
    }

    // MARK: Confirm

    private func confirm(strict: RemovalPlan, plan: RemovalPlan) -> some View {
        let count = plan.moves.count
        let held = strict.heldBack.count
        let title = count == 0 ? "No file can be moved"
            : "Move \(Fmt.count(count)) \(count == 1 ? "file" : "files") to the quarantine folder?"
        let subtitle = count == 0 ? "None of the marked files passes the checks. The reasons are below."
            : "\(Fmt.bytes(plan.bytes)) in all. Nothing is deleted: the files can be put back from the Removed screen."
        return SheetFrame(symbol: "archivebox", title: title, subtitle: subtitle) {
            SheetList {
                VStack(alignment: .leading, spacing: 8) {
                    if let blocker = plan.blocker {
                        Notice(symbol: "xmark.octagon.fill", tint: Theme.critical, text: blocker.message)
                    }
                    if let quarantine = plan.quarantineRoot, count > 0 {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text("They go to").foregroundStyle(.secondary)
                            Text(quarantine)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                                .help(quarantine)
                        }
                        .font(.callout)
                        Text("Each file keeps its folder below that one. It is a move on the same volume, never a copy.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if held > 0 {
                        VStack(alignment: .leading, spacing: 6) {
                            Notice(symbol: "hand.raised.fill", tint: Theme.warning,
                                   text: "\(held == 1 ? "1 file is" : "\(Fmt.count(held)) files are") held back: what would stay in the library is clearly shorter, or only overlaps. "
                                   + "Part of \(held == 1 ? "that file" : "those files") would then exist in the quarantine folder only.")
                            Toggle("Move \(held == 1 ? "it" : "these \(Fmt.count(held))") as well", isOn: $includeHeldBack)
                                .toggleStyle(.checkbox)
                                .padding(.leading, 4)
                        }
                    }
                }
                .padding(.top, 14)

                if count > 0 {
                    SheetSectionHeader(title: "Will be moved", detail: "\(Fmt.count(count)) \(count == 1 ? "file" : "files")  ·  \(Fmt.bytes(plan.bytes))")
                    SheetRows(items: plan.moves) { move in
                        SheetFileRow(name: move.file.name, folder: move.file.folder, size: move.file.size,
                                     note: move.keptCovers ? "Stays: \(move.kept.name) in \(move.kept.folder)"
                                        : "Stays: \(move.kept.name), which does not hold all of this file",
                                     noteSymbol: move.keptCovers ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                                     noteTint: move.keptCovers ? Theme.good : Theme.warning)
                    }
                }
                if !plan.refusals.isEmpty {
                    let n = plan.refusals.count
                    SheetSectionHeader(title: "Will not be moved", detail: "\(Fmt.count(n)) \(n == 1 ? "file" : "files")")
                    SheetRows(items: plan.refusals) { refusal in
                        SheetFileRow(name: refusal.file.name, folder: refusal.file.folder, size: nil,
                                     note: refusal.reason.message, noteSymbol: "minus.circle.fill", noteTint: Theme.neutral)
                    }
                }
                if count == 0 && plan.refusals.isEmpty {
                    EmptyState(symbol: "checkmark.circle", title: "No file is marked for removal",
                               message: "Mark files with Remove in a group on the Duplicates screen first.", compact: true)
                        .padding(.top, 30)
                }
            }
        } buttons: {
            if !plan.refusals.isEmpty && count > 0 {
                Text("\(Fmt.count(plan.refusals.count)) marked \(plan.refusals.count == 1 ? "file stays" : "files stay") where \(plan.refusals.count == 1 ? "it is" : "they are").")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            Button("Move \(Fmt.count(count)) \(count == 1 ? "file" : "files") to quarantine") { start(plan, allowPartialCopies: includeHeldBack) }
                .buttonStyle(.borderedProminent)
                .disabled(count == 0 || plan.blocker != nil || !store.canDecide)
                .help(store.readOnly ? "The database is open read-only." : "Moves the files listed under Will be moved")
        }
    }

    private func start(_ plan: RemovalPlan, allowPartialCopies: Bool) {
        let files = plan.moves.map(\.file)
        let stop = StopFlag()
        self.stop = stop
        stopRequested = false
        phase = .running(nil)
        Task {
            let outcome = await store.remove(files, allowPartialCopies: allowPartialCopies, progress: { step in
                if case .running = phase { phase = .running(step) }
            }, stop: stop)
            phase = .finished(outcome)
            if !outcome.moved.isEmpty { await engine.runLightMatcher() }
        }
    }

    // MARK: Running

    private func running(_ progress: RemovalProgress?) -> some View {
        SheetFrame(symbol: "archivebox", title: "Moving files to the quarantine folder",
                   subtitle: "Each file is checked again, moved, and recorded before the next one.") {
            VStack(alignment: .leading, spacing: 10) {
                Spacer()
                if let progress {
                    ProgressView(value: Double(progress.index), total: Double(max(1, progress.total)))
                    Text("File \(Fmt.count(progress.index + 1)) of \(Fmt.count(progress.total))")
                        .font(.callout)
                        .monospacedDigit()
                    Text(progress.name)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else {
                    ProgressView().controlSize(.small)
                    Text("Starting").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 40)
            .frame(maxWidth: .infinity, alignment: .leading)
        } buttons: {
            if stopRequested {
                Text("Stopping after this file").font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Stop after this file") {
                stop.request()
                stopRequested = true
            }
            .disabled(stopRequested)
        }
    }

    // MARK: Finished

    private func finished(_ outcome: RemovalOutcome) -> some View {
        let moved = outcome.moved.count
        let total = moved + outcome.refused.count + outcome.notAttempted.count + (outcome.failure?.file == nil ? 0 : 1)
        let complete = outcome.failure == nil && outcome.notAttempted.isEmpty
        let title: String
        if complete {
            title = moved == 0 ? "No file was moved" : "\(Fmt.count(moved)) \(moved == 1 ? "file" : "files") moved to the quarantine folder"
        } else {
            title = "Stopped after \(Fmt.count(moved)) of \(Fmt.count(total)) files"
        }
        let subtitle = moved > 0 ? "\(Fmt.bytes(outcome.movedBytes)) left the library. The files wait in the quarantine folder until you delete them for good or put them back. "
            + "Groups with only one file left have gone from the Duplicates list."
            : "The library is as it was."
        return SheetFrame(symbol: complete ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                          tint: complete ? Theme.good : Theme.critical, title: title, subtitle: subtitle) {
            SheetList {
                VStack(alignment: .leading, spacing: 8) {
                    if let failure = outcome.failure {
                        Notice(symbol: "xmark.octagon.fill", tint: Theme.critical,
                               text: "The run stopped at an error" + (failure.file.map { " on \($0.name)" } ?? "") + ". \(failure.message)")
                    } else if outcome.stoppedByUser {
                        Notice(symbol: "stop.circle.fill", tint: Theme.neutral, text: "You stopped the run. The files below under Not attempted are still in the library.")
                    }
                }
                .padding(.top, outcome.failure != nil || outcome.stoppedByUser ? 14 : 0)

                if let failed = outcome.failure?.file {
                    SheetSectionHeader(title: "Failed", detail: "1 file")
                    SheetFileRow(name: failed.name, folder: failed.folder, size: nil, note: outcome.failure?.message,
                                 noteSymbol: "xmark.octagon.fill", noteTint: Theme.critical)
                }
                if !outcome.notAttempted.isEmpty {
                    let n = outcome.notAttempted.count
                    SheetSectionHeader(title: "Not attempted", detail: "\(Fmt.count(n)) \(n == 1 ? "file" : "files"), still in the library and still marked")
                    SheetRows(items: outcome.notAttempted) { file in
                        SheetFileRow(name: file.name, folder: file.folder, size: file.size)
                    }
                }
                if !outcome.refused.isEmpty {
                    let n = outcome.refused.count
                    SheetSectionHeader(title: "Not moved", detail: "\(Fmt.count(n)) \(n == 1 ? "file" : "files") did not pass the check at the moment of removal")
                    SheetRows(items: outcome.refused) { refusal in
                        SheetFileRow(name: refusal.file.name, folder: refusal.file.folder, size: nil,
                                     note: refusal.reason.message, noteSymbol: "minus.circle.fill", noteTint: Theme.neutral)
                    }
                }
                if moved > 0 {
                    SheetSectionHeader(title: "Moved", detail: "\(Fmt.count(moved)) \(moved == 1 ? "file" : "files")  ·  \(Fmt.bytes(outcome.movedBytes))")
                    SheetRows(items: outcome.moved) { item in
                        SheetFileRow(name: item.file.name, folder: item.file.folder, size: item.file.size,
                                     note: "Stays: \(item.kept.name) in \(item.kept.folder)", noteSymbol: "checkmark.circle.fill", noteTint: Theme.good)
                    }
                }
            }
        } buttons: {
            Spacer()
            if moved > 0 {
                Button("Show removed files") {
                    model.screen = .removed
                    dismiss()
                }
            }
            Button("Done") { dismiss() }
                .keyboardShortcut(.defaultAction)
        }
    }
}
