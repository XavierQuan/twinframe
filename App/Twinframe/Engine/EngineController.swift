import Foundation
import Observation

/// Starts, stops and checks the engine for the window, and remembers what it answered.
///
/// With `--read-only`, and for a database the engine cannot work on, no command is ever run.
@MainActor
@Observable
final class EngineController {
    enum Availability: Equatable {
        case available
        /// The app was opened read-only: it changes nothing, and the engine would.
        case readOnly
        /// The engine works on `library.sqlite` in its data directory; this database has another name.
        case foreignDatabase(String)

        var reason: String? {
            switch self {
            case .available: return nil
            case .readOnly: return "Opened read-only: scans cannot be started or stopped from here."
            case .foreignDatabase(let name): return "The engine works on a database named \(EngineLocation.databaseName); this one is \(name)."
            }
        }
    }

    enum Health: Equatable {
        case unknown
        case checking
        /// Nothing executable at the engine's path.
        case missing(String)
        /// The command could not be run, or its answer could not be read.
        case failed(String)
        case checked(DoctorReply, at: Date)

        var isProblem: Bool {
            switch self {
            case .missing, .failed: return true
            case .checked(let reply, _): return !reply.ok
            case .unknown, .checking: return false
            }
        }
    }

    enum Matcher: Equatable {
        case idle
        /// Started from the app; `since` is the matcher's last finish time when it was started.
        case started(at: Date, since: Date?)
        case refused(String)
    }

    static let enginePathKey = "enginePath"

    let databasePath: String
    let readOnly: Bool
    /// From `--engine`; outranks the setting and is not saved.
    private let flagPath: String?
    private let persistsSettings: Bool
    @ObservationIgnored private weak var store: LibraryStore?

    /// The engine path from Settings; empty means the default.
    private(set) var settingPath: String
    private(set) var health: Health = .unknown
    /// The command that is running now, for disabling buttons.
    private(set) var busy: String?
    /// Why the last `start` was refused.
    var startRefusal: String?
    /// Why the last `stop` did nothing.
    var stopRefusal: String?
    /// Stop was pressed; shown as "Stopping…" until the engine is idle.
    private(set) var stopRequested = false
    private(set) var matcher: Matcher = .idle {
        didSet {
            if case .refused = matcher { refusedAt = Date() } else { refusedAt = nil }
        }
    }
    @ObservationIgnored private var refusedAt: Date?

    init(databasePath: String, readOnly: Bool, flagPath: String? = nil, persistsSettings: Bool = true, store: LibraryStore? = nil) {
        self.databasePath = databasePath
        self.readOnly = readOnly
        self.flagPath = flagPath.map { ($0 as NSString).expandingTildeInPath }
        self.persistsSettings = persistsSettings
        self.store = store
        settingPath = persistsSettings ? (UserDefaults.standard.string(forKey: EngineController.enginePathKey) ?? "") : ""
    }

    func attach(_ store: LibraryStore) {
        self.store = store
    }

    // MARK: Where the engine is

    var enginePath: String {
        if let flagPath { return flagPath }
        let setting = settingPath.trimmingCharacters(in: .whitespaces)
        return setting.isEmpty ? EngineLocation.defaultPath : (setting as NSString).expandingTildeInPath
    }

    /// True when `--engine` decides the path, so the setting has no effect in this session.
    var pathIsFromFlag: Bool { flagPath != nil }

