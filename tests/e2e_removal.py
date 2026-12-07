#!/usr/bin/env python3
"""End to end on the LOCAL test library: mark, remove, reconcile, put back, delete for good, empty.

Every step goes through the app (`--run <operation>`, the same store and service as the window), and
every result is checked here with os.lstat and Python's sqlite3, not with the app's own word.
Leaves the test library changed: rebuild it afterwards with tests/make_testlib.sh.

Usage: e2e_removal.py [snapshot directory]
"""
import os
import shutil
import sys

from e2e_common import *  # noqa: F401,F403

guard()
SHOTS = sys.argv[1] if len(sys.argv) > 1 else None
ASIDE = SCRATCH + "/e2e-aside"
shutil.rmtree(ASIDE, ignore_errors=True)
os.makedirs(ASIDE)

def expected_list():
    """What the Duplicates list has to show, worked out here from the database alone: a group is open while
    two or more of its files are in the library. Returns (open group ids, dealt-with group ids, bytes still to
    reclaim, groups per kind)."""
    out = {r[0] for r in rows("SELECT file_id FROM removals WHERE restored_at IS NULL")}
    groups = {}
    for gid, kind, reclaimable, keeper, file_id, role, size in rows(
            "SELECT g.id, g.kind, g.reclaimable, g.keeper, m.file_id, m.role, f.size FROM groups g "
            "JOIN group_members m ON m.group_id = g.id JOIN files f ON f.id = m.file_id"):
        groups.setdefault(gid, {"kind": kind, "reclaimable": reclaimable, "keeper": keeper, "members": []})["members"].append((file_id, role, size))
    open_ids, dealt, left_to_reclaim, kinds = [], [], 0, {}
    for gid, g in groups.items():
        left = [m for m in g["members"] if m[0] not in out]
        if len(left) < 2:
            dealt.append(gid)
            continue
        open_ids.append(gid)
        kinds[g["kind"]] = kinds.get(g["kind"], 0) + 1
        if len(left) == len(g["members"]):
            left_to_reclaim += g["reclaimable"]
        elif g["reclaimable"] > 0:
            counted = [m for m in g["members"] if m[1] in ("duplicate", "contained")]
            freed = sum(m[2] for m in counted if m[0] in out)
            still = [m[2] for m in counted if m[0] not in out]
            most = sum(still) - (max(still, default=0) if g["keeper"] in out else 0)
            left_to_reclaim += max(0, min(g["reclaimable"] - freed, most))
    return sorted(open_ids), sorted(dealt), left_to_reclaim, kinds


def list_matches(state):
    """True when the app's list is the one worked out here."""
    open_ids, dealt, left_to_reclaim, kinds = expected_list()
    return (state["open_groups"] == len(open_ids) and state["dealt_with_groups"] == dealt and state["open_reclaimable"] == left_to_reclaim
            and {k["kind"]: k["groups"] for k in state["kinds"]} == kinds)


# ---- the starting point -------------------------------------------------------------------------------
start = app("state")
check("start: a fresh test library", start["files"] == 49 and start["quarantined"]["files"] == 0 and start["marked_for_removal"]["files"] == 0
      and one("SELECT COUNT(*) FROM removals") == 0 and not os.path.exists(QUARANTINE), str(start))
check("start: the app would run the engine on the test data only", start["engine_environment_DUPELIM_DATA"] == DATA)
n_groups = one("SELECT COUNT(*) FROM groups")
check("start: every group is in the list", start["open_groups"] == n_groups == start["groups"] and start["dealt_with_groups"] == []
      and start["open_reclaimable"] == one("SELECT SUM(reclaimable) FROM groups") and list_matches(start), str({k: start[k] for k in ("groups", "open_groups")}))
before = library_files()

base, copy, remux, fps, trim5 = (fid(r) for r in ("Alpha/s01_base.mp4", "Gamma/copy of s01_base.mp4", "Alpha/s01_remux.mkv",
                                                  "Alpha/s01_fps.mp4", "Gamma/Sub/s05_trim.mp4"))
