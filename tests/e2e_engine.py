#!/usr/bin/env python3
"""End to end on the LOCAL test library: the app drives the real engine (lab/bin/dupelim): doctor,
start, the running state and phase in the app's model, stop, idle, start again to the end.

Every engine command is run by the app, which sets DUPELIM_DATA to the test data folder itself; this
script removes the variable from the environment first, and checks what the app would pass.

Usage: e2e_engine.py [snapshot directory]
"""
import os
import stat as stat_module
import subprocess
import sys
import time

from e2e_common import *  # noqa: F401,F403

guard()
SHOTS = sys.argv[1] if len(sys.argv) > 1 else None


def meta(key):
    return one("SELECT value FROM meta WHERE key = ?", (key,))


def raw(*args):
    """The app with another engine path than the real one."""
    env = dict(os.environ)
    env.pop("DUPELIM_DATA", None)
    p = subprocess.run([BIN, "--db", DB, "--run", *args], capture_output=True, text=True, env=env, timeout=300)
    return p.returncode, json.loads(p.stdout)


state = app("state")
check("the app runs the engine it was given, on the test data folder",
      state["engine_path"] == ENGINE and state["engine_environment_DUPELIM_DATA"] == DATA and state["engine_available"] == "available")
check("idle to start with", state["engine"]["state"] == "idle" and not os.path.exists(DATA + "/STOP"))

# ---- doctor -------------------------------------------------------------------------------------------
doctor = app("engine-doctor")
check("doctor: everything in place, and the app shows no banner", doctor["ok"] and doctor["banner"] is None and doctor["version"]
      and {c["name"] for c in doctor["checks"]} >= {"ffmpeg", "ffprobe", "Chromaprint", "Data folder", "Database", "Library folder"}, str(doctor)[:300])
check("doctor: it looked at the test data, not the live data", any(c["name"] == "Data folder" and DATA in c["detail"] for c in doctor["checks"])
      and any(c["name"] == "Library folder" and c["detail"] == LIB for c in doctor["checks"]))
code, missing = raw("engine-doctor", "--engine", SCRATCH + "/no-such-engine/bin/dupelim")
check("doctor: a missing engine gives a banner that names the path", code == 1 and "no-such-engine" in missing.get("missing", "")
      and "not installed" in missing["banner"]["title"] and any("no-such-engine" in line for line in missing["banner"]["lines"]), str(missing))
FAKE = SCRATCH + "/fake-engine"
os.makedirs(FAKE, exist_ok=True)
with open(FAKE + "/dupelim", "w") as f:
    f.write("#!/bin/sh\n# Stands in for an engine whose self-check fails; only for this check.\n"
            "echo '{\"ok\": false, \"version\": \"0.2.0\", \"checks\": [{\"name\": \"ffmpeg\", \"ok\": true, \"detail\": \"ffmpeg version 9\"}, "
            "{\"name\": \"Embedding model\", \"ok\": false, \"detail\": \"missing: /models/sscd.pt\"}]}'\nexit 1\n")
os.chmod(FAKE + "/dupelim", os.stat(FAKE + "/dupelim").st_mode | stat_module.S_IXUSR)
code, failing = raw("engine-doctor", "--engine", FAKE + "/dupelim")
check("doctor: a failed check gives a banner that names it", code == 1 and failing.get("ok") is False
      and failing["banner"]["title"] == "The engine reports a problem with Embedding model." and failing["banner"]["lines"] == ["missing: /models/sscd.pt"], str(failing))
with open(FAKE + "/dupelim", "w") as f:
    f.write("#!/bin/sh\necho 'Traceback (most recent call last):' >&2\necho 'ModuleNotFoundError: No module named dupelim' >&2\nexit 1\n")
code, broken = raw("engine-doctor", "--engine", FAKE + "/dupelim")
check("doctor: an engine that prints no JSON is reported with what it said", code == 1 and "ModuleNotFoundError" in broken.get("failed", ""), str(broken))
if SHOTS:
    snapshot(SHOTS + "/idle", "overview,start-scan-sheet,settings")
    env = dict(os.environ)
    env.pop("DUPELIM_DATA", None)
    subprocess.run([BIN, "--db", DB, "--engine", SCRATCH + "/no-such-engine/bin/dupelim", "--snapshot", SHOTS + "/missing", "--blur-thumbnails", "--only", "overview,settings"],
                   capture_output=True, env=env, timeout=300)
    with open(FAKE + "/dupelim", "w") as f:
        f.write("#!/bin/sh\necho '{\"ok\": false, \"version\": \"0.2.0\", \"checks\": [{\"name\": \"ffmpeg\", \"ok\": true, \"detail\": \"ffmpeg version 9\"}, "
                "{\"name\": \"Embedding model\", \"ok\": false, \"detail\": \"missing: /models/sscd.pt\"}, "
                "{\"name\": \"Library folder\", \"ok\": false, \"detail\": \"not reachable: /Volumes/Media/Videos\"}]}'\nexit 1\n")
    subprocess.run([BIN, "--db", DB, "--engine", FAKE + "/dupelim", "--snapshot", SHOTS + "/failing", "--blur-thumbnails", "--only", "overview,settings"],
                   capture_output=True, env=env, timeout=300)

status = app("engine-status")
check("status: nothing running", status["running"] is False and status["files"].get("done") == 49)

