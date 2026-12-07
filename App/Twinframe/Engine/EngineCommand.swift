import Foundation

// Running the engine's one command, `dupelim`, and reading its reply.
//
// Every call is a short-lived process that prints one JSON object on standard output. The app
// never imports the engine and never talks to a running pipeline: it starts a command, reads the
// reply, and goes back to reading the database.

enum EngineLocation {
    static var defaultDataDirectory: String {
        (AppArguments.defaultDatabasePath as NSString).deletingLastPathComponent
    }

    /// Where the installed engine's command is.
    static var defaultPath: String {
        defaultDataDirectory + "/engine/bin/dupelim"
    }

    /// The engine always works on a database of this name in its data directory.
    static let databaseName = "library.sqlite"

    static func resolved(_ path: String) -> String {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath).standardizedFileURL.resolvingSymlinksInPath().path
    }
}

struct EngineInvocation: Equatable {
    var executable: String
    var arguments: [String]
    var environment: [String: String]

    /// The environment for an engine that works on the database at `databasePath`.
    ///
    /// `DUPELIM_DATA` names the database's directory when it is not the default one, and is taken
    /// out otherwise, so the engine and the app always look at the same database.
    static func environment(databasePath: String, base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var environment = base
        let directory = (databasePath as NSString).deletingLastPathComponent
        if EngineLocation.resolved(directory) == EngineLocation.resolved(EngineLocation.defaultDataDirectory) {
            environment.removeValue(forKey: "DUPELIM_DATA")
        } else {
            environment["DUPELIM_DATA"] = directory
        }
        // An app started from the Finder has a short PATH; the engine's tools come from Homebrew.
        var path = (environment["PATH"] ?? "").split(separator: ":").map(String.init)
        for extra in ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"] where !path.contains(extra) { path.append(extra) }
        environment["PATH"] = path.joined(separator: ":")
        return environment
    }
}

// MARK: - Replies

struct EngineReplyError: LocalizedError, Equatable {
    var message: String
    var errorDescription: String? { message }
}

/// `dupelim doctor`
struct DoctorReply: Equatable {
    struct Check: Equatable, Identifiable {
        var name: String
        var ok: Bool
        var detail: String
        var id: String { name }
    }

    var ok: Bool
    var version: String?
    var checks: [Check]

    var failed: [Check] { checks.filter { !$0.ok } }
}

/// `dupelim status`
struct StatusReply: Equatable {
    var running: Bool
    /// "pipeline", or "scan" for one started outside the app.
    var runningAs: String?
    var state: String?
    var phase: String?
    var phaseText: String?
    var plan: String?
    var message: String?
    var root: String?
    /// Files by status.
    var files: [String: Int]
    var version: String?
}

/// `dupelim start`
struct StartReply: Equatable {
    var started: Bool
    var pid: Int?
    var reason: String?
}

/// `dupelim stop`
struct StopReply: Equatable {
    var stopping: Bool
    var reason: String?
}

/// `dupelim match`
struct MatchReply: Equatable {
    var ran: Bool
    var pid: Int?
    var reason: String?
}

enum EngineReply {
    /// The one JSON object a command printed. Anything else on standard output is an error; a
    /// stray line before the object is tolerated.
    static func object(_ output: String) throws -> [String: Any] {
        func parse(_ text: String) -> [String: Any]? {
            guard let data = text.data(using: .utf8) else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if let object = parse(trimmed) { return object }
        if let last = trimmed.split(whereSeparator: \.isNewline).last, let object = parse(String(last)) { return object }
        let shown = trimmed.isEmpty ? "nothing" : "\"\(trimmed.prefix(160))\""
        throw EngineReplyError(message: "The engine did not answer with a JSON object; it printed \(shown).")
    }

    private static func bool(_ object: [String: Any], _ key: String) throws -> Bool {
        // A number such as 1 is not a yes.
        guard let number = object[key] as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
            throw EngineReplyError(message: "The engine's answer has no \"\(key)\" field.")
        }
        return number.boolValue
    }

