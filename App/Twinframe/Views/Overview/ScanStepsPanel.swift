import SwiftUI

/// The scan as the list of its steps: which step it is at, how far that step is, and the time still
/// needed, for the step and for the whole scan. After a scan it shows what each step did and how long
/// it took. The engine publishes the list (`meta.engine_progress`); nothing here is worked out twice.
struct ScanStepsPanel: View {
    var steps: ScanSteps
    /// The engine is working through this plan now. Otherwise it is the plan of the last run.
    var running: Bool
    var now: Date

    var body: some View {
        Panel(running ? "Scan steps" : "Last scan", subtitle: subtitle) {
            if running {
                accessory
            }
        } content: {
            VStack(alignment: .leading, spacing: 10) {
                if running, let fraction = steps.fraction(now: now) {
                    MeterBar(fraction: fraction, tint: .accentColor, height: 6)
                        .help("Time gone by against the time the scan is expected to take in all")
                }
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 9) {
                    ForEach(steps.steps) { step in
                        row(step)
                    }
                }
            }
        }
    }

    // MARK: Header

    private var subtitle: String? {
        if running { return steps.position }
        return ScanStepsPanel.outcome(steps)
    }

    /// How the last run ended, in a line: "finished on 10 Nov at 20:41 after 3 h 7 min".
    static func outcome(_ steps: ScanSteps) -> String? {
        guard let ended = steps.endedAt else { return "ended without saying how" }
        let took = steps.startedAt.map { " after \(Fmt.interval(ended.timeIntervalSince($0)))" } ?? ""
        let when = "\(Fmt.dayAndTime(ended))\(took)"
        switch steps.message {
        case "finished": return "finished \(when)"
        case "stopped on request": return "stopped on request \(when)"
        case "reached the stop time": return "reached its stop time \(when)"
        default: return "ended with an error \(when)"
        }
    }

    @ViewBuilder
    private var accessory: some View {
        if let text = steps.timeLeftText(now: now) {
            HStack(spacing: 6) {
                Text(text)
                    .font(.callout.weight(.semibold))
                    .monospacedDigit()
                if !steps.open {
                    Text("·  done around \(Fmt.dayAndTime(now.addingTimeInterval(steps.left(now: now))))")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            .lineLimit(1)
            .help(steps.open ? "A later step has no estimate yet: how long it takes is known once the steps before it are done."
                  : "Worked out from how fast this scan is going and how long the steps took in earlier scans")
        } else {
            Text("The time left is not known yet")
                .font(.callout)
                .foregroundStyle(.secondary)
                .help("This is the first time the engine does these steps on this library: it has nothing to estimate from yet.")
        }
    }

    // MARK: Rows

    /// A step that was running when the pipeline went away without ending its plan was cut short.
    private func state(of step: ScanSteps.Step) -> ScanSteps.Step.State {
        !running && step.state == .running ? .stopped : step.state
    }

    private func row(_ step: ScanSteps.Step) -> some View {
        let state = self.state(of: step)
        let active = state == .running
        let quiet = state == .pending || state == .skipped
        return GridRow(alignment: .firstTextBaseline) {
            Image(systemName: ScanStepsPanel.symbol(state))
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(ScanStepsPanel.tint(state))
                .frame(width: 16)
                .accessibilityLabel(ScanStepsPanel.word(state))
            Text("\(step.id + 1)")
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .gridColumnAlignment(.trailing)
            VStack(alignment: .leading, spacing: 1) {
                Text(step.title)
                    .fontWeight(active ? .semibold : .regular)
                    .foregroundStyle(quiet ? Color.secondary : Color.primary)
                    .lineLimit(1)
                if !step.note.isEmpty {
                    Text(step.note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            // The title takes the room that is left, so that the bar and the time sit at the panel's right edge.
            .frame(maxWidth: .infinity, alignment: .leading)
            Group {
                if active, let fraction = step.fraction(now: now) {
                    HStack(spacing: 8) {
                        MeterBar(fraction: fraction, tint: .accentColor, height: 6)
                            .frame(width: 150)
                        Text(Fmt.percent(fraction))
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(width: 36, alignment: .trailing)
                    }
                } else {
                    Color.clear.frame(width: 194, height: 1)
                }
            }
            .gridColumnAlignment(.trailing)
            Text(time(step, state))
                .monospacedDigit()
                .foregroundStyle(active ? Color.primary : Color.secondary)
                .lineLimit(1)
                .gridColumnAlignment(.trailing)
                .help(timeHelp(step, state))
        }
        .font(.callout)
    }

    /// The last column: how long the step took, or how long it still needs.
    private func time(_ step: ScanSteps.Step, _ state: ScanSteps.Step.State) -> String {
        switch state {
        case .done:
            return step.duration.map { "took \(Fmt.interval($0))" } ?? "done"
        case .stopped:
            return step.duration.map { "stopped after \(Fmt.interval($0))" } ?? "stopped"
        case .skipped:
            return "not needed"
        case .running:
            guard let left = step.left else { return "time not known yet" }
            let seconds = max(0, left - max(0, now.timeIntervalSince(steps.updatedAt ?? now)))
            return seconds < 45 ? "less than a minute left" : "about \(Fmt.interval(seconds)) left"
        case .pending:
            guard running else { return "not started" }
            guard let left = step.left else { return "not known yet" }
            return left < 45 ? "under a minute" : "about \(Fmt.interval(left))"
        }
    }

    private func timeHelp(_ step: ScanSteps.Step, _ state: ScanSteps.Step.State) -> String {
        switch state {
        case .done, .stopped:
            guard let started = step.startedAt, let ended = step.endedAt else { return "" }
            return "From \(Fmt.clockSeconds(started)) to \(Fmt.clockSeconds(ended))"
        case .skipped:
            return "There was nothing for this step to do."
        case .running:
            return step.left == nil ? "The engine has nothing to estimate this step from yet." : "The time this step still needs"
        case .pending:
            return step.left == nil ? "How long this step takes is known once the steps before it are done." : "The time this step is expected to take"
        }
    }

    static func symbol(_ state: ScanSteps.Step.State) -> String {
        switch state {
        case .done: return "checkmark.circle.fill"
        case .running: return "play.circle.fill"
        case .pending: return "circle"
        case .skipped: return "minus.circle"
        case .stopped: return "stop.circle.fill"
        }
    }

    static func tint(_ state: ScanSteps.Step.State) -> Color {
        switch state {
        case .done: return Theme.good
        case .running: return .accentColor
        case .pending, .skipped: return Theme.neutral.opacity(0.6)
        case .stopped: return Theme.warning
        }
    }

    static func word(_ state: ScanSteps.Step.State) -> String {
        switch state {
        case .done: return "Done"
        case .running: return "Running"
        case .pending: return "Waiting"
        case .skipped: return "Not needed"
        case .stopped: return "Stopped"
        }
    }
}
