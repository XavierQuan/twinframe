#!/usr/bin/env python3
"""End to end on the LOCAL test library: files moved and renamed inside the library keep everything that
is known about them, and a kept copy that leaves the library is reported.

The app removes a byte-identical copy and deletes it for good. Then the kept copy and other files are moved
and renamed, and the app starts scans through the real engine. Each step is checked in the database and on
disk independently of the app. Leaves the test library changed: rebuild it with tests/make_testlib.sh.

Usage: e2e_moves.py [snapshot directory]
"""
import os
import sys

from e2e_common import *  # noqa: F401,F403

guard()
SHOTS = sys.argv[1] if len(sys.argv) > 1 else None
ASIDE = SCRATCH + "/moves-aside"
os.makedirs(ASIDE, exist_ok=True)


def scan_to_end(label):
    started = app("engine-start", "--plan", "quick", "--workers", 2)
    check(f"{label}: the scan started", started["started"], str(started)[:300])
    watch = app("engine-watch", "--seconds", 600)
    check(f"{label}: the scan finished", watch["final"]["state"] == "idle" and watch["final"].get("message") == "finished", str(watch["final"]))
    return json.loads(one("SELECT value FROM meta WHERE key = 'engine_progress'"))


def analysis():
    return {r[0]: r[1:] for r in rows("SELECT id, status, finished_at, sha256 FROM files")}


# ---- remove the byte-identical copy and delete it for good ---------------------------------------------------
copy = fid("Gamma/copy of s01_base.mp4")
app("mark", "--files", copy, "--decision", "remove")
done = app("remove-marked")
check("remove: the copy went to quarantine", [m["id"] for m in done["moved"]] == [copy], str(done)[:300])
kept = one("SELECT kept_file_id FROM removals WHERE file_id = ?", (copy,))
check("remove: a kept copy is recorded", kept is not None and stat(os.path.join(LIB, rel(kept))) is not None)
emptied = app("empty-quarantine")
check("delete: the copy is deleted for good", [d["id"] for d in emptied["done"]] == [copy])
state = app("state")
check("nothing is reported lost while the kept copy is there", state["lost_kept_copies"]["files"] == 0, str(state["lost_kept_copies"]))

matched = app("engine-match", "--seconds", 600)
check("a matcher pass after the removal, so that the inputs are settled", matched["finished"], str(matched)[:200])

# The owner's marks, which have to follow the files.
marked_keep = fid("Beta/s03_base.mp4")
app("mark", "--files", marked_keep, "--decision", "keep")
groups_before = one("SELECT COUNT(*) FROM groups")
members_before = sorted(rows("SELECT group_id, file_id FROM group_members"))
analysed_before = analysis()
state_before = app("state")
passes_before = one("SELECT COUNT(*) FROM run_log WHERE event = 'match'")

# ---- the owner reorganises: a folder moved, files renamed, the kept copy moved ---------------------------------
kept_rel = rel(kept)
os.makedirs(LIB + "/Sorted/Deep", exist_ok=True)
os.rename(os.path.join(LIB, kept_rel), LIB + "/Sorted/Deep/the keeper.mp4")
os.rename(LIB + "/Beta", LIB + "/Sorted/Beta moved")
os.rename(LIB + "/Gamma/Sub/s05_trim.mp4", LIB + "/Gamma/Sub/trimmed version.mp4")
moved = {kept: "Sorted/Deep/the keeper.mp4", fid("Gamma/Sub/s05_trim.mp4"): "Gamma/Sub/trimmed version.mp4"}
for (i, r) in rows("SELECT id, rel_path FROM files WHERE rel_path LIKE 'Beta/%'"):
    moved[i] = "Sorted/Beta moved/" + r[len("Beta/"):]

plan = scan_to_end("after the reorganisation")
inventory = next(s for s in plan["steps"] if s["key"] == "inventory")
check("the listing counts the moves, and nothing as new or gone", f"{len(moved)} moved or renamed" in inventory["note"]
      and "; 0 new" in inventory["note"] and "0 no longer there" in inventory["note"], inventory["note"])
check("every moved file has its old row at its new path", all(rel(i) == r for i, r in moved.items()),
      str({i: (rel(i), r) for i, r in moved.items() if rel(i) != r})[:300])
check("no file was read again", analysis() == analysed_before)
check("nothing was read, and no matching pass ran", all(s["state"] == "skipped" for s in plan["steps"] if s["key"] not in ("inventory", "match"))
      and all(s["state"] == "skipped" or s.get("note") == "Nothing had changed since the last pass" for s in plan["steps"] if s["key"] == "match")
      and one("SELECT COUNT(*) FROM run_log WHERE event = 'match'") == passes_before,
      str([(s["key"], s["state"], s.get("note")) for s in plan["steps"]]))
check("groups and members are unchanged", one("SELECT COUNT(*) FROM groups") == groups_before
      and sorted(rows("SELECT group_id, file_id FROM group_members")) == members_before)
check("the owner's mark followed the file", one("SELECT decision FROM decisions WHERE file_id = ?", (marked_keep,)) == "keep"
      and rel(marked_keep).startswith("Sorted/Beta moved/"))
state = app("state")
check("the moved kept copy is not reported lost", state["lost_kept_copies"]["files"] == 0, str(state["lost_kept_copies"]))
check("the app's list is as before", all(state[k] == state_before[k] for k in ("groups", "files", "open_groups", "open_reclaimable", "dealt_with_groups")),
      str({k: (state_before[k], state[k]) for k in ("groups", "files", "open_groups", "open_reclaimable")}))
check("nothing in the library is marked missing", one("SELECT COUNT(*) FROM files WHERE status = 'missing'") == 0)

# ---- the kept copy leaves the library ----------------------------------------------------------------------------
os.rename(LIB + "/Sorted/Deep/the keeper.mp4", ASIDE + "/the keeper.mp4")
scan_to_end("after the kept copy left")
check("the kept copy is marked missing", one("SELECT status FROM files WHERE id = ?", (kept,)) == "missing")
state = app("state")
lost = state["lost_kept_copies"]
check("the deleted file whose kept copy is gone is reported", lost["ids"] == [copy] and lost["kept_ids"] == [kept]
      and lost["bytes"] == one("SELECT size FROM removals WHERE file_id = ?", (copy,)), str(lost))
if SHOTS:
    snapshot(SHOTS, "removed,overview")

# ---- it comes back, somewhere else -------------------------------------------------------------------------------
os.makedirs(LIB + "/Back", exist_ok=True)
os.rename(ASIDE + "/the keeper.mp4", LIB + "/Back/keeper again.mp4")
plan = scan_to_end("after the kept copy came back elsewhere")
check("it is recognised as the same file", rel(kept) == "Back/keeper again.mp4" and one("SELECT status FROM files WHERE id = ?", (kept,)) == "done",
      str((rel(kept), next(s for s in plan["steps"] if s["key"] == "inventory")["note"])))
state = app("state")
check("nothing is reported lost any more", state["lost_kept_copies"]["files"] == 0, str(state["lost_kept_copies"]))
finish("moves end to end")