# The copies that stay: the engine's keeper of the s01 group, and the longer file that holds the s05 trim.
keeper1 = one("SELECT keeper FROM groups WHERE kind = 'same_video' AND id IN (SELECT group_id FROM group_members WHERE file_id = ?)", (base,))
keeper5 = one("SELECT g.keeper FROM groups g JOIN group_members m ON m.group_id = g.id WHERE m.file_id = ? AND m.role IN ('contained', 'duplicate') "
              "AND g.confidence >= 0.7 ORDER BY g.kind = 'same_video' DESC, g.confidence DESC, g.id LIMIT 1", (trim5,))
low, small, clip5 = fid("Alpha/s01_low.mp4"), fid("Alpha/s01_480p.mp4"), fid("Gamma/Sub/s05_clip.mp4")
beta = [r[0] for r in rows("SELECT id FROM files WHERE rel_path LIKE 'Beta/s03_%' AND rel_path != 'Beta/s03_clip.mp4'")]
check("start: the keepers are known, and the s03 files are there", keeper1 is not None and keeper5 is not None
      and keeper1 not in (base, copy, remux, fps) and len(beta) == 15, f"{keeper1} {keeper5}")
to_move = [base, copy, remux, fps, trim5]
hashes = {i: digest(os.path.join(LIB, rel(i))) for i in to_move}
inodes = {i: stat(os.path.join(LIB, rel(i))) for i in to_move}

# ---- the scene ----------------------------------------------------------------------------------------
# One file is linked by review-level groups only: every group of the s05 clip is set to 0.6 here.
for (g,) in rows("SELECT group_id FROM group_members WHERE file_id = ?", (clip5,)):
    setup_write("UPDATE groups SET confidence = 0.6 WHERE id = ?", (g,))
# One file changes after it was analysed, one disappears.
with open(os.path.join(LIB, rel(low)), "ab") as f:
    f.write(b"xyz")
os.rename(os.path.join(LIB, rel(small)), ASIDE + "/s01_480p.mp4")
# Something already sits where one file should go.
os.makedirs(QUARANTINE + "/Alpha")
with open(QUARANTINE + "/Alpha/s01_fps.mp4", "w") as f:
    f.write("occupant")

marked = to_move + [clip5, low, small] + beta
result = app("mark", "--files", ",".join(map(str, marked)), "--decision", "remove")
check("mark: the app stored the decisions", result["marked_for_removal"] == len(marked)
      and one("SELECT COUNT(*) FROM decisions WHERE decision = 'remove'") == len(marked))
check("mark: no file was touched by marking", {k: v for k, v in library_files().items() if not k.startswith(".twinframe")} ==
      {k: (v if k != rel(low) else (v[0], v[1] + 3)) for k, v in before.items() if k != rel(small)})

# ---- the plan the confirmation sheet shows ------------------------------------------------------------
plan = app("plan-removal")
moves = {m["id"]: m for m in plan["move"]}
refused = {r["id"]: r["reason"] for r in plan["refused"]}
check("plan: five files will be moved", sorted(moves) == sorted(to_move), str(sorted(moves)))
check("plan: each with a copy that stays", all(moves[i]["kept_id"] == keeper1 for i in (base, copy, remux, fps)) and moves[trim5]["kept_id"] == keeper5
      and all(m["kept_covers"] for m in moves.values()))
check("plan: where they go", plan["quarantine"] == QUARANTINE and moves[trim5]["destination"] == QUARANTINE + "/Gamma/Sub/s05_trim.mp4"
      and plan["bytes"] == sum(moves[i]["size"] for i in moves))
check("plan: the review-level file is refused and pointed to the Review queue", "Review queue" in refused.get(clip5, ""), refused.get(clip5))
check("plan: the changed file is refused", "changed since it was analysed" in refused.get(low, ""), refused.get(low))
check("plan: the missing file is refused", "not at its path" in refused.get(small, ""), refused.get(small))
partial = [i for i in beta if "does not hold all of this file" in refused.get(i, "")]
all_marked = [i for i in beta if "Every other copy is marked" in refused.get(i, "")]
check("plan: with every full copy marked, none of them goes", len(partial) + len(all_marked) == 15 and partial and all_marked,
      f"{len(partial)} incomplete copy, {len(all_marked)} every copy marked")
