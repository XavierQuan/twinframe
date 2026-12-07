import AppKit
import SwiftUI

// Scan control on the Overview screen: what the engine is doing, Start and Stop, and whether the
// engine is in working order.

// MARK: - Engine health

/// Shown when the engine is missing or its self-check fails; names what failed.
struct EngineHealthBanner: View {
    @Environment(EngineController.self) private var engine
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        if engine.canRun, let content = content {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Theme.warning)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 3) {
                    // Line limits, not free-growing text: the banner is also shown outside a scroll view (see Notice).
                    Text(content.title)
                        .font(.callout.weight(.semibold))
                        .lineLimit(2)
                    ForEach(Array(content.lines.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                }
                Spacer(minLength: 12)
                Button("Settings…") { openSettings() }
                Button("Check again") {
                    Task { await engine.checkHealth() }
                }
                .disabled(engine.busy != nil)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(Theme.warning.opacity(0.12), in: RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous).strokeBorder(Theme.warning.opacity(0.3)))
        }
    }

    private var content: (title: String, lines: [String])? {
        EngineHealthBanner.describe(engine.health)
    }

    /// The banner's words for a state of health; nil when there is nothing to report.
    static func describe(_ health: EngineController.Health) -> (title: String, lines: [String])? {
        switch health {
        case .unknown, .checking:
            return nil
        case .missing(let path):
            return ("The engine is not installed, so scans cannot be started or stopped from here.",
                    ["Nothing that can be run is at \(path).", "Install the engine, or give its location in Settings."])
        case .failed(let message):
            return ("The engine could not be checked.", [message])
        case .checked(let reply, _):
            guard !reply.ok else { return nil }
            let failed = reply.failed
            if failed.isEmpty { return ("The engine reports a problem, without saying which check failed.", []) }
            return (failed.count == 1 ? "The engine reports a problem with \(failed[0].name)." : "The engine reports \(failed.count) problems.",
                    failed.map { failed.count == 1 ? $0.detail : "\($0.name): \($0.detail)" })
        }
    }
}

// MARK: - Scan state and control

struct ScanControlBanner: View {
    var lastRefresh: Date?

    @Environment(LibraryStore.self) private var store
    @Environment(EngineController.self) private var engine
    @Environment(AppModel.self) private var model

