#!/usr/bin/env python3
"""The first scan, when there is no database yet. On the LOCAL test library: the test data folder is
moved aside and an empty one takes its place, so the engine starts from nothing, as on a new Mac.

The engine is lab/bin/dupelim, run by the app with DUPELIM_DATA set to the test data folder.
Leaves the test data folder with the database of this run: rebuild with tests/make_testlib.sh afterwards.

Usage: e2e_firstrun.py [snapshot directory]
"""
import os
import subprocess
import sys
import time

from e2e_common import *  # noqa: F401,F403

guard()
SHOTS = sys.argv[1] if len(sys.argv) > 1 else None
aside = f"{DATA}-aside-{int(time.time())}"
os.rename(DATA, aside)
os.makedirs(DATA)
library = sum(len([n for n in names if n.lower().endswith((".mp4", ".mkv"))]) for folder, _, names in os.walk(LIB)
              if "/." not in folder)

state = app("state")
check("no database: the app says so, and would still run the engine on this data folder",
      state["database_exists"] is False and state["database_readable"] is False and state["engine_available"] == "available"
      and state["engine_environment_DUPELIM_DATA"] == DATA, str(state))
if SHOTS:
    env = dict(os.environ)
    env.pop("DUPELIM_DATA", None)
    p = subprocess.run([BIN, "--db", DB, "--engine", ENGINE, "--snapshot", SHOTS, "--blur-thumbnails"], capture_output=True, text=True, env=env, timeout=300)
    check("no database: the window says so instead of showing empty screens",
          p.returncode == 66 and os.path.isfile(SHOTS + "/database-problem-light.png") and os.path.isfile(SHOTS + "/database-problem-dark.png"), p.stdout[-300:])

refused = app("engine-start", "--workers", 2, code=1)
check("start without a library folder is refused, with the engine's reason",
      refused["started"] is False and "no library folder" in (refused["refusal"] or "").lower(), str(refused))
state = app("state")
check("the engine has made an empty database", state["database_readable"] and state["files"] == 0 and state["root"] is None
      and state["engine"]["state"] == "idle", str(state))
if SHOTS:
    snapshot(SHOTS, "overview,start-scan-sheet,review,removed")

started = app("engine-start", "--root", LIB, "--plan", "quick", "--workers", 3)
check("start with the chosen folder: accepted", started["started"] and started["arguments"][:3] == ["start", "--root", LIB], str(started))
watch = app("engine-watch", "--seconds", 1200)
phases = [c.get("phase") for c in watch["changes"] if c["state"] == "running"]
check("the first scan runs to the end", watch["final"]["state"] == "idle" and watch["final"].get("message") == "finished", str(watch["final"]))
# Listing a local folder of a few dozen files takes less than the second between two looks at the
# model, so the inventory phase is checked in the engine's log instead.
check("reading and matching were seen in the app's model, with their phase text", {"scan", "match"} <= set(phases)
      and all(c.get("phase_text") for c in watch["changes"] if c["state"] == "running"), str(phases))
check("the folder was listed first", (one("SELECT detail FROM run_log WHERE event = 'inventory' ORDER BY ts LIMIT 1") or "").startswith(f"{library} video files"),
      str(one("SELECT detail FROM run_log WHERE event = 'inventory' ORDER BY ts LIMIT 1")))
state = app("state")
check("afterwards the app shows the library", state["root"] == LIB and state["files"] == library and state["groups"] > 0
      and one("SELECT value FROM meta WHERE key = 'root'") == LIB and one("SELECT COUNT(*) FROM files WHERE status = 'done'") == library,
      f"{state['files']} files of {library}, {state['groups']} groups")
print(f"the earlier test data is in {aside}; run tests/make_testlib.sh to rebuild the test library")
finish("first scan end to end")