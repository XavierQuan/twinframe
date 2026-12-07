#!/usr/bin/env python3
"""The engine alone, on the LOCAL test library: a matching pass runs only when its inputs have changed, and the
pipeline publishes its plan as steps with progress and the time still needed (engine_progress).

Every engine command gets DUPELIM_DATA set to the test data folder here; guard() refuses anything else.

Usage: engine_passes.py            (after tests/make_testlib.sh; about three minutes)
"""
import os
import subprocess
import threading
import time

from e2e_common import *  # noqa: F401,F403

guard()
ENV = dict(os.environ, DUPELIM_DATA=DATA)
assert all(os.path.realpath(ENV["DUPELIM_DATA"]) != os.path.realpath(live) for live in LIVES)


def meta(key):
    return one("SELECT value FROM meta WHERE key = ?", (key,))


def passes():
    return one("SELECT COUNT(*) FROM run_log WHERE event = 'match'")


def progress():
    text = meta("engine_progress")
    return json.loads(text) if text else None


class Watch(threading.Thread):
    """Reads engine_progress twice a second while the pipeline runs, and keeps what it saw."""

    def __init__(self):
        super().__init__(daemon=True)
        self.seen, self.on = [], True

    def run(self):
        last = None
        while self.on:
            try:
                doc = progress()
            except Exception:  # noqa: BLE001  (the database may be busy for a moment)
                doc = None
            if doc and doc.get("updated_at") != last:
                last = doc.get("updated_at")
                self.seen.append(doc)
            time.sleep(0.5)


def run(*args):
    """The pipeline in the foreground, to its end. Returns (exit status, the progress documents seen)."""
    watch = Watch()
    watch.start()
    p = subprocess.run([ENGINE, "run", "--plan", "quick", "--workers", "3", *args], env=ENV, capture_output=True, text=True, timeout=1800)
    watch.on = False
    watch.join()
    final = progress()
    if final:
        watch.seen.append(final)
    # the first thing the watcher sees is the plan of the run before this one
    return p.returncode, [d for d in watch.seen if final and d["started_at"] == final["started_at"]]


ORDER = {"pending": 0, "running": 1, "done": 2, "skipped": 2, "stopped": 2}


def well_formed(docs):
    """Problems in a series of progress documents; empty when they are consistent."""
    problems = []
    before = {}
    for doc in docs:
        steps = doc["steps"]
        if sum(s["state"] == "running" for s in steps) > 1:
            problems.append("two steps running at once")
        if doc["left"] < 0 or not isinstance(doc["open"], bool):
            problems.append(f"left {doc['left']} open {doc['open']}")
        for i, s in enumerate(steps):
            key = (s["key"], s["title"])
            if ORDER[s["state"]] < before.get(key, 0):
                problems.append(f"{s['title']} went back to {s['state']}")
            before[key] = max(before.get(key, 0), ORDER[s["state"]])
            if s["left"] is not None and s["left"] < 0:
                problems.append(f"{s['title']}: negative time left")
            if s["total"] is not None and s["done"] is not None and not 0 <= s["done"] <= s["total"]:
                problems.append(f"{s['title']}: {s['done']} of {s['total']}")
            if s["state"] in ("done", "stopped") and not (s["started_at"] and s["ended_at"] and s["ended_at"] >= s["started_at"]):
                problems.append(f"{s['title']}: finished without times")
            if s["state"] == "pending" and (s["started_at"] or s["ended_at"]):
                problems.append(f"{s['title']}: pending with times")
        # a step runs only when the steps before it are over
        states = [s["state"] for s in steps]
        if "running" in states and any(x == "pending" for x in states[:states.index("running")]):
            problems.append("a step runs while an earlier one waits")
    return sorted(set(problems))


def states(doc):
    return [(s["key"], s["state"]) for s in doc["steps"]]


# ---- 1. nothing has changed: no pass at all ---------------------------------------------------------------
check("make.sh left the matcher's inputs recorded", meta("match_inputs") and meta("match_seconds"), str(meta("match_inputs")))
n0 = passes()
code, docs = run()
final = docs[-1]
check("unchanged library: the run finished", code == 0 and meta("engine_message") == "finished" and meta("engine_state") == "idle", f"{code} {meta('engine_message')}")
check("unchanged library: no matching pass was run", passes() == n0, f"{passes() - n0} passes")
check("unchanged library: the steps say what happened",
      states(final) == [("inventory", "done"), ("scan", "skipped"), ("sample", "skipped"), ("match", "done"), ("confirm", "skipped"), ("match", "skipped")],
      str(states(final)))
check("unchanged library: the matching step says nothing had changed", "Nothing had changed" in final["steps"][3]["note"], final["steps"][3]["note"])
check("the finished plan has an end, a message, and nothing left", final["ended_at"] and final["message"] == "finished" and final["left"] == 0 and final["open"] is False,
      str({k: final[k] for k in ("ended_at", "message", "left", "open")}))