    private static func text(_ value: Any?) -> String? {
        if let text = value as? String { return text.isEmpty ? nil : text }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    private static func int(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        if let text = value as? String { return Int(text) }
        return nil
    }

    static func doctor(_ output: String) throws -> DoctorReply {
        let object = try self.object(output)
        let checks = (object["checks"] as? [[String: Any]] ?? []).map { item in
            DoctorReply.Check(name: text(item["name"]) ?? "Unnamed check", ok: (item["ok"] as? NSNumber)?.boolValue ?? false, detail: text(item["detail"]) ?? "")
        }
        return DoctorReply(ok: try bool(object, "ok"), version: text(object["version"]), checks: checks)
    }

    static func status(_ output: String) throws -> StatusReply {
        let object = try self.object(output)
        var files: [String: Int] = [:]
        for (status, count) in object["files"] as? [String: Any] ?? [:] {
            if let count = int(count) { files[status] = count }
        }
        return StatusReply(running: try bool(object, "running"), runningAs: text(object["running_as"]), state: text(object["engine_state"]),
                           phase: text(object["engine_phase"]), phaseText: text(object["engine_phase_text"]), plan: text(object["engine_plan"]),
                           message: text(object["engine_message"]), root: text(object["root"]), files: files, version: text(object["version"]))
    }

    static func start(_ output: String) throws -> StartReply {
        let object = try self.object(output)
        return StartReply(started: try bool(object, "started"), pid: int(object["pid"]), reason: text(object["reason"]))
    }

    static func stop(_ output: String) throws -> StopReply {
        let object = try self.object(output)
        return StopReply(stopping: try bool(object, "stopping"), reason: text(object["reason"]))
    }

    static func match(_ output: String) throws -> MatchReply {
        let object = try self.object(output)
        return MatchReply(ran: try bool(object, "ran"), pid: int(object["pid"]), reason: text(object["reason"]))
    }
}

// MARK: - Running

struct EngineOutput: Equatable {
    var status: Int32
    var stdout: String
    var stderr: String
}

struct EngineRunError: LocalizedError, Equatable {
    var message: String
    var errorDescription: String? { message }
}

enum EngineRunner {
    /// Runs the command and returns what it printed. The process is ended when it takes longer
    /// than `timeout` seconds.
    static func run(_ invocation: EngineInvocation, timeout: TimeInterval) async throws -> EngineOutput {
        guard FileManager.default.isExecutableFile(atPath: invocation.executable) else {
            throw EngineRunError(message: "The engine is not at \(invocation.executable).")
        }
        return try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: invocation.executable)
            process.arguments = invocation.arguments
            process.environment = invocation.environment
            process.standardInput = FileHandle.nullDevice
            let out = Pipe(), err = Pipe()
            process.standardOutput = out
            process.standardError = err
            let collected = Collected()
            for (handle, isOutput) in [(out.fileHandleForReading, true), (err.fileHandleForReading, false)] {
                handle.readabilityHandler = { handle in
                    let data = handle.availableData
                    // No data means the stream has ended; stop listening instead of being called again and again.
                    if data.isEmpty { handle.readabilityHandler = nil } else { collected.append(data, toOutput: isOutput) }
                }
            }
            let deadline = DispatchWorkItem {
                collected.timedOut = true
                process.terminate()
                DispatchQueue.global().asyncAfter(deadline: .now() + 3) {
                    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                }
            }
            process.terminationHandler = { finished in
                deadline.cancel()
                // What the command printed is in the pipes by now. A child it left running in the
                // background may hold a pipe open, so do not wait for the end of the stream.
                DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) {
                    out.fileHandleForReading.readabilityHandler = nil
                    err.fileHandleForReading.readabilityHandler = nil
                    let (stdout, stderr) = collected.text()
                    if collected.timedOut {
                        continuation.resume(throwing: EngineRunError(message: "The engine did not answer within \(Int(timeout)) seconds and was ended."))
                    } else {
                        continuation.resume(returning: EngineOutput(status: finished.terminationStatus, stdout: stdout, stderr: stderr))
                    }
                }
            }
            do {
                try process.run()
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
            } catch {
                out.fileHandleForReading.readabilityHandler = nil
                err.fileHandleForReading.readabilityHandler = nil
                process.terminationHandler = nil
                continuation.resume(throwing: EngineRunError(message: "The engine could not be started: \(error.localizedDescription)"))
            }
        }
    }

    private final class Collected: @unchecked Sendable {
        private let lock = NSLock()
        private var output = Data()
        private var errors = Data()
        private var timeout = false

        var timedOut: Bool {
            get { lock.withLock { timeout } }
            set { lock.withLock { timeout = newValue } }
        }

        func append(_ data: Data, toOutput: Bool) {
            guard !data.isEmpty else { return }
            lock.withLock {
                if toOutput { output.append(data) } else { errors.append(data) }
            }
        }

        func text() -> (String, String) {
            lock.withLock { (String(decoding: output, as: UTF8.self), String(decoding: errors, as: UTF8.self)) }
        }
    }
}