check("plan: those are held back, not lost", sorted(plan["held_back"]) == sorted(partial))
loose = app("plan-removal", "--allow-partial-copies")
check("plan: they would only go when asked for explicitly", len(loose["move"]) == 5 + len(partial)
      and all(not m["kept_covers"] for m in loose["move"] if m["id"] in partial))
check("plan: planning moved nothing", library_files().keys() - {".twinframe-quarantine/Alpha/s01_fps.mp4"} == before.keys() - {rel(small)}
      and one("SELECT COUNT(*) FROM removals") == 0)
if SHOTS:
    snapshot(SHOTS, "removal-sheet,duplicates-same_video")
    os.rename(SHOTS + "/duplicates-same_video-light.png", SHOTS + "/duplicates-marked-light.png")
    os.rename(SHOTS + "/duplicates-same_video-dark.png", SHOTS + "/duplicates-marked-dark.png")

# ---- remove -------------------------------------------------------------------------------------------
done = app("remove-marked", snapshot=SHOTS)
moved = {m["id"]: m for m in done["moved"]}
check("remove: five moved, nothing failed, nothing left unattempted", sorted(moved) == sorted(to_move) and "failure" not in done
      and done["not_attempted"] == [] and done["refused"] == [], str(done)[:300])
for i in to_move:
    source = os.path.join(LIB, rel(i))
    target = moved[i]["to"]
    expected = QUARANTINE + "/" + (rel(i) if i != fps else "Alpha/s01_fps (2).mp4")
    check(f"remove: {rel(i)} is in quarantine, the same file, and gone from its place",
          target == expected and stat(source) is None and stat(target) == inodes[i] and digest(target) == hashes[i],
          f"{target} {stat(target)} vs {inodes[i]}")
check("remove: the file that was in the way is untouched", open(QUARANTINE + "/Alpha/s01_fps.mp4").read() == "occupant")
ledger = {r[0]: r for r in rows("SELECT file_id, original_path, quarantine_path, size, kept_file_id, removed_at, restored_at, purged_at FROM removals")}
check("ledger: one row per moved file, with path, size and the kept copy",
      sorted(ledger) == sorted(to_move)
      and all(ledger[i][1] == os.path.join(LIB, rel(i)) and ledger[i][2] == moved[i]["to"] and ledger[i][3] == inodes[i][1] for i in to_move)
      and all(ledger[i][4] == (keeper5 if i == trim5 else keeper1) for i in to_move)
      and all(ledger[i][5] > 1.7e9 and ledger[i][6] is None and ledger[i][7] is None for i in to_move))
check("log: one 'removed' event per file", one("SELECT COUNT(*) FROM run_log WHERE event = 'removed'") == 5)
check("decisions: gone for the moved files, kept for the refused ones",
      one(f"SELECT COUNT(*) FROM decisions WHERE file_id IN ({','.join(map(str, to_move))})") == 0
      and one("SELECT COUNT(*) FROM decisions WHERE decision = 'remove'") == len(marked) - 5)
untouched = library_files()
check("remove: every other file is where and what it was",
      all(untouched.get(k) == v for k, v in before.items() if k not in [rel(i) for i in to_move] + [rel(small), rel(low)])
      and stat(os.path.join(LIB, rel(keeper1))) == before[rel(keeper1)])
state = app("state")
check("app: five files and their size wait in quarantine", state["quarantined"] == {"files": 5, "bytes": sum(inodes[i][1] for i in to_move)}
      and state["marked_for_removal"]["files"] == len(marked) - 5)
check("engine's view: the removed files are not active",
      one("SELECT COUNT(*) FROM files WHERE id NOT IN (SELECT file_id FROM removals WHERE restored_at IS NULL)") == 44)
