import AVFoundation
import AppKit
import SwiftUI

/// `Twinframe --db <path> --run <operation>`: one operation through the same store, engine
/// controller and player the window uses, without a window. Prints one JSON object and exits.
///
/// This exists so that a script can drive the app's real code paths and then look at the disk and
/// the database by itself. Operations:
///
///     state                                   what the store shows: engine state, counts
///     plan-removal [--allow-partial-copies]   what "Remove marked files" would do
///     mark --files 1,2 --decision remove|keep|none
///     remove-marked [--files 1,2] [--allow-partial-copies] [--snapshot <dir>]
///     put-back [--files 1,2]                  default: every quarantined file
///     purge --files 1,2 [--allow-without-kept-copy]
///     empty-quarantine [--allow-without-kept-copy]
///     scan-quarantine                         files without a record, records without a file
///     put-back-orphans
///     review-queue
///     verdict --pair 3,7 --verdict same|different|none
///     engine-doctor | engine-status | engine-stop | engine-match
///     engine-start [--root DIR] [--plan quick|complete] [--max-size-mb N] [--workers N] [--until HH:MM]
///     engine-watch [--seconds 30]             the engine state in the store, sampled once a second, until it is idle
///     player-check --files 1,2 [--seconds 4] [--seek 100] [--preview-cache <dir>]
///
/// Everything that writes, moves a file or runs the engine is refused for the live database, and
/// file operations are refused for a library under /Volumes: this mode is for test libraries.
@MainActor
final class HeadlessRunner: NSObject, NSApplicationDelegate {
    private let arguments: AppArguments
    private let store: LibraryStore
    private let engine: EngineController