    var body: some View {
        let activity = store.engine
        let stopping = activity.state == .stopping || (engine.stopRequested && activity.isActive)
        HStack(alignment: .center, spacing: 12) {
            ZStack {
                Circle().fill(tint(activity).opacity(0.16)).frame(width: 34, height: 34)
                Image(systemName: symbol(activity, stopping: stopping))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(tint(activity))
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title(activity, stopping: stopping)).font(.title3.weight(.semibold))
                Text(headline(activity, stopping: stopping))
                    .font(.callout)
                    .foregroundStyle(activity.lastRunFailed && !activity.isActive ? Theme.critical : Color.primary.opacity(0.85))
                    .monospacedDigit()
                    .lineLimit(1)
                    .truncationMode(.tail)
                Text(details(activity).joined(separator: "  ·  "))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                if let refusal = engine.stopRefusal {
                    Text("Stop did nothing: \(refusal)")
                        .font(.caption)
                        .foregroundStyle(Theme.critical)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 12)
            VStack(alignment: .trailing, spacing: 2) {
                if let lastRefresh {
                    Text("Updated \(Fmt.clockSeconds(lastRefresh))")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                Text(engineLine)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            button(activity, stopping: stopping)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(Theme.subtleFill, in: RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous).strokeBorder(Color.primary.opacity(0.07)))
    }

    @ViewBuilder
    private func button(_ activity: EngineActivity, stopping: Bool) -> some View {
        if stopping {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Stopping…").font(.callout)
            }
            .padding(.horizontal, 6)
            .help("Each step finishes the file it is working on, then the scan ends.")
        } else if activity.isActive {
            Button {
                Task { await engine.stop() }
            } label: {
                Label("Stop", systemImage: "stop.fill")
            }
            .controlSize(.large)
            .disabled(!engine.canRun || engine.busy != nil || engineMissing)
            .help(unavailableReason ?? "Each step finishes the file it is working on, then the scan ends. Starting again resumes where it stopped.")
        } else {
            Button {
                engine.startRefusal = nil
                model.showStartScan = true
            } label: {
                Label("Start scan…", systemImage: "play.fill")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(!engine.canRun || engine.busy != nil || engineMissing)
            .help(unavailableReason ?? "Choose the plan and start the engine")
        }
    }

    private var engineMissing: Bool {
        if case .missing = engine.health { return true }
        return false
    }

    private var unavailableReason: String? {
        if let reason = engine.availability.reason { return reason }
        if case .missing(let path) = engine.health { return "The engine is not at \(path)." }
        return nil
    }

    private var engineLine: String {
        if let reason = engine.availability.reason { return reason }
        switch engine.health {
        case .checking: return "Checking the engine"
        case .checked(let reply, _): return reply.ok ? "Engine \(reply.version ?? "") ready" : "Engine needs attention"
        case .missing: return "Engine not installed"
        case .failed: return "Engine could not be checked"
        case .unknown: return "Refreshes every 3 seconds"
        }
    }

    private func tint(_ activity: EngineActivity) -> Color {
        if activity.isActive { return Theme.good }
        return activity.lastRunFailed ? Theme.critical : Theme.neutral
    }

    private func symbol(_ activity: EngineActivity, stopping: Bool) -> String {
        if stopping { return "stop.fill" }
        if activity.isActive { return "arrow.triangle.2.circlepath" }
        if activity.lastRunFailed { return "exclamationmark.triangle.fill" }
        return store.overview.scanStartedAt == nil && activity.startedAt == nil && activity.stoppedAt == nil ? "moon.zzz.fill" : "stop.fill"
    }

    private func title(_ activity: EngineActivity, stopping: Bool) -> String {
        if stopping { return "Stopping" }
        if activity.isActive { return "Scan running" }
        let never = store.overview.scanStartedAt == nil && activity.stoppedAt == nil
        return never ? "No scan has run yet" : "No scan is running"
    }

    /// The line under the title: what the engine is doing now, or how its last run ended.
    private func headline(_ activity: EngineActivity, stopping: Bool) -> String {
        if activity.isActive {
            if !stopping, let steps = activity.runningSteps, let step = steps.current, let position = steps.position {
                return "\(position)  ·  \(step.note.isEmpty ? step.title : "\(step.title): \(step.note)")"
            }
            if let text = activity.phaseText { return text }
            if stopping { return "Finishing the files in progress" }
            return activity.external ? "Reading files" : "Working"
        }
        guard let message = activity.message else {
            if let stopped = store.overview.scanStoppedAt { return "The last scan stopped \(Fmt.dayAndTime(stopped))" }
            return store.overview.root == nil ? "Choose the library folder and start a scan" : "Start a scan to look for duplicates"
        }
        let when = activity.stoppedAt.map { ", \(Fmt.dayAndTime($0))" } ?? ""
        switch message {
        case "finished": return "The last run finished\(when)"
        case "stopped on request": return "The last run was stopped on request\(when)"
        case "reached the stop time": return "The last run reached its stop time\(when)"
        default: return "The last run ended with an error\(when): \(message.replacingOccurrences(of: "error: ", with: ""))"
        }
    }

    private func details(_ activity: EngineActivity) -> [String] {
        var parts: [String] = []
        if activity.isActive {
            if let left = activity.runningSteps?.timeLeftText(now: lastRefresh ?? Date()) { parts.append(left) }
            if let started = activity.startedAt { parts.append("Started \(Fmt.dayAndTime(started))") }
            if let plan = activity.plan.flatMap(ScanPlan.init(rawValue:)) { parts.append("\(plan.title) plan") }
            if let workers = activity.workers { parts.append(workers == 1 ? "1 worker" : "\(workers) workers") }
            if store.overview.isConfirmPass && activity.external {
                parts.append("Full read of files that matched on samples or share a title code")
            } else if let limit = activity.maxSize, limit > 0 {
                parts.append("Files up to \(Fmt.bytes(limit)) read in full")
            }
            if let until = activity.until { parts.append("Stops by \(Fmt.dayAndTime(until))") }
            if activity.external { parts.append("Started outside the app") }
        } else {
            if let root = store.overview.root { parts.append(root) }
            if let started = store.overview.scanStartedAt, activity.message == nil { parts.append("Started \(Fmt.dayAndTime(started))") }
        }
        if parts.isEmpty { parts.append("The engine has not recorded a scan in this database") }
        return parts
    }
}

// MARK: - Start sheet

struct StartScanSheet: View {
    @Environment(LibraryStore.self) private var store
    @Environment(EngineController.self) private var engine
    @Environment(\.dismiss) private var dismiss

    @State private var plan = ScanPlan.quick
    @State private var limitGB = 1.0
    @State private var workers = 3
    @State private var stopAtTime = false
    @State private var stopAt = StartScanSheet.defaultStopTime
    @State private var chosenRoot: String?

    static var defaultStopTime: Date {
        Calendar.current.date(bySettingHour: 7, minute: 0, second: 0, of: Date()) ?? Date()
    }

    private var options: StartOptions {
        var options = StartOptions(root: store.overview.root == nil ? chosenRoot : nil, plan: plan,
                                   maxSizeMB: Int((limitGB * 1000).rounded()), workers: workers)
        if stopAtTime {
            let parts = Calendar.current.dateComponents([.hour, .minute], from: stopAt)
            options.until = (parts.hour ?? 7, parts.minute ?? 0)
        }
        return options
    }

    var body: some View {
        let root = store.overview.root ?? chosenRoot
        SheetFrame(symbol: "play.fill", title: "Start a scan",
                   subtitle: "The scan runs in the background and goes on when this app is closed. It only reads the video files.",
                   width: 620, height: 540) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let refusal = engine.startRefusal {
                        Notice(symbol: "xmark.octagon.fill", tint: Theme.critical, text: "The scan was not started. \(refusal)")
                    }
                    field("Library folder") {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 8) {
                                Text(root ?? "Not chosen yet")
                                    .foregroundStyle(root == nil ? .secondary : .primary)
                                    .lineLimit(2)
                                    .truncationMode(.middle)
                                    .textSelection(.enabled)
                                if store.overview.root == nil {
                                    Button("Choose…") { chooseFolder() }
                                }
                            }
                            Text(store.overview.root == nil ? "The folder that holds the videos. It is recorded in the database with the first scan."
                                 : "Recorded in the database. Every scan of this database reads this folder.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    field("Plan") {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(ScanPlan.allCases) { choice in
                                Button {
                                    plan = choice
                                } label: {
                                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                                        Image(systemName: plan == choice ? "largecircle.fill.circle" : "circle")
                                            .foregroundStyle(plan == choice ? Color.accentColor : Color.secondary)
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(choice.title).font(.body.weight(.medium))
                                            Text(choice.explanation)
                                                .font(.callout)
                                                .foregroundStyle(.secondary)
                                                .fixedSize(horizontal: false, vertical: true)
                                                .multilineTextAlignment(.leading)
                                        }
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(plan == choice ? .isSelected : [])
                            }
                        }
                    }
                    field("Size limit") {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text("Read in full files up to")
                                TextField("Size", value: $limitGB, format: .number.precision(.fractionLength(0...1)))
                                    .frame(width: 56)
                                    .multilineTextAlignment(.trailing)
                                Text("GB")
                                Stepper("Size limit", value: $limitGB, in: 0.1...500, step: 0.5).labelsHidden()
                            }
                            Text(plan == .quick ? "Larger files are sampled at three points, and read in full only when a sample matches."
                                 : "Larger files are sampled first and read in full at the end, largest last.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    field("Workers") {
                        VStack(alignment: .leading, spacing: 4) {
                            Picker("Workers", selection: $workers) {
                                ForEach(1...4, id: \.self) { Text("\($0)").tag($0) }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .fixedSize()
                            Text(workers == 1 ? "One file is read at a time." : "\(workers) files are read at the same time.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    field("Stop time") {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 8) {
                                Toggle("Stop at", isOn: $stopAtTime)
                                DatePicker("Stop at", selection: $stopAt, displayedComponents: .hourAndMinute)
                                    .labelsHidden()
                                    .disabled(!stopAtTime)
                                    .fixedSize()
                            }
                            Text(stopAtTime ? "The scan ends the next time the clock shows this time. Starting again later resumes where it stopped."
                                 : "Without a stop time the scan runs until it is finished or you stop it.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .padding(20)
            }
        } buttons: {
            if engine.busy == "start" {
                ProgressView().controlSize(.small)
                Text("Starting").font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            Button("Start scan") {
                Task {
                    if await engine.start(options) { dismiss() }
                }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(root == nil || engine.busy != nil || !engine.canRun || limitGB <= 0)
        }
    }

    private func field<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text(label)
                .font(.body.weight(.medium))
                .frame(width: 104, alignment: .trailing)
            content()
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose the folder that holds the videos"
        if panel.runModal() == .OK, let url = panel.url { chosenRoot = url.path }
    }
}