# The Duplicates list, right after the removal and without a matcher run.
open_ids, dealt, left_to_reclaim, _ = expected_list()
check("list: the matcher has not run since, its groups are as they were", state["groups"] == n_groups == one("SELECT COUNT(*) FROM groups"))
check("list: groups with one file left have gone from the list at once", bool(dealt) and list_matches(state),
      f"app {state['open_groups']} open, {state['dealt_with_groups']} dealt with; expected {len(open_ids)} open, {dealt}")
big = one("SELECT g.id FROM groups g JOIN group_members m ON m.group_id = g.id WHERE g.kind = 'same_video' AND m.file_id = ?", (keeper1,))
check("list: a group with copies left stays, and counts only what is still there", big in open_ids
      and left_to_reclaim < start["open_reclaimable"] and state["open_reclaimable"] == left_to_reclaim, f"{left_to_reclaim} of {start['open_reclaimable']}")
again = app("remove-marked")
check("remove again: nothing more to move", again["moved"] == [] and again["planned"] == 0)
os.remove(QUARANTINE + "/Alpha/s01_fps.mp4")       # the occupant has done its part
if SHOTS:
    snapshot(SHOTS, "removed,duplicates-same_video,empty-quarantine-sheet,overview,activity")

# ---- reconcile: a file in quarantine without a record ---------------------------------------------------
scan = app("scan-quarantine")
check("reconcile: every quarantined file has its record", scan["orphans"] == [] and scan["missing"] == [])
setup_write("DELETE FROM removals WHERE file_id = ?", (trim5,))      # as if the app had stopped between the move and the record
scan = app("scan-quarantine")
check("reconcile: the unrecorded file is listed with the place it came from",
      [o["path"] for o in scan["orphans"]] == [QUARANTINE + "/Gamma/Sub/s05_trim.mp4"] and scan["orphans"][0]["original"] == os.path.join(LIB, rel(trim5))
      and scan["orphans"][0]["blocked"] is None, str(scan))
if SHOTS:
    snapshot(SHOTS + "/orphan", "removed")
back = app("put-back-orphans")
check("reconcile: it is put back, the same file", len(back["done"]) == 1 and stat(os.path.join(LIB, rel(trim5))) == inodes[trim5]
      and digest(os.path.join(LIB, rel(trim5))) == hashes[trim5] and not os.path.exists(QUARANTINE + "/Gamma/Sub")
      and os.path.exists(QUARANTINE + "/Gamma/copy of s01_base.mp4"))
check("reconcile: logged", one("SELECT COUNT(*) FROM run_log WHERE event = 'restored'") == 1)

# ---- put back -------------------------------------------------------------------------------------------
occupied = os.path.join(LIB, rel(copy))
with open(occupied, "w") as f:
    f.write("something else")
result = app("put-back", "--files", f"{base},{copy}")
check("put back: one returns, the one whose place is taken stays", [d["id"] for d in result["done"]] == [base]
      and [s["id"] for s in result["skipped"]] == [copy] and "original place" in result["skipped"][0]["reason"], str(result))
check("put back: the file is back, the same file", stat(os.path.join(LIB, rel(base))) == inodes[base] and digest(os.path.join(LIB, rel(base))) == hashes[base]
      and stat(QUARANTINE + "/Alpha/s01_base.mp4") is None)
check("put back: nothing is replaced", open(occupied).read() == "something else" and stat(QUARANTINE + "/Gamma/copy of s01_base.mp4") == inodes[copy])
check("put back: recorded", one("SELECT restored_at IS NOT NULL FROM removals WHERE file_id = ?", (base,)) == 1
      and one("SELECT restored_at IS NULL FROM removals WHERE file_id = ?", (copy,)) == 1
      and one("SELECT COUNT(*) FROM run_log WHERE event = 'restored'") == 2
      and one("SELECT COUNT(*) FROM decisions WHERE file_id = ?", (base,)) == 0)