    func setEnginePath(_ path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespaces)
        guard trimmed != settingPath else { return }
        settingPath = trimmed
        if persistsSettings {
            if trimmed.isEmpty { UserDefaults.standard.removeObject(forKey: EngineController.enginePathKey) }
            else { UserDefaults.standard.set(trimmed, forKey: EngineController.enginePathKey) }
        }
        health = .unknown
    }

    var dataDirectory: String { (databasePath as NSString).deletingLastPathComponent }

    var availability: Availability {
        if readOnly { return .readOnly }
        let name = (databasePath as NSString).lastPathComponent
        if name != EngineLocation.databaseName { return .foreignDatabase(name) }
        return .available
    }

    var canRun: Bool { availability == .available }

    func invocation(_ arguments: [String]) -> EngineInvocation {
        EngineInvocation(executable: enginePath, arguments: arguments, environment: EngineInvocation.environment(databasePath: databasePath))
    }

    // MARK: Commands

    private func run(_ arguments: [String], timeout: TimeInterval) async throws -> EngineOutput {
        guard canRun else { throw EngineRunError(message: availability.reason ?? "The engine cannot be used here.") }
        return try await EngineRunner.run(invocation(arguments), timeout: timeout)
    }

    /// What a failed command has to say for itself.
    private static func explain(_ output: EngineOutput, _ error: Error) -> String {
        let detail = output.stderr.trimmingCharacters(in: .whitespacesAndNewlines).split(whereSeparator: \.isNewline).last.map(String.init)
        let message = (error as? LocalizedError)?.errorDescription ?? "\(error)"
        return detail.map { "\(message) \($0)" } ?? message
    }

    /// `dupelim doctor`: is everything the engine needs in place?
    func checkHealth() async {
        guard canRun, busy != "doctor" else { return }
        let path = enginePath
        guard FileManager.default.isExecutableFile(atPath: path) else {
            health = .missing(path)
            return
        }
        busy = "doctor"
        health = .checking
        defer { if busy == "doctor" { busy = nil } }
        do {
            let output = try await run(["doctor"], timeout: 180)
            do {
                health = .checked(try EngineReply.doctor(output.stdout), at: Date())
            } catch {
                health = .failed(EngineController.explain(output, error))
            }
        } catch {
            health = .failed((error as? LocalizedError)?.errorDescription ?? "\(error)")
        }
    }

    /// `dupelim start`. Returns true when the pipeline started; otherwise `startRefusal` says why not.
    @discardableResult
    func start(_ options: StartOptions) async -> Bool {
        guard busy == nil else { return false }
        busy = "start"
        defer { busy = nil }
        startRefusal = nil
        do {
            let output = try await run(options.arguments, timeout: 90)
            do {
                let reply = try EngineReply.start(output.stdout)
                if reply.started {
                    stopRequested = false
                    await store?.reload()
                    return true
                }
                startRefusal = (reply.reason ?? "The engine did not say why.").capitalizedFirst
            } catch {
                startRefusal = EngineController.explain(output, error)
            }
        } catch {
            startRefusal = (error as? LocalizedError)?.errorDescription ?? "\(error)"
        }
        return false
    }

    /// `dupelim stop`: the pipeline finishes the files it is working on, then ends.
    func stop() async {
        guard busy == nil else { return }
        busy = "stop"
        defer { busy = nil }
        stopRefusal = nil
        do {
            let output = try await run(["stop"], timeout: 60)
            do {
                let reply = try EngineReply.stop(output.stdout)
                if reply.stopping {
                    stopRequested = true
                } else {
                    stopRefusal = (reply.reason ?? "The engine did not say why.").capitalizedFirst
                }
            } catch {
                stopRefusal = EngineController.explain(output, error)
            }
        } catch {
            stopRefusal = (error as? LocalizedError)?.errorDescription ?? "\(error)"
        }
        await store?.reload()
    }

    /// `dupelim match`: one matcher run in the background. `match_updated_at` changes when it is done.
    func runMatcher() async {
        guard busy == nil else { return }
        busy = "match"
        defer { busy = nil }
        do {
            let output = try await run(["match"], timeout: 120)
            do {
                let reply = try EngineReply.match(output.stdout)
                matcher = reply.ran ? .started(at: Date(), since: store?.overview.matchUpdatedAt)
                    : .refused((reply.reason ?? "The engine did not say why.").capitalizedFirst)
            } catch {
                matcher = .refused(EngineController.explain(output, error))
            }
        } catch {
            matcher = .refused((error as? LocalizedError)?.errorDescription ?? "\(error)")
        }
        await store?.reload()
    }

    /// `dupelim match --light-only`, after files were removed: brings the matcher's groups up to date in seconds when
    /// only removals, verdicts or exact-moment checks changed since its last full pass, and does nothing otherwise.
    /// Not while the engine runs: the pipeline applies such changes itself before it ends.
    func runLightMatcher() async {
        guard busy == nil, store?.engine.isActive != true, store?.readOnly != true else { return }
        busy = "match"
        defer { busy = nil }
        _ = try? await run(["match", "--light-only"], timeout: 120)
    }

    /// `dupelim status`, for checks; the window itself reads the database.
    func status() async throws -> StatusReply {
        let output = try await run(["status"], timeout: 60)
        return try EngineReply.status(output.stdout)
    }

    /// Call after every poll: forgets "Stopping…" once the engine is idle, and a matcher run once
    /// its result is in the database.
    func observe(activity: EngineActivity, matchUpdatedAt: Date?, matcherRunning: Bool) {
        if stopRequested && activity.state == .idle { stopRequested = false }
        switch matcher {
        case .started(let at, let since):
            let finished = matchUpdatedAt != since && matchUpdatedAt != nil
            let gaveUp = !matcherRunning && Date().timeIntervalSince(at) > 30
            if finished || gaveUp { matcher = .idle }
        case .refused:
            // The reason has been on screen long enough.
            if let refusedAt, Date().timeIntervalSince(refusedAt) > 60 { matcher = .idle }
        case .idle:
            break
        }
    }

    /// The matcher was started from here and has not delivered yet.
    var matcherStarted: Bool {
        if case .started = matcher { return true }
        return false
    }
}