# ---- work for the pipeline: thirty new files --------------------------------------------------------------
# Fifteen byte-identical copies, and fifteen files that hold their source six times over (made by stream copy,
# so in seconds): enough reading that the stop below lands while files are still waiting.
os.makedirs(LIB + "/Delta", exist_ok=True)
sources = sorted(name for name in os.listdir(LIB + "/Alpha") if name.endswith(".mp4"))[:15]
for name in sources:
    subprocess.run(["cp", "-c", f"{LIB}/Alpha/{name}", f"{LIB}/Delta/new1_{name}"], check=True)
    listing = f"{SCRATCH}/concat.txt"
    with open(listing, "w") as f:
        f.write("".join(f"file '{LIB}/Alpha/{name}'\n" for _ in range(6)))
    subprocess.run(["ffmpeg", "-nostdin", "-loglevel", "error", "-y", "-f", "concat", "-safe", "0", "-i", listing, "-c", "copy",
                    f"{LIB}/Delta/new2_{name}"], check=True)
new_files = 2 * len(sources)

# ---- start ----------------------------------------------------------------------------------------------
started = app("engine-start", "--plan", "quick", "--max-size-mb", 1000, "--workers", 1)
check("start: the pipeline started", started["started"] and started["refusal"] is None
      and started["arguments"] == ["start", "--plan", "quick", "--max-size-mb", "1000", "--workers", "1"], str(started))
check("start: the app's model says running at once", started["model"]["state"] == "running" and started["model"]["external"] is False, str(started["model"]))
check("start: the engine recorded what it was given", meta("engine_state") == "running" and meta("engine_plan") == "quick" and meta("engine_workers") == "1")
code, again = raw("engine-start", "--engine", ENGINE)
check("start: a second start is refused, with the engine's reason", code == 1 and again["started"] is False and "already running" in (again["refusal"] or ""), str(again))
if SHOTS:
    snapshot(SHOTS + "/running", "overview")
watch = app("engine-watch", "--seconds", 14)
running = [c for c in watch["changes"] if c["state"] == "running"]
check("running: the state and the phase text reach the app's model", running and all(c.get("phase_text") for c in running), str(watch["changes"])[:400])
check("running: the phases are the engine's", {c.get("phase") for c in running} <= {"inventory", "scan", "sample", "match", "confirm", "scan_all", "finish"}, str({c.get("phase") for c in running}))
check("running: the app shows which step the scan is at", any(str(c.get("step", "")).startswith("Step ") and "running" in c.get("step_states", []) for c in running),
      str([c.get("step") for c in running])[:300])
status = app("engine-status")
check("status: the engine agrees", status["running"] is True and status["running_as"] == "pipeline" and status["model"]["state"] == "running")

# ---- stop -----------------------------------------------------------------------------------------------
stopped = app("engine-stop")
check("stop: the engine was asked to stop", stopped["stop_requested"] and stopped["refusal"] is None and stopped["model"]["state"] in ("stopping", "running"), str(stopped))
watch = app("engine-watch", "--seconds", 180)
states = [c["state"] for c in watch["changes"]]
check("stop: stopping, then idle", "stopping" in states and states[-1] == "idle" and watch["final"]["state"] == "idle", str(states))
check("stop: the engine says why it ended", watch["final"].get("message") == "stopped on request" and meta("engine_state") == "idle"
      and not os.path.exists(DATA + "/STOP"), str(watch["final"]))
done_after_stop = one("SELECT COUNT(*) FROM files WHERE status = 'done'")
check("stop: it ended before the work was done", one("SELECT COUNT(*) FROM files") == 49 + new_files and done_after_stop < 49 + new_files, f"{done_after_stop} done")
code, nothing = raw("engine-stop", "--engine", ENGINE)
check("stop: with nothing running, the engine's reason is shown", code == 1 and "nothing is running" in (nothing["refusal"] or "").lower(), str(nothing))
if SHOTS:
    snapshot(SHOTS + "/stopped", "overview")

# ---- start again: it resumes and finishes -----------------------------------------------------------------
started = app("engine-start", "--plan", "quick", "--workers", 3)
check("start again: accepted", started["started"], str(started))
watch = app("engine-watch", "--seconds", 900)
phases = [c.get("phase") for c in watch["changes"] if c["state"] == "running"]
check("second run: it went on to the end", watch["final"]["state"] == "idle" and watch["final"].get("message") == "finished", str(watch["final"]))
check("second run: reading and matching were seen", {"scan", "match"} <= set(phases), str(phases))
plan = json.loads(meta("engine_progress"))
check("second run: the plan was published step by step, and is over",
      [s["key"] for s in plan["steps"]][:4] == ["inventory", "scan", "sample", "match"] and plan["message"] == "finished" and plan["left"] == 0
      and all(s["state"] in ("done", "skipped") for s in plan["steps"]) and plan["steps"][1]["state"] == "done", str(plan)[:400])
check("second run: every file is analysed", one("SELECT COUNT(*) FROM files WHERE status = 'done'") == 49 + new_files)
state = app("state")
check("after the run: the plan stays as the last scan, every step done or not needed", str(state["engine"].get("last_scan", "")).startswith("finished ")
      and state["engine"].get("last_scan_steps") and set(state["engine"]["last_scan_steps"]) <= {"done", "skipped"}, str(state["engine"])[:300])
check("after the run: the app shows the new files and their groups", state["files"] == 49 + new_files and state["engine"]["state"] == "idle"
      and one("SELECT COUNT(*) FROM groups WHERE kind = 'identical'") >= 1, str(state)[:300])
check("the log has the engine's own start and stop events", one("SELECT COUNT(*) FROM run_log WHERE event = 'engine_start'") == 2
      and one("SELECT COUNT(*) FROM run_log WHERE event = 'engine_stop'") == 2)
if SHOTS:
    snapshot(SHOTS + "/finished", "overview,activity")
finish("engine control end to end")