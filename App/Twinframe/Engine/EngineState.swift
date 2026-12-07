import Darwin
import Foundation

// What the engine is doing, read from the `meta` table. See docs/ENGINE_CONTROL.md.

/// The engine's state as the app shows it.
struct EngineActivity: Equatable {
    enum State: Equatable {
        case idle
        case running
        case stopping
    }

    /// A heartbeat older than this means the pipeline is gone, whatever `engine_state` says.
    static let staleAfter = 90.0

    var state: State = .idle
    /// A scan started outside the app (the older shell scripts): only the `scan_*` keys describe it.
    var external = false
    var phase: String?
    var phaseText: String?
    var plan: String?
    var workers: Int?
    var maxSize: Int64?
    var until: Date?
    var startedAt: Date?
    var stoppedAt: Date?
    /// Why the pipeline last stopped: finished, stopped on request, reached the stop time, or an error.
    var message: String?
    /// The pipeline's plan as steps, of the running scan or of the last one. Nil for an engine that does not publish it.
    var steps: ScanSteps?

    var isActive: Bool { state != .idle }

    /// The plan the pipeline is working through now: nil when it is idle, when the engine publishes no plan, or
    /// in the moment after a start when the plan in the database is still the one of the run before.
    var runningSteps: ScanSteps? {
        guard isActive, !external, let steps, steps.endedAt == nil else { return nil }
        if let mine = startedAt, let theirs = steps.startedAt, abs(mine.timeIntervalSince(theirs)) > 5 { return nil }
        return steps
    }
    var lastRunFailed: Bool { message?.hasPrefix("error") ?? false }

    /// - Parameters:
    ///   - processAlive: whether a process id belongs to a live process.
    ///   - stopRequested: the STOP file is in the data directory.
    static func from(meta: [String: String], now: Date, processAlive: (Int32) -> Bool = EngineActivity.processAlive,
                     stopRequested: Bool = false) -> EngineActivity {
        func number(_ key: String) -> Double? {
            guard let text = meta[key], let value = Double(text), value.isFinite else { return nil }
            return value
        }
        func date(_ key: String) -> Date? {
            number(key).flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
        }
        func text(_ key: String) -> String? {
            guard let value = meta[key], !value.isEmpty else { return nil }
            return value
        }
        var activity = EngineActivity()
        activity.message = text("engine_message")
        activity.stoppedAt = date("engine_stopped_at")
        activity.steps = ScanSteps.parse(meta["engine_progress"])

        // The pipeline: its state, and a heartbeat under 90 seconds old.
        let engineState = text("engine_state") ?? "idle"
        let heartbeatAge = now.timeIntervalSince1970 - (number("engine_heartbeat") ?? 0)
        if engineState != "idle", heartbeatAge < staleAfter {
            activity.state = engineState == "stopping" ? .stopping : .running
            activity.phase = text("engine_phase")
            activity.phaseText = text("engine_phase_text")
            activity.plan = text("engine_plan")
            activity.workers = number("engine_workers").map { Int($0) }
            activity.maxSize = number("engine_max_size").map { Int64($0) }
            activity.until = date("engine_until")
            activity.startedAt = date("engine_started_at")
            return activity
        }
        // A scan started outside the app writes only the scan_* keys. When it recorded its process
        // id, a process that is gone means the scan is over, whatever the key still says.
        if meta["scan_state"] == "running" {
            let alive = number("scan_pid").map { processAlive(Int32($0)) } ?? true
            if alive {
                activity.state = stopRequested ? .stopping : .running
                activity.external = true
                activity.workers = number("scan_workers").map { Int($0) }
                activity.maxSize = number("scan_max_size").map { Int64($0) }
                activity.until = date("scan_deadline")
                activity.startedAt = date("scan_started_at")
            }
        }
        return activity
    }

    static func processAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        if kill(pid, 0) == 0 { return true }
        // No permission to signal it still means it exists.
        return errno == EPERM
    }
}

/// The pipeline's plan as it publishes it in `meta.engine_progress`: the steps in order, each with its state,
/// what it is doing, how far it is and the time it still needs. See docs/ENGINE_CONTROL.md.
struct ScanSteps: Equatable {
    struct Step: Equatable, Identifiable {
        enum State: String {
            case pending, running, done, skipped, stopped
        }

        /// Position in the plan, from 0.
        var id: Int
        var key: String
        var title: String
        var state: State
        var startedAt: Date?
        var endedAt: Date?
        /// What the step is doing now, or what it did.
        var note: String
        /// Progress in `unit` ("files" or "bytes"), when the step has such a measure.
        var done: Double?
        var total: Double?
        var unit: String?
        /// Seconds the step still needs (a waiting step: in all); nil when the engine cannot tell yet.
        var left: Double?

        /// How long the step ran, once it is over.
        var duration: Double? {
            guard let startedAt, let endedAt else { return nil }
            return max(0, endedAt.timeIntervalSince(startedAt))
        }