os.remove(occupied)
state = app("state")
dealt_after_put_back = expected_list()[1]
check("list: the groups of a file that was put back are in the list again", list_matches(state) and len(dealt_after_put_back) < len(dealt),
      f"{len(dealt_after_put_back)} dealt with now, {len(dealt)} before")

# ---- delete for good --------------------------------------------------------------------------------------
keeper_path = os.path.join(LIB, rel(keeper1))
os.rename(keeper_path, ASIDE + "/keeper.mp4")       # the copy that stayed is not there
held = app("purge", "--files", remux)
check("delete: held back while the kept copy cannot be found", held["done"] == [] and [h["id"] for h in held["plan"]["held_back"]] == [remux]
      and stat(QUARANTINE + "/Alpha/s01_remux.mkv") == inodes[remux] and one("SELECT COUNT(*) FROM removals WHERE purged_at IS NOT NULL") == 0, str(held))
os.rename(ASIDE + "/keeper.mp4", keeper_path)
gone = app("purge", "--files", remux)
check("delete: the file is deleted for good", [d["id"] for d in gone["done"]] == [remux] and stat(QUARANTINE + "/Alpha/s01_remux.mkv") is None
      and stat(os.path.join(LIB, rel(remux))) is None)
check("delete: recorded and logged", one("SELECT purged_at > 1.7e9 FROM removals WHERE file_id = ?", (remux,)) == 1
      and one("SELECT COUNT(*) FROM run_log WHERE event = 'purged'") == 1)
check("delete: the kept copy is untouched", stat(keeper_path) == before[rel(keeper1)])
state = app("state")
check("app: what waits and what is freed", state["quarantined"]["files"] == 2 and state["purged"] == {"files": 1, "bytes": inodes[remux][1]}, str(state))

# ---- empty the quarantine -----------------------------------------------------------------------------------
emptied = app("empty-quarantine", snapshot=SHOTS + "/final" if SHOTS else None)
check("empty: the two remaining files are deleted", sorted(d["id"] for d in emptied["done"]) == sorted([copy, fps]) and emptied["failure"] is None)
check("empty: the quarantine folder is gone with them", not os.path.exists(QUARANTINE))
check("empty: recorded", one("SELECT COUNT(*) FROM removals WHERE purged_at IS NOT NULL") == 3 and one("SELECT COUNT(*) FROM run_log WHERE event = 'purged'") == 3)
state = app("state")
check("app: nothing waits, three files freed", state["quarantined"]["files"] == 0
      and state["purged"] == {"files": 3, "bytes": inodes[remux][1] + inodes[copy][1] + inodes[fps][1]})
after = library_files()
expected_gone = {rel(remux), rel(copy), rel(fps), rel(small)}
check("end: the library holds exactly the files that were not deleted",
      set(after) == set(before) - expected_gone and all(after[k] == before[k] for k in after if k != rel(low)),
      str(set(before) - set(after)))
_o, _d, _r, _k = expected_list()
check("list: a file deleted for good stays out of the list", list_matches(state),
      f"app {state['open_groups']} open, {len(state['dealt_with_groups'])} dealt with, {state['open_reclaimable']} bytes, "
      f"{ {k['kind']: k['groups'] for k in state['kinds']} }; expected {len(_o)} open, {len(_d)} dealt with, {_r} bytes, {_k}")
if SHOTS:
    snapshot(SHOTS + "/end", "removed,duplicates-same_video")

# ---- the matcher runs again: its groups and the list are the same thing once more ----------------------------
matched = app("engine-match", "--seconds", 600)
state = app("state")
check("after the matcher: no group is left over, and the list is the matcher's", matched["finished"] and state["dealt_with_groups"] == []
      and state["open_groups"] == state["groups"] == one("SELECT COUNT(*) FROM groups") and list_matches(state)
      and one("SELECT COUNT(*) FROM group_members WHERE file_id IN (SELECT file_id FROM removals WHERE restored_at IS NULL)") == 0, str(matched)[:200])
finish("removal end to end")