check("the progress documents are consistent", not well_formed(docs), str(well_formed(docs)))
check("the listing step ends with the engine's summary", "49 video files listed" in final["steps"][0]["note"], final["steps"][0]["note"])
status = json.loads(subprocess.run([ENGINE, "status"], env=ENV, capture_output=True, text=True, timeout=60).stdout)
check("dupelim status carries the plan", status["version"] == open(REPO + "/lab/dupelim/config.py").read().split('VERSION = "')[1].split('"')[0] and status["progress"] and len(status["progress"]["steps"]) == 6, str(status.get("version")))

# ---- 2. a verdict changes the inputs: exactly one pass ------------------------------------------------------
pair = rows("SELECT a, b FROM pairs WHERE confidence >= 0.5 AND confidence < 0.7 AND exact = 0 ORDER BY a, b LIMIT 1")[0]
setup_write("INSERT OR REPLACE INTO verdicts(a, b, verdict, decided_at) VALUES(?, ?, 'different', ?)", (pair[0], pair[1], time.time()))
n1 = passes()
code, docs = run()
final = docs[-1]
check("a verdict: the run finished", code == 0 and meta("engine_message") == "finished")
check("a verdict: exactly one pass", passes() == n1 + 1, f"{passes() - n1} passes")
check("a verdict: the pass took it in", one("SELECT confidence FROM pairs WHERE a = ? AND b = ?", pair) == 0.0)
check("a verdict: the step names the pass", final["steps"][3]["state"] == "done" and final["steps"][3]["note"].startswith("1 pass,"), final["steps"][3]["note"])
running = [d for d in docs if any(s["state"] == "running" and s["key"] == "match" for s in d["steps"])]
notes = {s["note"] for d in running for s in d["steps"] if s["state"] == "running"}
check("a verdict: while it ran, the step said which pass and how long", any(n.startswith("Pass 1 of 1") for n in notes), str(notes))
check("a verdict: a time left was given for the pass", any(s["left"] is not None for d in running for s in d["steps"] if s["state"] == "running"))
check("the progress documents are consistent", not well_formed(docs), str(well_formed(docs)))
n2 = passes()
code, docs = run()
check("run again: no pass", code == 0 and passes() == n2, f"{passes() - n2} passes")

# ---- 3. new files: read, then matched, and never a pass on unchanged inputs ----------------------------------
os.makedirs(LIB + "/Delta", exist_ok=True)
sources = sorted(name for name in os.listdir(LIB + "/Alpha") if name.endswith(".mp4"))[:8]
for name in sources:
    subprocess.run(["cp", "-c", f"{LIB}/Alpha/{name}", f"{LIB}/Delta/again_{name}"], check=True)
n3 = passes()
e3 = one("SELECT COUNT(*) FROM exact_checks")
code, docs = run()
final = docs[-1]
ran = passes() - n3
checked = one("SELECT COUNT(*) FROM exact_checks") - e3
check("new files: the run finished and read them", code == 0 and meta("engine_message") == "finished"
      and one("SELECT COUNT(*) FROM files WHERE status = 'done'") == 49 + len(sources))
check("new files: one pass, and a second only if exact-moment checks were added", ran == (2 if checked > 0 else 1), f"{ran} passes, {checked} new checks")
check("new files: the reading step was shown with files and bytes",
      final["steps"][1]["state"] == "done" and final["steps"][1]["unit"] == "bytes" and final["steps"][1]["done"] == final["steps"][1]["total"] > 0
      and final["steps"][1]["note"].startswith(f"{len(sources)} files read"), str(final["steps"][1]))
reading = [s for d in docs for s in d["steps"] if s["key"] == "scan" and s["state"] == "running" and s["total"]]
check("new files: progress was reported while reading", bool(reading) and all(0 <= s["done"] <= s["total"] for s in reading), f"{len(reading)} readings")
linked = one("SELECT COUNT(DISTINCT f.id) FROM pairs p JOIN files f ON f.id IN (p.a, p.b) WHERE p.exact = 1 AND f.rel_path LIKE 'Delta/again_%'")
check("new files: every copy is linked to a file with the same bytes", linked == len(sources), f"{linked} of {len(sources)}")
check("the progress documents are consistent", not well_formed(docs), str(well_formed(docs)))
import sys  # noqa: E402
sys.path.insert(0, REPO + "/lab")
os.environ["DUPELIM_DATA"] = DATA
from dupelim import db as engine_db  # noqa: E402
con = engine_db.connect(readonly=True)
check("after the run nothing is left to match", engine_db.matcher_inputs(con) == meta("match_inputs"))
con.close()
rates = json.loads(meta("engine_rates") or "{}")
check("the run remembered how long a pass and a listing take", isinstance(rates.get("pass"), list) and rates.get("inventory_seconds", 0) > 0, str(rates))
n4 = passes()
code, docs = run()
check("run again: no pass", code == 0 and passes() == n4, f"{passes() - n4} passes")
left = [p for p in subprocess.run(["pgrep", "-fl", "dupelim"], capture_output=True, text=True).stdout.splitlines()
        if subprocess.run(["ps", "eww", "-o", "command=", "-p", p.split()[0]], capture_output=True, text=True).stdout.find(f"DUPELIM_DATA={DATA}") >= 0]
check("no engine process is left on the test data", not left, str(left))
finish("engine passes and progress")