        /// 0 to 1 for a running step: by its own measure when it has one, else by time. Nil when neither is known.
        func fraction(now: Date) -> Double? {
            guard state == .running else { return state == .done ? 1 : nil }
            if let done, let total, total > 0 { return min(1, max(0, done / total)) }
            guard let startedAt, let left else { return nil }
            let elapsed = max(0, now.timeIntervalSince(startedAt))
            return elapsed + left > 0 ? min(1, elapsed / (elapsed + left)) : nil
        }
    }

    var plan: String?
    var startedAt: Date?
    var updatedAt: Date?
    var endedAt: Date?
    var message: String?
    /// Seconds still needed by the steps that have an estimate.
    var left: Double
    /// True when a step that is running or waiting has no estimate yet: `left` is then a lower bound.
    var open: Bool
    var steps: [Step]

    var current: Step? { steps.first { $0.state == .running } }

    /// Seconds left as of `now`: the engine's figure, less the time since it wrote it.
    func left(now: Date) -> Double {
        guard let updatedAt, current != nil else { return left }
        return max(0, left - max(0, now.timeIntervalSince(updatedAt)))
    }

    /// 0 to 1 over the whole run, by time. Nil while a step has no estimate: the time left is then only a
    /// lower bound, and a bar would show the scan further along than it is.
    func fraction(now: Date) -> Double? {
        guard let startedAt else { return nil }
        if endedAt != nil { return message == "finished" ? 1 : nil }
        guard !open else { return nil }
        let elapsed = max(0, now.timeIntervalSince(startedAt))
        let remaining = left(now: now)
        return elapsed + remaining > 0 ? min(1, elapsed / (elapsed + remaining)) : nil
    }

    /// "Step 3 of 6" for the running step.
    var position: String? {
        guard let current else { return nil }
        return "Step \(current.id + 1) of \(steps.count)"
    }

    /// "About 35 min left", "At least 35 min left", or nil when nothing can be said yet.
    func timeLeftText(now: Date) -> String? {
        guard current != nil else { return nil }
        let seconds = left(now: now)
        if open { return seconds >= 60 ? "At least \(Fmt.interval(seconds)) left" : nil }
        return seconds < 45 ? "Less than a minute left" : "About \(Fmt.interval(seconds)) left"
    }

    static func parse(_ json: String?) -> ScanSteps? {
        guard let json, let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawSteps = object["steps"] as? [[String: Any]], !rawSteps.isEmpty else { return nil }
        func number(_ value: Any?) -> Double? {
            guard let number = value as? NSNumber, !(value is NSNull) else { return nil }
            let double = number.doubleValue
            return double.isFinite ? double : nil
        }
        func date(_ value: Any?) -> Date? {
            number(value).flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }
        }
        let steps = rawSteps.enumerated().map { index, raw in
            Step(id: index, key: raw["key"] as? String ?? "", title: raw["title"] as? String ?? "Step \(index + 1)",
                 state: Step.State(rawValue: raw["state"] as? String ?? "") ?? .pending,
                 startedAt: date(raw["started_at"]), endedAt: date(raw["ended_at"]), note: raw["note"] as? String ?? "",
                 done: number(raw["done"]), total: number(raw["total"]), unit: raw["unit"] as? String, left: number(raw["left"]))
        }
        return ScanSteps(plan: object["plan"] as? String, startedAt: date(object["started_at"]), updatedAt: date(object["updated_at"]),
                         endedAt: date(object["ended_at"]), message: object["message"] as? String, left: number(object["left"]) ?? 0,
                         open: object["open"] as? Bool ?? false, steps: steps)
    }
}

/// The two plans of the pipeline.
enum ScanPlan: String, CaseIterable, Identifiable {
    case quick
    case complete

    var id: String { rawValue }

    var title: String {
        switch self {
        case .quick: return "Quick"
        case .complete: return "Complete"
        }
    }

    /// One line, after the description in docs/ENGINE_CONTROL.md.
    var explanation: String {
        switch self {
        case .quick:
            return "Reads every file up to the size limit in full, samples the larger ones at three points, and reads in full only those that match."
        case .complete:
            return "The quick plan, then every remaining file in full, largest last."
        }
    }
}

/// What `dupelim start` is given.
struct StartOptions: Equatable {
    /// The library folder. Only passed when the database does not name one yet.
    var root: String?
    var plan: ScanPlan = .quick
    /// In the quick plan, files up to this size are read in full.
    var maxSizeMB = 1000
    var workers = 3
    /// Time of day to stop at, as hour and minute.
    var until: (hour: Int, minute: Int)?

    static func == (lhs: StartOptions, rhs: StartOptions) -> Bool {
        lhs.arguments == rhs.arguments
    }

    var arguments: [String] {
        var arguments = ["start"]
        if let root, !root.isEmpty { arguments += ["--root", root] }
        arguments += ["--plan", plan.rawValue, "--max-size-mb", String(max(1, maxSizeMB)), "--workers", String(min(4, max(1, workers)))]
        if let until { arguments += ["--until", String(format: "%02d:%02d", until.hour, until.minute)] }
        return arguments
    }
}