    static func main(_ arguments: AppArguments) -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let runner = HeadlessRunner(arguments)
        app.delegate = runner
        withExtendedLifetime(runner) { app.run() }
        exit(0)
    }

    init(_ arguments: AppArguments) {
        self.arguments = arguments
        store = LibraryStore(databasePath: arguments.databasePath, readOnly: arguments.readOnly)
        engine = EngineController(databasePath: arguments.databasePath, readOnly: arguments.readOnly, flagPath: arguments.enginePath,
                                  persistsSettings: false, store: store)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { @MainActor in
            let (result, code) = await run()
            if let data = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) {
                FileHandle.standardOutput.write(data)
                FileHandle.standardOutput.write(Data("\n".utf8))
            }
            exit(code)
        }
    }

    private static let readOnlyOperations: Set<String> = ["state", "plan-removal", "scan-quarantine", "review-queue", "player-check"]
    private static let fileOperations: Set<String> = ["remove-marked", "put-back", "purge", "empty-quarantine", "put-back-orphans"]

    private func refusal(_ message: String) -> ([String: Any], Int32) {
        (["error": message], 2)
    }

    private func run() async -> ([String: Any], Int32) {
        let operation = arguments.operation ?? ""
        if !HeadlessRunner.readOnlyOperations.contains(operation) && arguments.isLiveDatabase {
            return refusal("refused: \(operation) is not run on the live database in this mode")
        }
        await store.refresh()
        // Before the first scan there is no database; the engine can still be checked and started.
        let needsDatabase = !(operation.hasPrefix("engine-") || operation == "state")
        guard store.state == .ready || !needsDatabase else { return refusal("cannot read \(arguments.databasePath): \(store.state)") }
        if HeadlessRunner.fileOperations.contains(operation), let root = store.overview.root, root.hasPrefix("/Volumes/") {
            return refusal("refused: \(operation) is not run on a library under /Volumes in this mode")
        }
        switch operation {
        case "state": return (state(), 0)
        case "plan-removal": return await planRemoval()
        case "mark": return await mark()
        case "remove-marked": return await removeMarked()
        case "put-back": return await putBack()
        case "purge": return await purge(all: false)
        case "empty-quarantine": return await purge(all: true)
        case "scan-quarantine": return await scanQuarantine()
        case "put-back-orphans": return await putBackOrphans()
        case "review-queue": return await reviewQueue()
        case "verdict": return await verdict()
        case "engine-doctor": return await engineDoctor()
        case "engine-status": return await engineStatus()
        case "engine-start": return await engineStart()
        case "engine-stop": return await engineStop()
        case "engine-match": return await engineMatch()
        case "engine-watch": return await engineWatch()
        case "player-check": return await playerCheck()
        default: return refusal("unknown operation \(operation)")
        }
    }

    // MARK: State

    private func engineState() -> [String: Any] {
        let activity = store.engine
        var result: [String: Any] = [
            "state": "\(activity.state)", "external": activity.external, "stop_requested": engine.stopRequested,
            "matcher_running": store.matcherRunning,
        ]
        if let text = activity.phaseText { result["phase_text"] = text }
        if let phase = activity.phase { result["phase"] = phase }
        if let plan = activity.plan { result["plan"] = plan }
        if let workers = activity.workers { result["workers"] = workers }
        if let message = activity.message { result["message"] = message }
        // The plan as the Overview shows it.
        if let steps = activity.runningSteps {
            result["step"] = steps.position ?? NSNull()
            result["step_states"] = steps.steps.map { $0.state.rawValue }
            if let left = steps.timeLeftText(now: Date()) { result["time_left"] = left }
        } else if let last = activity.steps {
            result["last_scan"] = ScanStepsPanel.outcome(last) ?? NSNull()
            result["last_scan_steps"] = last.steps.map { $0.state.rawValue }
        }
        return result
    }

    private func state() -> [String: Any] {
        [
            "database": arguments.databasePath, "database_readable": store.state == .ready,
            "database_exists": FileManager.default.fileExists(atPath: arguments.databasePath),
            "read_only": store.readOnly, "root": store.overview.root ?? NSNull(),
            "files": store.overview.totalFiles, "groups": store.groups.count, "review": store.reviewCount,
            // What the Duplicates list shows: the groups with two or more files still in the library.
            "open_groups": store.openGroups.count,
            "open_reclaimable": store.openGroups.reduce(Int64(0)) { $0 + $1.reclaimable },
            "dealt_with_groups": Set(store.groups.map(\.id)).subtracting(store.openGroups.map(\.id)).sorted(),
            "kinds": store.openKinds.map { ["kind": $0.kind, "groups": $0.groups, "files": $0.files, "bytes": $0.totalSize, "reclaimable": $0.reclaimable] },
            "marked_for_removal": ["files": store.removal.files, "bytes": store.removal.bytes],
            "quarantined": ["files": store.removals.quarantined.count, "bytes": store.removals.quarantinedBytes],
            "purged": ["files": store.removals.purgedFiles, "bytes": store.removals.purgedBytes],
            "lost_kept_copies": ["files": store.removals.lostKeptCopies.count,
                                 "bytes": store.removals.lostKeptCopies.reduce(Int64(0)) { $0 + $1.size },
                                 "ids": store.removals.lostKeptCopies.map(\.fileID).sorted(),
                                 "kept_ids": Array(Set(store.removals.lostKeptCopies.map(\.keptFileID))).sorted()] as [String: Any],
            "engine": engineState(),
            "engine_path": engine.enginePath, "engine_available": "\(engine.availability)",
            "engine_environment_DUPELIM_DATA": engine.invocation([]).environment["DUPELIM_DATA"] ?? NSNull(),
        ]
    }

    // MARK: Removal

    private func file(_ file: PlanFile) -> [String: Any] {
        ["id": file.id, "path": file.path, "size": file.size]
    }

    private func planRemoval() async -> ([String: Any], Int32) {
        switch await store.planRemoval(allowPartialCopies: arguments.allowPartialCopies) {
        case .failure(let problem): return (["error": problem.message], 1)
        case .success(let plan):
            return ([
                "root": plan.root ?? NSNull(), "quarantine": plan.quarantineRoot ?? NSNull(), "bytes": plan.bytes,
                "blocker": plan.blocker?.message ?? NSNull(),
                "move": plan.moves.map { ["id": $0.file.id, "path": $0.file.path, "destination": $0.destination, "size": $0.file.size,
                                          "kept_id": $0.kept.id, "kept_path": $0.kept.path, "kept_covers": $0.keptCovers, "group": $0.groupID] as [String: Any] },
                "refused": plan.refusals.map { ["id": $0.file.id, "path": $0.file.path, "reason": $0.reason.message] as [String: Any] },
                "held_back": plan.heldBack.map(\.file.id),
            ], 0)
        }
    }

    private func mark() async -> ([String: Any], Int32) {
        let decision: Decision?
        switch arguments.decision {
        case "remove": decision = .remove
        case "keep": decision = .keep
        case "none": decision = nil
        default: return refusal("--decision takes remove, keep or none")
        }
        await store.setDecision(decision, for: arguments.fileIDs)
        if let error = store.writeError { return (["error": error], 1) }
        return (["marked": arguments.fileIDs, "decision": arguments.decision ?? "none", "marked_for_removal": store.removal.files], 0)
    }

    private func removeMarked() async -> ([String: Any], Int32) {
        guard case .success(let plan) = await store.planRemoval(allowPartialCopies: arguments.allowPartialCopies) else {
            return (["error": "the plan could not be made"], 1)
        }
        var files = plan.moves.map(\.file)
        if !arguments.fileIDs.isEmpty { files = files.filter { arguments.fileIDs.contains($0.id) } }
        var steps = 0
        let outcome = await store.remove(files, allowPartialCopies: arguments.allowPartialCopies, progress: { _ in steps += 1 })
        if let directory = arguments.snapshotDirectory {
            // The sheet as the user sees it after this very run.
            await SnapshotRunner.render(RemovalSheet(phase: .finished(outcome)), name: "removal-result", size: NSSize(width: 720, height: 580),
                                        into: directory, store: store, engine: engine, scale: arguments.snapshotScale)
        }
        var result: [String: Any] = [
            "planned": plan.moves.count, "plan_refused": plan.refusals.map { ["id": $0.file.id, "reason": $0.reason.message] as [String: Any] },
            "moved": outcome.moved.map { ["id": $0.file.id, "from": $0.file.path, "to": $0.quarantinePath, "size": $0.file.size, "kept_id": $0.kept.id] as [String: Any] },
            "refused": outcome.refused.map { ["id": $0.file.id, "reason": $0.reason.message] as [String: Any] },
            "not_attempted": outcome.notAttempted.map(\.id), "stopped_by_user": outcome.stoppedByUser, "progress_steps": steps,
        ]
        if let failure = outcome.failure {
            result["failure"] = ["file": failure.file?.id ?? NSNull(), "message": failure.message] as [String: Any]
        }
        return (result, outcome.failure == nil ? 0 : 1)
    }

    private func records() -> [RemovalRecord] {
        let all = store.removals.quarantined.sorted { $0.fileID < $1.fileID }
        return arguments.fileIDs.isEmpty ? all : all.filter { arguments.fileIDs.contains($0.fileID) }
    }

    private func ledger(_ outcome: LedgerOutcome) -> ([String: Any], Int32) {
        ([
            "done": outcome.done.map { ["id": $0.fileID, "original": $0.originalPath, "quarantine": $0.quarantinePath, "size": $0.size] as [String: Any] },
            "skipped": outcome.skipped.map { ["id": $0.record.fileID, "reason": $0.reason] as [String: Any] },
            "failure": outcome.failure ?? NSNull(), "not_attempted": outcome.notAttempted.map(\.fileID),
        ], outcome.failure == nil ? 0 : 1)
    }

    private func putBack() async -> ([String: Any], Int32) {
        ledger(await store.putBack(records()))
    }

    private func purge(all: Bool) async -> ([String: Any], Int32) {
        if !all && arguments.fileIDs.isEmpty { return refusal("purge needs --files; empty-quarantine deletes all") }
        let records = all ? store.removals.quarantined.sorted { $0.fileID < $1.fileID } : self.records()
        let plan = await store.purgePlan(records, allowWithoutKeptCopy: arguments.allowWithoutKeptCopy)
        if let directory = arguments.snapshotDirectory {
            let strict = arguments.allowWithoutKeptCopy ? await store.purgePlan(records, allowWithoutKeptCopy: false) : plan
            await SnapshotRunner.render(PurgeSheet(request: PurgeRequest(records: records, emptying: all), phase: .confirm(strict: strict, loose: plan)),
                                        name: all ? "empty-quarantine-sheet" : "purge-sheet", size: NSSize(width: 720, height: 580),
                                        into: directory, store: store, engine: engine, scale: arguments.snapshotScale)
        }
        let outcome = await store.purge(plan.delete + plan.alreadyGone, allowWithoutKeptCopy: arguments.allowWithoutKeptCopy)
        var (result, code) = ledger(outcome)
        result["plan"] = [
            "delete": plan.delete.map(\.fileID), "delete_bytes": plan.deleteBytes, "already_gone": plan.alreadyGone.map(\.fileID),
            "held_back": plan.withoutKeptCopy.map { ["id": $0.record.fileID, "reason": $0.reason] as [String: Any] },
            "skipped": plan.skipped.map { ["id": $0.record.fileID, "reason": $0.reason] as [String: Any] },
        ] as [String: Any]
        return (result, code)
    }

    private func scanQuarantine() async -> ([String: Any], Int32) {
        let scan = await store.scanQuarantine()
        return ([
            "orphans": scan.orphans.map { ["path": $0.path, "original": $0.originalPath, "size": $0.size, "blocked": $0.blocked ?? NSNull()] as [String: Any] },
            "missing": scan.missing.sorted(), "problem": scan.problem ?? NSNull(),
        ], 0)
    }

    private func putBackOrphans() async -> ([String: Any], Int32) {
        let scan = await store.scanQuarantine()
        let outcome = await store.putBackOrphans(scan.orphans.filter { $0.blocked == nil })
        return ([
            "found": scan.orphans.count, "done": outcome.done.map { ["from": $0.path, "to": $0.originalPath] },
            "skipped": outcome.skipped.map { ["path": $0.orphan.path, "reason": $0.reason] },
            "failure": outcome.failure ?? NSNull(),
        ], outcome.failure == nil ? 0 : 1)
    }

    // MARK: Review

    private func reviewQueue() async -> ([String: Any], Int32) {
        guard let database = store.database, let data = try? await database.review() else { return (["error": "the queue could not be read"], 1) }
        return ([
            "total": data.total, "badge": store.reviewCount, "pending_changes": data.pendingChanges,
            "pairs": data.items.map { item -> [String: Any] in
                let explanation = ReviewExplanation.make(pair: item.pair, nameA: item.a.name, nameB: item.b.name)
                return ["a": item.pair.a, "b": item.pair.b, "confidence": item.pair.confidence ?? NSNull(), "bytes_at_stake": item.bytesAtStake,
                        "why": explanation.headline, "points": explanation.points]
            },
            "verdicts": data.verdicts.map { ["a": $0.a, "b": $0.b, "verdict": $0.verdict, "pending": $0.pending] as [String: Any] },
        ], 0)
    }

    private func verdict() async -> ([String: Any], Int32) {
        guard arguments.pair.count == 2 else { return refusal("--pair takes two file ids") }
        let value: Verdict?
        switch arguments.verdict {
        case "same": value = .same
        case "different": value = .different
        case "none": value = nil
        default: return refusal("--verdict takes same, different or none")
        }
        let key = PairKey(a: arguments.pair[0], b: arguments.pair[1])
        let saved = await store.setVerdict(value, for: key, names: ("file \(key.a)", "file \(key.b)"))
        return (["saved": saved, "a": key.a, "b": key.b, "verdict": arguments.verdict ?? "none", "review": store.reviewCount,
                 "error": store.writeError ?? NSNull()], saved ? 0 : 1)
    }

    // MARK: Engine

    private func engineDoctor() async -> ([String: Any], Int32) {
        await engine.checkHealth()
        var result: [String: Any] = ["engine_path": engine.enginePath, "banner": NSNull()]
        if let banner = EngineHealthBanner.describe(engine.health) { result["banner"] = ["title": banner.title, "lines": banner.lines] as [String: Any] }
        switch engine.health {
        case .checked(let reply, _):
            result["ok"] = reply.ok
            result["version"] = reply.version ?? NSNull()
            result["checks"] = reply.checks.map { ["name": $0.name, "ok": $0.ok, "detail": $0.detail] as [String: Any] }
            return (result, reply.ok ? 0 : 1)
        case .missing(let path):
            result["missing"] = path
        case .failed(let message):
            result["failed"] = message
        case .unknown, .checking:
            result["failed"] = engine.availability.reason ?? "not checked"
        }
        return (result, 1)
    }

    private func engineStatus() async -> ([String: Any], Int32) {
        do {
            let reply = try await engine.status()
            return (["running": reply.running, "running_as": reply.runningAs ?? NSNull(), "engine_state": reply.state ?? NSNull(),
                     "phase": reply.phase ?? NSNull(), "phase_text": reply.phaseText ?? NSNull(), "files": reply.files,
                     "version": reply.version ?? NSNull(), "model": engineState()], 0)
        } catch {
            return (["error": LibraryStore.describe(error)], 1)
        }
    }

    private func engineStart() async -> ([String: Any], Int32) {
        var options = StartOptions(root: arguments.startRoot)
        if let plan = arguments.startPlan.flatMap(ScanPlan.init(rawValue:)) { options.plan = plan }
        if let size = arguments.startMaxSizeMB { options.maxSizeMB = size }
        if let workers = arguments.startWorkers { options.workers = workers }
        if let until = arguments.startUntil {
            let parts = until.split(separator: ":").compactMap { Int($0) }
            if parts.count == 2 { options.until = (parts[0], parts[1]) }
        }
        let started = await engine.start(options)
        return (["started": started, "refusal": engine.startRefusal ?? NSNull(), "arguments": options.arguments, "model": engineState()], started ? 0 : 1)
    }

    private func engineStop() async -> ([String: Any], Int32) {
        await engine.stop()
        return (["stop_requested": engine.stopRequested, "refusal": engine.stopRefusal ?? NSNull(), "model": engineState()], engine.stopRequested ? 0 : 1)
    }

    private func engineMatch() async -> ([String: Any], Int32) {
        let before = store.overview.matchUpdatedAt
        await engine.runMatcher()
        var result: [String: Any] = ["started": engine.matcherStarted]
        if case .refused(let reason) = engine.matcher { result["refusal"] = reason }
        guard engine.matcherStarted else { return (result, 1) }
        // Wait for the matcher's result to reach the store.
        let deadline = Date().addingTimeInterval(arguments.seconds ?? 300)
        while Date() < deadline, store.overview.matchUpdatedAt == before {
            try? await Task.sleep(for: .milliseconds(500))
            await store.reload()
            engine.observe(activity: store.engine, matchUpdatedAt: store.overview.matchUpdatedAt, matcherRunning: store.matcherRunning)
        }
        result["finished"] = store.overview.matchUpdatedAt != before
        result["match_updated_at"] = store.overview.matchUpdatedAt?.timeIntervalSince1970 ?? NSNull()
        result["groups"] = store.groups.count
        result["review"] = store.reviewCount
        return (result, store.overview.matchUpdatedAt != before ? 0 : 1)
    }

    /// Samples the engine state as the store shows it, once a second, and reports each change.
    /// Ends early once the engine has been idle for three samples in a row.
    private func engineWatch() async -> ([String: Any], Int32) {
        var changes: [[String: Any]] = []
        var last = ""
        var idleSamples = 0
        let started = Date()
        let deadline = started.addingTimeInterval(arguments.seconds ?? 30)
        while Date() < deadline, idleSamples < 3 {
            await store.reload()
            engine.observe(activity: store.engine, matchUpdatedAt: store.overview.matchUpdatedAt, matcherRunning: store.matcherRunning)
            let activity = store.engine
            idleSamples = activity.isActive ? 0 : idleSamples + 1
            let line = "\(activity.state)|\(activity.phase ?? "")|\(activity.phaseText ?? "")|\(activity.message ?? "")"
            if line != last {
                last = line
                var entry = engineState()
                entry["at"] = (Date().timeIntervalSince(started) * 10).rounded() / 10
                entry["files_done"] = store.overview.done.files
                changes.append(entry)
            }
            try? await Task.sleep(for: .seconds(1))
        }
        return (["changes": changes, "final": engineState()], 0)
    }

    // MARK: Player

    private func playerCheck() async -> ([String: Any], Int32) {
        guard arguments.fileIDs.count == 2, let database = store.database else { return refusal("player-check needs --files a,b") }
        if let directory = arguments.previewCache { PreviewCache.shared.overrideDirectory(URL(fileURLWithPath: directory, isDirectory: true)) }
        let (first, second) = (arguments.fileIDs[0], arguments.fileIDs[1])
        guard let data = try? await database.pairDetail(a: first, b: second),
              let a = data.members.first(where: { $0.id == first }), let b = data.members.first(where: { $0.id == second }) else {
            return (["error": "the two files could not be read from the database"], 1)
        }
        let alignment = GroupAlignment(members: [a, b], pairs: data.pairs, keeper: first, kind: "same_video")
        let request = CompareRequest(reference: a, member: b, letters: ("A", "B"), map: alignment.maps[second] ?? .none,
                                     markers: alignment.samples.map(\.referenceTime))
        // Both sides silent: this runs on someone's desk.
        let player = ComparePlayer(request: request, muted: true)
        await player.load()
        func pane(_ pane: ComparePane) -> [String: Any] {
            ["file": pane.side.path, "state": "\(pane.state)", "preview": pane.isPreview, "time": (pane.currentFileTime * 1000).rounded() / 1000,
             "preview_window": pane.window.map { ["start": $0.start, "duration": $0.duration] as [String: Any] } ?? NSNull()]
        }
        var result: [String: Any] = [
            "aligned": request.aligned, "range": [player.map.range.lowerBound, player.map.range.upperBound], "markers": player.map.markers,
            "pieces": request.pieces.map { [$0.r0, $0.r1, $0.m0, $0.m1] },
            "ready": player.isReady, "reference": pane(player.reference), "member": pane(player.member),
            "preview_cache": PreviewCache.shared.directory.path,
        ]
        guard player.isReady else {
            player.shutdown()
            return (result, 1)
        }
        // Play, and compare where the second file is with where the map says it should be.
        let seconds = arguments.seconds ?? 4
        var samples: [[String: Any]] = []
        var worst = 0.0
        player.play()
        let started = Date()
        let startTimes = (player.reference.currentFileTime, player.member.currentFileTime)
        while Date().timeIntervalSince(started) < seconds {
            try? await Task.sleep(for: .milliseconds(250))
            let r = player.reference.currentFileTime, m = player.member.currentFileTime
            let expected = player.map.position(at: r)
            let drift = m - expected.time
            // The first second is the start-up; after that the two must be in step.
            if Date().timeIntervalSince(started) > 1.0, expected.isPlaying { worst = max(worst, abs(drift)) }
            samples.append(["wall": (Date().timeIntervalSince(started) * 100).rounded() / 100, "reference": (r * 1000).rounded() / 1000,
                            "member": (m * 1000).rounded() / 1000, "expected": (expected.time * 1000).rounded() / 1000, "drift": (drift * 1000).rounded() / 1000])
        }
        let advanced = (player.reference.currentFileTime - startTimes.0, player.member.currentFileTime - startTimes.1)
        // Push the second file a second off behind the player's back: it must be put back in step.
        let correctionsBefore = player.corrections
        _ = await player.member.player.seek(to: CMTime(seconds: player.member.player.currentTime().seconds + 1.0, preferredTimescale: 600),
                                            toleranceBefore: .zero, toleranceAfter: .zero)
        let pushed = player.member.currentFileTime - player.map.position(at: player.reference.currentFileTime).time
        // In step again means within 0.25 s for three samples in a row; a single sample could fall into a correction.
        let pushedAt = Date()
        var recovered = pushed
        var steady = 0
        var trace: [Double] = []
        while Date().timeIntervalSince(pushedAt) < 6, steady < 3 {
            try? await Task.sleep(for: .milliseconds(250))
            recovered = player.member.currentFileTime - player.map.position(at: player.reference.currentFileTime).time
            trace.append((recovered * 1000).rounded() / 1000)
            steady = abs(recovered) <= 0.25 ? steady + 1 : 0
        }
        result["disturbance"] = ["drift_after_push": (pushed * 1000).rounded() / 1000, "drift_afterwards": trace,
                                 "seconds_to_recover": (Date().timeIntervalSince(pushedAt) * 100).rounded() / 100,
                                 "corrections": player.corrections - correctionsBefore] as [String: Any]
        // The correction can be quicker than this check: the push may already be undone when it is first measured.
        let corrected = steady >= 3 && player.corrections > correctionsBefore
        player.pause()
        // A jump: both land on the same moment. A pane that plays a preview may have to make another clip first.
        let target = arguments.seekTo.map { player.map.clamp($0) } ?? player.map.markers.dropFirst().first
            ?? (player.map.range.lowerBound + player.map.length / 2)
        player.seek(to: target)
        let settleBy = Date().addingTimeInterval(60)
        var settled = 0
        while Date() < settleBy, settled < 6 {
            try? await Task.sleep(for: .milliseconds(250))
            settled = player.isReady && abs(player.reference.currentFileTime - target) < 0.5 ? settled + 1 : 0
        }
        let afterSeek = (player.reference.currentFileTime, player.member.currentFileTime)
        let seekDrift = afterSeek.1 - player.map.position(at: afterSeek.0).time
        result["played_seconds"] = seconds
        result["advanced"] = ["reference": (advanced.0 * 1000).rounded() / 1000, "member": (advanced.1 * 1000).rounded() / 1000]
        result["worst_drift_after_first_second"] = (worst * 1000).rounded() / 1000
        result["corrections"] = player.corrections
        result["samples"] = samples
        result["seek"] = ["target": target, "reference": (afterSeek.0 * 1000).rounded() / 1000, "member": (afterSeek.1 * 1000).rounded() / 1000,
                          "drift": (seekDrift * 1000).rounded() / 1000] as [String: Any]
        result["reference"] = pane(player.reference)
        result["member"] = pane(player.member)
        let inStep = advanced.0 > seconds * 0.6 && advanced.1 > seconds * 0.5 && worst <= 0.25 && abs(seekDrift) <= 0.25
            && abs(afterSeek.0 - target) <= 0.25
        result["in_step"] = inStep
        result["drift_corrected"] = corrected
        player.shutdown()
        return (result, inStep && corrected ? 0 : 1)
    }
}
