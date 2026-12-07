import Foundation

// Self-test of the review queue and verdicts, of what the app reads from the engine, and of the
// arithmetic behind side-by-side playback.
extension SelfTest {
    static func reviewEngineAndPlayerTests() {
        do {
            try reviewQueue()
        } catch {
            check("review tests ran to the end", false, "\(error)")
        }
        reviewExplanations()
        engineReplies()
        engineCommands()
        engineState()
        keys()
        playbackMap()
        previewClips()
    }

    // MARK: Review queue and verdicts

    private static func reviewQueue() throws {
        // A database without the app's tables: the queue must read without them.
        let lib = try SelfTestLibrary()
        for id in 1...9 { try lib.addFile(Int64(id), "f\(id).mp4", bytes: id * 100, onDisk: false) }
        try lib.addPair(1, 2, confidence: 0.5)
        try lib.addPair(1, 3, confidence: 0.6)
        try lib.addPair(2, 3, confidence: 0.6999)
        try lib.addPair(1, 4, confidence: 0.7)
        try lib.addPair(2, 4, confidence: 0.49)
        try lib.addPair(3, 4, confidence: 0.6, exact: true, relation: "identical")
        try lib.addPair(5, 6, confidence: 0.6)
        try lib.addPair(5, 7, confidence: 0.6)
        try lib.addPair(6, 8, confidence: 0.65, evidence: #"{"notes": ["the sound matches but the pictures differ"], "picture": "differ"}"#)
        let database = try LibraryDatabase(path: lib.databasePath)
        func queue() throws -> LibraryDatabase.ReviewData { try Blocking.run { try await database.review() } }
        func keys(_ data: LibraryDatabase.ReviewData) -> [[Int64]] { data.items.map { [$0.pair.a, $0.pair.b] } }
        func badge() throws -> Int? {
            try Blocking.run { try await database.poll(.init(lastDataVersion: nil, lastGroupSignature: nil, now: Date())) }.reviewCount
        }

        var data = try queue()
        check("review: from 0.5 up to but not including 0.7, not hash-identical",
              keys(data) == [[6, 8], [5, 6], [5, 7], [2, 3], [1, 2], [1, 3]] && data.total == 6, "\(keys(data))")
        check("review: the most space at stake first", data.items.map(\.bytesAtStake) == [600, 500, 500, 200, 100, 100])
        check("review: the sidebar count is the same query", try badge() == 6)
        check("review: no verdicts, nothing pending", data.verdicts.isEmpty && data.pendingChanges == 0)
        check("review: the picture verdict is read from the evidence", data.items.first?.pair.picture == "differ" && data.items.last?.pair.picture == nil)

        let writer = try LibraryWriter(path: lib.databasePath)
        check("pair key: smaller id first", PairKey(a: 6, b: 5) == PairKey(a: 5, b: 6) && PairKey(a: 6, b: 5).a == 5)
        try Blocking.run { try await writer.setVerdict(.same, for: PairKey(a: 6, b: 5), detail: "f5 and f6: the same video") }
        check("verdict: stored with a < b, and logged",
              lib.text("SELECT verdict FROM verdicts WHERE a = 5 AND b = 6") == "same" && lib.int("SELECT COUNT(*) FROM verdicts") == 1
              && lib.int("SELECT COUNT(*) FROM run_log WHERE event = 'verdict'") == 1 && lib.int("SELECT decided_at > 1700000000 FROM verdicts") == 1)
        data = try queue()
        check("verdict: the pair leaves the queue", keys(data) == [[6, 8], [5, 7], [2, 3], [1, 2], [1, 3]] && data.total == 5)
        check("verdict: listed with its files", data.verdicts.count == 1 && data.verdicts[0].value == .same && data.verdicts[0].nameA == "f5.mp4" && data.verdicts[0].nameB == "f6.mp4")
        try Blocking.run { try await writer.setVerdict(.different, for: PairKey(a: 5, b: 6), detail: "f5 and f6: different videos") }
        check("verdict: a second answer replaces the first",
              lib.text("SELECT verdict FROM verdicts WHERE a = 5 AND b = 6") == "different" && lib.int("SELECT COUNT(*) FROM verdicts") == 1
              && lib.int("SELECT COUNT(*) FROM run_log WHERE event = 'verdict'") == 2)

        // Removed files leave the queue; a file that was put back returns to it.
        try lib.execute("INSERT INTO removals(file_id, original_path, quarantine_path, size, kept_file_id, removed_at) VALUES(7, 'p', 'q', 700, 5, 1)")
        try lib.execute("INSERT INTO removals(file_id, original_path, quarantine_path, size, kept_file_id, removed_at, restored_at) VALUES(8, 'p', 'q', 800, 6, 1, 2)")
        try lib.execute("INSERT INTO removals(file_id, original_path, quarantine_path, size, kept_file_id, removed_at, purged_at) VALUES(2, 'p', 'q', 200, 1, 1, 2)")
        data = try queue()
        check("review: a pair with a removed or deleted file is left out, a restored file counts again",
              keys(data) == [[6, 8], [1, 3]] && data.total == 2, "\(keys(data))")
        check("review: the sidebar count follows", try badge() == 2)

        // Undo.
        try Blocking.run { try await writer.setVerdict(nil, for: PairKey(a: 5, b: 6), detail: "f5 and f6: verdict withdrawn") }
        data = try queue()
        check("undo: the verdict is gone and the pair is back in the queue",
              lib.int("SELECT COUNT(*) FROM verdicts") == 0 && keys(data) == [[6, 8], [5, 6], [1, 3]] && data.verdicts.isEmpty
              && lib.int("SELECT COUNT(*) FROM run_log WHERE event = 'verdict'") == 3)

        // What waits for the next matcher run.
        let now = Date().timeIntervalSince1970
        try lib.execute("INSERT INTO meta(key, value) VALUES('match_updated_at', ?)", [String(now - 1000)])
        check("pending: verdicts given and withdrawn since the matcher ran", try queue().pendingChanges == 3)
        try Blocking.run { try await writer.setVerdict(.same, for: PairKey(a: 1, b: 3), detail: "f1 and f3: the same video") }
        data = try queue()
        check("pending: a verdict newer than the matcher's last run is marked", data.verdicts.first?.pending == true && data.pendingChanges == 4)
        try lib.execute("UPDATE meta SET value = ? WHERE key = 'match_updated_at'", [String(now + 1000)])
        data = try queue()
        check("pending: nothing once the matcher has run after it", data.verdicts.first?.pending == false && data.pendingChanges == 0)
    }

    private static func reviewExplanations() {
        func pair(_ change: (inout PairRecord) -> Void) -> ReviewExplanation {
            var pair = PairRecord(id: 1, a: 1, b: 2, relation: "same_video", segments: [])
            change(&pair)
            return ReviewExplanation.make(pair: pair, nameA: "a.mp4", nameB: "b.mp4")
        }
        var e = pair { $0.visualOnly = true; $0.notes = ["the pictures match but the sound differs"]; $0.visualChecked = 44; $0.visualAgree = 1 }
        check("why: pictures match, sound differs", e.headline == "The pictures match, but the sound is different."
              && e.points == ["100% of 44 compared keyframes look alike."], "\(e)")
        e = pair { $0.visualOnly = true; $0.notes = ["matched by picture only: at least one copy has no usable sound"] }
        check("why: picture alone", e.headline == "Matched by picture alone." && e.points.isEmpty, "\(e)")
        e = pair { $0.picture = "differ"; $0.notes = ["the sound matches but the pictures differ"]; $0.audioMatched = 120; $0.audioBER = 0.02 }
        check("why: sound matches, pictures differ", e.headline == "The sound matches, but the pictures are different."
              && e.points.count == 1 && e.points[0].hasPrefix("0:02:00 of sound match"), "\(e)")
        e = pair {
            $0.picture = "partial"; $0.exactMoments = 6; $0.exactAgree = 2
            $0.notes = ["the sound matches, but the pictures agree at only 2 of 6 moments checked", "one copy plays about 4% faster than the other"]
        }
        check("why: pictures agree in part, with the exact check and the other notes",
              e.headline == "The sound matches, but the pictures agree only in part."
              && e.points == ["Decoded at the same 6 moments, the frames look alike at 2.", "One copy plays about 4% faster than the other."], "\(e)")
        e = pair { $0.picture = "unknown"; $0.notes = ["the sound matches; no picture has been compared yet"]; $0.relation = "a_in_b"; $0.sampled = true }
        check("why: no picture confirmed it; an excerpt; sampled",
              e.headline == "The sound matches, but no picture has confirmed it."
              && e.points == ["If this is a match, a.mp4 is an excerpt of b.mp4.", "The files were compared at a few sample points only; a full read will compare the rest."], "\(e)")
        let named = PairRecord.nameEvidence(#"{"name": {"score": 0.83, "same_numbers": true, "same_code": false}}"#)
        check("evidence: name score", named?.score == 0.83 && named?.sameNumbers == true && named?.sameCode == false
              && PairRecord.nameEvidence(#"{"name": null}"#) == nil && PairRecord.nameEvidence(#"{"notes": []}"#) == nil)
        check("evidence: picture verdict", PairRecord.pictureVerdict(#"{"picture": "partial", "notes": []}"#) == "partial"
              && PairRecord.pictureVerdict(#"{"picture": null}"#) == nil && PairRecord.pictureVerdict(nil) == nil)
    }

    // MARK: Engine

    private static func engineReplies() {
        // The replies as lab/dupelim/cli.py prints them.
        let doctor = try? EngineReply.doctor(#"{"ok": false, "version": "0.2.0", "checks": [{"name": "ffmpeg", "ok": true, "detail": "ffmpeg version 9.0.2"}, {"name": "Library folder", "ok": false, "detail": "not reachable: /Volumes/x"}]}"#)
        check("doctor reply", doctor?.ok == false && doctor?.version == "0.2.0" && doctor?.checks.count == 2
              && doctor?.failed.map(\.name) == ["Library folder"] && doctor?.failed.first?.detail == "not reachable: /Volumes/x", "\(String(describing: doctor))")
        let healthy = try? EngineReply.doctor("a warning from a library\n" + #"{"ok": true, "version": "0.2.0", "checks": []}"# + "\n")
        check("doctor reply after a stray line", healthy?.ok == true && healthy?.failed.isEmpty == true)

        let status = try? EngineReply.status(#"{"engine_state": "running", "engine_pid": "4242", "engine_heartbeat": "1794330417.2", "engine_phase": "scan", "engine_phase_text": "Reading files up to 1 GB in full: 12 of 49 files", "engine_plan": "quick", "engine_max_size": "1000000000.0", "engine_workers": "3", "engine_until": "", "engine_started_at": "1794330400.1", "engine_stopped_at": "", "engine_message": "", "scan_state": "running", "root": "/lib", "match_updated_at": null, "running": true, "running_as": "pipeline", "files": {"done": 12, "pending": 37}, "version": "0.2.0"}"#)
        check("status reply", status?.running == true && status?.runningAs == "pipeline" && status?.state == "running" && status?.phase == "scan"
              && status?.phaseText == "Reading files up to 1 GB in full: 12 of 49 files" && status?.plan == "quick" && status?.message == nil
              && status?.files == ["done": 12, "pending": 37] && status?.root == "/lib", "\(String(describing: status))")
        let idle = try? EngineReply.status(#"{"engine_state": null, "running": false, "running_as": null, "files": {}, "version": "0.2.0"}"#)
        check("status reply of a database no pipeline has touched", idle?.running == false && idle?.state == nil && idle?.files.isEmpty == true)

        check("start reply", (try? EngineReply.start(#"{"started": true, "pid": 4242}"#)) == StartReply(started: true, pid: 4242, reason: nil))
        check("start refusal", (try? EngineReply.start(#"{"started": false, "reason": "the pipeline is already running (process 4242)"}"#))
              == StartReply(started: false, pid: nil, reason: "the pipeline is already running (process 4242)"))
        check("stop reply", (try? EngineReply.stop(#"{"stopping": true, "reason": "each step finishes the file it is working on"}"#))?.stopping == true
              && (try? EngineReply.stop(#"{"stopping": false, "reason": "nothing is running"}"#)) == StopReply(stopping: false, reason: "nothing is running"))
        check("match reply", (try? EngineReply.match(#"{"ran": true, "pid": 77, "reason": "started in the background; meta.match_updated_at changes when it has finished"}"#))?.pid == 77
              && (try? EngineReply.match(#"{"ran": false, "reason": "a matcher run is already in progress"}"#)) == MatchReply(ran: false, pid: nil, reason: "a matcher run is already in progress"))

        func fails(_ body: () throws -> Any) -> Bool {
            do { _ = try body(); return false } catch { return error is EngineReplyError }
        }
        check("reply: nothing printed is an error", fails { try EngineReply.start("") })
        check("reply: text that is not JSON is an error", fails { try EngineReply.doctor("Traceback (most recent call last):") })
        check("reply: a missing field is an error", fails { try EngineReply.stop(#"{"reason": "x"}"#) })
        check("reply: a number is not a yes", fails { try EngineReply.start(#"{"started": 1}"#) })

        check("banner: names the check that failed",
              EngineHealthBanner.describe(.checked(doctor!, at: Date()))?.title == "The engine reports a problem with Library folder."
              && EngineHealthBanner.describe(.checked(doctor!, at: Date()))?.lines == ["not reachable: /Volumes/x"])
        check("banner: a missing engine names the path", EngineHealthBanner.describe(.missing("/x/dupelim"))?.lines.first?.contains("/x/dupelim") == true)
        check("banner: nothing to say when all is well", EngineHealthBanner.describe(.checked(healthy!, at: Date())) == nil && EngineHealthBanner.describe(.unknown) == nil)
    }

    private static func engineCommands() {
        check("start: defaults", StartOptions().arguments == ["start", "--plan", "quick", "--max-size-mb", "1000", "--workers", "3"])
        var options = StartOptions(root: "/Volumes/Media/Videos", plan: .complete, maxSizeMB: 2500, workers: 9)
        options.until = (7, 5)
        check("start: folder, plan, limit, workers within 1 to 4, stop time",
              options.arguments == ["start", "--root", "/Volumes/Media/Videos", "--plan", "complete", "--max-size-mb", "2500", "--workers", "4", "--until", "07:05"],
              "\(options.arguments)")
        check("plans: an explanation each", ScanPlan.allCases.allSatisfy { $0.explanation.count > 20 } && ScanPlan.quick.explanation != ScanPlan.complete.explanation)

        // The engine and the app must look at the same database.
        let base = ["DUPELIM_DATA": "/somewhere/else", "PATH": "/usr/bin:/bin"]
        let live = EngineInvocation.environment(databasePath: AppArguments.defaultDatabasePath, base: base)
        check("environment: the default database needs no DUPELIM_DATA, and a stray one is taken out", live["DUPELIM_DATA"] == nil)
        let other = EngineInvocation.environment(databasePath: "/tmp/testlib/data/library.sqlite", base: base)
        check("environment: another database's folder is passed as DUPELIM_DATA", other["DUPELIM_DATA"] == "/tmp/testlib/data")
        check("environment: Homebrew is on the PATH", other["PATH"]?.hasPrefix("/usr/bin:/bin") == true && other["PATH"]?.contains("/opt/homebrew/bin") == true)
        check("engine: default location", EngineLocation.defaultPath.hasSuffix("/Library/Application Support/\(AppFolder.name)/engine/bin/dupelim"))
        check("app folder: Twinframe on a new Mac", AppFolder.choose(in: "/s", exists: { _ in false }) == "Twinframe")
        check("app folder: the earlier DupEliminator folder is kept when it is the only one",
              AppFolder.choose(in: "/s", exists: { $0 == "/s/DupEliminator" }) == "DupEliminator")
        check("app folder: Twinframe when both exist", AppFolder.choose(in: "/s", exists: { _ in true }) == "Twinframe")

        MainActor.assumeIsolated {
            let live = EngineController(databasePath: AppArguments.defaultDatabasePath, readOnly: false, persistsSettings: false)
            check("engine: the installed one by default", live.enginePath == EngineLocation.defaultPath && live.availability == .available)
            let flagged = EngineController(databasePath: "/tmp/data/library.sqlite", readOnly: false, flagPath: "/x/bin/dupelim", persistsSettings: false)
            flagged.setEnginePath("/from/settings/dupelim")
            check("engine: --engine outranks the setting", flagged.enginePath == "/x/bin/dupelim" && flagged.pathIsFromFlag
                  && flagged.invocation(["doctor"]).environment["DUPELIM_DATA"] == "/tmp/data" && flagged.invocation(["doctor"]).arguments == ["doctor"])
            let set = EngineController(databasePath: "/tmp/data/library.sqlite", readOnly: false, persistsSettings: false)
            set.setEnginePath("/from/settings/dupelim")
            check("engine: the path from Settings", set.enginePath == "/from/settings/dupelim")
            let readOnly = EngineController(databasePath: "/tmp/data/library.sqlite", readOnly: true, persistsSettings: false)
            check("engine: no command with --read-only", !readOnly.canRun && readOnly.availability == .readOnly)
            let foreign = EngineController(databasePath: "/tmp/fixtures/synthetic.sqlite", readOnly: false, persistsSettings: false)
            check("engine: no command for a database the engine would not open", !foreign.canRun && foreign.availability == .foreignDatabase("synthetic.sqlite"))
        }
    }

    private static func engineState() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func activity(_ meta: [String: String], alive: Bool = true, stop: Bool = false) -> EngineActivity {
            EngineActivity.from(meta: meta, now: now, processAlive: { _ in alive }, stopRequested: stop)
        }
        func beat(_ age: Double) -> String { String(now.timeIntervalSince1970 - age) }
        check("state: nothing recorded is idle", activity([:]).state == .idle && !activity([:]).isActive)
        var running = activity(["engine_state": "running", "engine_heartbeat": beat(10), "engine_phase": "scan",
                                "engine_phase_text": "Reading files up to 1 GB in full: 12 of 49 files", "engine_plan": "quick",
                                "engine_workers": "3", "engine_max_size": "1000000000.0", "engine_until": "", "engine_started_at": beat(600),
                                "scan_state": "running"])
        check("state: running with a fresh heartbeat", running.state == .running && !running.external
              && running.phaseText == "Reading files up to 1 GB in full: 12 of 49 files" && running.plan == "quick" && running.workers == 3
              && running.maxSize == 1_000_000_000 && running.until == nil && running.startedAt != nil, "\(running)")
        check("state: a heartbeat of 89 s still counts", activity(["engine_state": "running", "engine_heartbeat": beat(89)]).state == .running)
        check("state: a heartbeat of 91 s does not", activity(["engine_state": "running", "engine_heartbeat": beat(91)]).state == .idle)
        check("state: stopping", activity(["engine_state": "stopping", "engine_heartbeat": beat(5)]).state == .stopping)
        check("state: idle with a fresh heartbeat is idle", activity(["engine_state": "idle", "engine_heartbeat": beat(5)]).state == .idle)
        running = activity(["engine_state": "running", "engine_heartbeat": beat(5), "engine_until": String(now.timeIntervalSince1970 + 3600)])
        check("state: the stop time", running.until == Date(timeIntervalSince1970: now.timeIntervalSince1970 + 3600))

        // The plan as steps (engine_progress): a run that began 600 s ago and wrote its plan 4 s ago.
        let started = now.timeIntervalSince1970 - 600
        let planJSON = """
        {"plan": "quick", "started_at": \(started), "updated_at": \(now.timeIntervalSince1970 - 4), "ended_at": null, "message": null,
         "left": 1500.0, "open": false, "steps": [
          {"key": "inventory", "title": "List the library folder", "state": "done", "started_at": \(started), "ended_at": \(started + 200),
           "note": "17995 video files listed; 12 new", "done": 17995, "total": null, "unit": "files", "left": null},
          {"key": "scan", "title": "Read files up to 1 GB in full", "state": "running", "started_at": \(started + 200), "ended_at": null,
           "note": "3 of 12 files, 1.0 GB of 4.0 GB", "done": 1000000000, "total": 4000000000, "unit": "bytes", "left": 300.0},
          {"key": "sample", "title": "Sample files larger than 1 GB at three points", "state": "skipped", "started_at": null, "ended_at": null,
           "note": "No large file is waiting to be sampled", "done": null, "total": null, "unit": null, "left": null},
          {"key": "match", "title": "Match what has been analysed", "state": "pending", "started_at": null, "ended_at": null,
           "note": "", "done": null, "total": null, "unit": null, "left": 1200.0}]}
        """
        let withPlan = activity(["engine_state": "running", "engine_heartbeat": beat(3), "engine_started_at": String(started), "engine_progress": planJSON])
        let plan = withPlan.runningSteps
        check("steps: the plan is read", plan?.steps.count == 4 && plan?.plan == "quick" && plan?.open == false && plan?.steps[1].state == .running
              && plan?.steps[2].state == .skipped && plan?.steps[3].left == 1200 && plan?.steps[0].total == nil && plan?.steps[0].duration == 200
              && plan?.steps[1].note == "3 of 12 files, 1.0 GB of 4.0 GB", "\(String(describing: plan))")
        check("steps: which step it is at", plan?.position == "Step 2 of 4" && plan?.current?.key == "scan")
        check("steps: the running step's progress by its own measure", close(plan?.steps[1].fraction(now: now), 0.25))
        check("steps: the time left, less the seconds since the engine wrote it", close(plan?.left(now: now), 1496)
              && plan?.timeLeftText(now: now) == "About 25 min left", "\(String(describing: plan?.timeLeftText(now: now)))")
        check("steps: the whole run by time", close(plan?.fraction(now: now), 600.0 / (600 + 1496)))
        var open = plan
        open?.open = true
        check("steps: with a step that has no estimate, the time left is a lower bound, and no bar is drawn for the run",
              open?.timeLeftText(now: now) == "At least 25 min left" && open?.fraction(now: now) == nil)
        if var timed = plan?.steps[1] {
            timed.done = nil
            timed.total = nil
            check("steps: a step without a measure of its own goes by time", close(timed.fraction(now: now), 400.0 / 700.0))
            timed.left = nil
            check("steps: neither measure nor estimate: no fraction", timed.fraction(now: now) == nil)
        }
        check("steps: what is not a plan is not shown", ScanSteps.parse(nil) == nil && ScanSteps.parse("{}") == nil && ScanSteps.parse("not json") == nil
              && ScanSteps.parse(#"{"steps": []}"#) == nil)
        let stale = activity(["engine_state": "running", "engine_heartbeat": beat(3), "engine_started_at": beat(2), "engine_progress": planJSON])
        check("steps: the plan of the run before is not shown as the running one", stale.runningSteps == nil && stale.steps != nil)
        let ended = planJSON.replacingOccurrences(of: #""ended_at": null, "message": null"#,
                                                  with: "\"ended_at\": \(now.timeIntervalSince1970), \"message\": \"finished\"")
        let idle = activity(["engine_state": "idle", "engine_progress": ended])
        check("steps: after the run the plan stays, as the last scan", idle.runningSteps == nil && idle.steps?.message == "finished"
              && idle.steps.flatMap(ScanStepsPanel.outcome)?.hasPrefix("finished ") == true && idle.steps?.fraction(now: now) == 1,
              "\(String(describing: idle.steps.flatMap(ScanStepsPanel.outcome)))")

        // A scan started outside the app writes only the scan_* keys.
        let external = activity(["scan_state": "running", "scan_workers": "3", "scan_started_at": beat(100), "scan_max_size": "1000000000.0"])
        check("state: a scan started outside the app is running", external.state == .running && external.external && external.workers == 3 && external.phaseText == nil)
        check("state: with its process alive", activity(["scan_state": "running", "scan_pid": "4242"], alive: true).state == .running)
        check("state: not when its process is gone", activity(["scan_state": "running", "scan_pid": "4242"], alive: false).state == .idle)
        check("state: an outside scan asked to stop is stopping", activity(["scan_state": "running"], stop: true).state == .stopping)
        check("state: scan stopped", activity(["scan_state": "stopped"]).state == .idle)
        let orphan = activity(["engine_state": "running", "engine_heartbeat": beat(500), "scan_state": "running", "scan_pid": "4242"], alive: true)
        check("state: a killed pipeline's reading step that still runs counts as an outside scan", orphan.state == .running && orphan.external)
        let finished = activity(["engine_state": "idle", "engine_message": "finished", "engine_stopped_at": beat(60), "scan_state": "stopped"])
        check("state: how the last run ended", finished.message == "finished" && !finished.lastRunFailed && finished.stoppedAt != nil)
        check("state: an error is told apart", activity(["engine_state": "idle", "engine_message": "error: RuntimeError: the library folder is not reachable"]).lastRunFailed)
        check("state: this process is alive, process 0 is not", EngineActivity.processAlive(getpid()) && !EngineActivity.processAlive(0))
    }

    // MARK: Keys

    private static func keys() {
        check("keys: arrows and space by their key codes",
              KeyCommand.Key(keyCode: 123, characters: "\u{F702}") == .left && KeyCommand.Key(keyCode: 124, characters: nil) == .right
              && KeyCommand.Key(keyCode: 126, characters: nil) == .up && KeyCommand.Key(keyCode: 125, characters: nil) == .down
              && KeyCommand.Key(keyCode: 49, characters: " ") == .space)
        check("keys: letters whatever the shift state", KeyCommand.Key(keyCode: 1, characters: "S") == .character("s")
              && KeyCommand.Key(keyCode: 2, characters: "d") == .character("d") && KeyCommand.Key(keyCode: 36, characters: "\r") == nil)
        check("keys: the names a smoke test presses", ["s", "d", "left", "right", "up", "down", "space"].compactMap { KeyCommand.Key(name: $0) }.count == 7
              && KeyCommand.Key(name: "right")?.keyCode == 124 && KeyCommand.Key(name: "nonsense") == nil
              && KeyCommand.Key(keyCode: KeyCommand.Key.character("s").keyCode, characters: KeyCommand.Key.character("s").characters) == .character("s"))
    }

    // MARK: Player

    private static func playbackMap() {
        func map(_ pieces: [(Double, Double, Double, Double)], markers: [Double] = []) -> PlaybackMap {
            PlaybackMap(map: TimeMap(pieces: pieces.map { MapPiece(r0: $0.0, r1: $0.1, m0: $0.2, m1: $0.3, ber: nil) }, source: .segments), markers: markers)
        }
        // The reference holds the other file from 100 s on.
        let offset = map([(100, 300, 0, 200)], markers: [110, 200, 290, 400])
        check("player: the scrubber covers the matched range", offset.range == 100...300 && offset.length == 200 && offset.markers == [110, 200, 290])
        check("player: a moment inside the match", offset.position(at: 150) == .playing(time: 50, rate: 1))
        check("player: before the match the other file waits at its start", offset.position(at: 50) == .waiting(time: 0, resumeAt: 100))
        check("player: after the match it rests at its end", offset.position(at: 301) == .ended(time: 200))
        check("player: positions are kept inside the range", offset.clamp(50) == 100 && offset.clamp(999) == 300 && offset.clamp(150) == 150)
        check("player: 5 s steps stop at the ends", offset.stepped(from: 298, by: 5) == 300 && offset.stepped(from: 102, by: -5) == 100 && offset.stepped(from: 150, by: 5) == 155)
        check("player: back from the other file's time", offset.referenceTime(forMember: 50) == 150 && offset.referenceTime(forMember: 250) == nil)
        check("player: next and previous sampled frame",
              offset.marker(after: 110) == 200 && offset.marker(after: 100) == 110 && offset.marker(after: 290) == nil
              && offset.marker(before: 202) == 200 && offset.marker(before: 200.5) == 110 && offset.marker(before: 105) == nil)

        // The second file plays the same content 25/24 faster.
        let speed = map([(0, 2400, 0, 2304)])
        check("player: a speed difference sets the other file's rate", speed.position(at: 1200) == .playing(time: 1152, rate: 0.96))

        // The second file lacks the reference's 600...900.
        let cut = map([(0, 600, 0, 600), (900, 1500, 600, 1200)])
        check("player: in a cut the other file waits where it goes on", cut.position(at: 700) == .waiting(time: 600, resumeAt: 900))
        check("player: after the cut", cut.position(at: 1000) == .playing(time: 700, rate: 1) && cut.range == 0...1500)

        check("player: 0.15 s of drift is tolerated", PlaybackMap.correction(memberTime: 50.15, expected: .playing(time: 50, rate: 1)) == nil
              && PlaybackMap.correction(memberTime: 49.9, expected: .playing(time: 50, rate: 1)) == nil)
        check("player: more drift is corrected to the mapped time", PlaybackMap.correction(memberTime: 50.2, expected: .playing(time: 50, rate: 1)) == 50
              && PlaybackMap.correction(memberTime: 49.7, expected: .playing(time: 50, rate: 1)) == 50
              && PlaybackMap.correction(memberTime: 3, expected: .waiting(time: 600, resumeAt: 900)) == 600)
        check("player: no map at all", map([]).isEmpty && map([]).position(at: 5) == .ended(time: 0))

        // What a Compare window is opened with.
        func member(_ id: Int64, _ duration: Double) -> GroupMember {
            var file = FileRecord.placeholder(id: id, name: "file \(id).mp4")
            file.duration = duration
            return GroupMember(file: file, role: nil, rank: nil, qualityScore: nil, note: nil, frames: nil)
        }
        let aligned = CompareRequest(reference: member(1, 400), member: member(2, 200), letters: ("A", "B"),
                                     map: TimeMap(pieces: [MapPiece(r0: 100, r1: 300, m0: 0, m1: 200, ber: 0.02)], source: .segments), markers: [50, 150, 250])
        check("compare: the pair's time map and the markers inside it",
              aligned.aligned && aligned.pieces == [CompareRequest.Piece(r0: 100, r1: 300, m0: 0, m1: 200)] && aligned.markers == [150, 250]
              && aligned.reference.letter == "A" && aligned.member.duration == 200 && PlaybackMap(map: aligned.map).position(at: 150) == .playing(time: 50, rate: 1))
        let unaligned = CompareRequest(reference: member(1, 400), member: member(2, 200), letters: ("A", "B"), map: .none, markers: [])
        check("compare: without a map both start together for the shorter one's length",
              !unaligned.aligned && unaligned.pieces == [CompareRequest.Piece(r0: 0, r1: 200, m0: 0, m1: 200)])
        check("time: tenths of a second", Fmt.playerTime(83.44) == "1:23.4" && Fmt.playerTime(3723.96) == "1:02:04.0" && Fmt.playerTime(0) == "0:00.0")
    }

    private static func previewClips() {
        let window = PreviewWindow.around(100, fileDuration: 1000)
        check("preview: 60 s on a 30 s grid, starting before the moment", window == PreviewWindow(start: 90, duration: 60) && window.end == 150)
        check("preview: which moments a clip holds", window.contains(100) && window.contains(90) && !window.contains(149.9) && !window.contains(89) && !window.contains(151))
        check("preview: clip time and file time", window.clipTime(forFile: 100) == 10 && window.fileTime(forClip: 10) == 100 && window.clipTime(forFile: 80) == 0)
        check("preview: the start of the file", PreviewWindow.around(5, fileDuration: 1000).start == 0 && PreviewWindow.around(0, fileDuration: nil) == PreviewWindow(start: 0, duration: 60))
        check("preview: the clip that follows", window.next(fileDuration: 1000) == PreviewWindow(start: 120, duration: 60))
        let last = PreviewWindow.around(95, fileDuration: 100)
        check("preview: the last clip runs to the end of the file", last == PreviewWindow(start: 60, duration: 40, isLast: true)
              && last.contains(99.95) && last.next(fileDuration: 100) == nil)
        let short = PreviewWindow.around(20, fileDuration: 25)
        check("preview: a file shorter than one clip", short == PreviewWindow(start: 0, duration: 25, isLast: true))
        check("preview: no length known", PreviewWindow.around(100, fileDuration: nil) == PreviewWindow(start: 90, duration: 60))

        let arguments = PreviewCache.arguments(input: "/lib/a.mkv", output: "/cache/x.part.mp4", window: window)
        func value(after flag: String) -> String? { arguments.firstIndex(of: flag).map { arguments[$0 + 1] } }
        check("preview: what ffmpeg is asked for",
              value(after: "-ss") == "90.000" && value(after: "-t") == "60.000" && value(after: "-i") == "/lib/a.mkv"
              && value(after: "-c:v") == "h264_videotoolbox" && value(after: "-c:a") == "aac" && (value(after: "-vf") ?? "").contains("540")
              && arguments.last == "/cache/x.part.mp4" && arguments.firstIndex(of: "-ss")! < arguments.firstIndex(of: "-i")!, "\(arguments)")
        let key = PreviewCache.key(path: "/lib/a.mkv", size: 10, modified: 5, window: window)
        check("preview: one name per file and stretch",
              key == PreviewCache.key(path: "/lib/a.mkv", size: 10, modified: 5, window: window) && key.count == 32
              && key != PreviewCache.key(path: "/lib/a.mkv", size: 10, modified: 5, window: PreviewWindow(start: 120, duration: 60))
              && key != PreviewCache.key(path: "/lib/a.mkv", size: 11, modified: 5, window: window))

        func entry(_ name: String, _ megabytes: Int64, age: Double) -> PreviewCache.Entry {
            PreviewCache.Entry(url: URL(fileURLWithPath: "/cache/\(name).mp4"), size: megabytes * 1_000_000, modified: Date(timeIntervalSince1970: 1_000_000 - age))
        }
        let entries = [entry("old", 20, age: 300), entry("newest", 20, age: 1), entry("middle", 20, age: 100), entry("oldest", 20, age: 900)]
        check("cache: within the limits nothing goes", PreviewCache.evictions(entries, maxBytes: 100_000_000, maxFiles: 10).isEmpty)
        check("cache: the oldest go when the size limit is passed",
              PreviewCache.evictions(entries, maxBytes: 45_000_000, maxFiles: 10).map(\.lastPathComponent) == ["old.mp4", "oldest.mp4"])
        check("cache: the oldest go when there are too many", PreviewCache.evictions(entries, maxBytes: 1_000_000_000, maxFiles: 3).map(\.lastPathComponent) == ["oldest.mp4"])
        check("cache: the clip in use always stays, and counts towards the limit",
              PreviewCache.evictions(entries, maxBytes: 45_000_000, maxFiles: 10, keeping: URL(fileURLWithPath: "/cache/oldest.mp4")).map(\.lastPathComponent) == ["middle.mp4", "old.mp4"]
              && PreviewCache.evictions(entries, maxBytes: 5_000_000, maxFiles: 10, keeping: URL(fileURLWithPath: "/cache/oldest.mp4")).count == 3)
        let folder = PreviewCache().directory.path
        check("cache: in the user's Caches folder", folder.hasSuffix("/Library/Caches/Twinframe/previews"), folder)

        // The same on disk: four clips of a megabyte each in a folder that may hold two and a half.
        let directory = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("twinframe-selftest-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = PreviewCache(directory: directory)
        cache.maxBytes = 2_500_000
        for (index, name) in ["a", "b", "c", "d"].enumerated() {
            let url = directory.appendingPathComponent("\(name).mp4")
            try? Data(count: 1_000_000).write(to: url)
            try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: Double(index - 10) * 60)], ofItemAtPath: url.path)
        }
        // An unfinished clip left by a run that was cut short, and a file that is not a clip.
        let stale = directory.appendingPathComponent("e.part.mp4")
        try? Data(count: 10).write(to: stale)
        try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: stale.path)
        try? Data(count: 10).write(to: directory.appendingPathComponent("notes.txt"))
        cache.trim(keeping: directory.appendingPathComponent("a.mp4"))
        let left = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
        check("cache: trimmed on disk to its limit, oldest first, the clip in use kept, other files left alone", left == ["a.mp4", "d.mp4", "notes.txt"], "\(left)")
    }
}
