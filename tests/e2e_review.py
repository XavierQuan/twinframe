#!/usr/bin/env python3
"""End to end on the LOCAL test library: the review queue, verdicts, undo, and their effect at the next
matcher run. The matcher is the real engine, started by the app through `dupelim match`.

Usage: e2e_review.py [snapshot directory]
"""
import json
import sys

from e2e_common import *  # noqa: F401,F403

guard()
SHOTS = sys.argv[1] if len(sys.argv) > 1 else None
RANGE = "confidence >= 0.5 AND confidence < 0.7 AND exact = 0"


def pair(a, b):
    r = rows("SELECT confidence, evidence_json FROM pairs WHERE a = ? AND b = ?", (min(a, b), max(a, b)))
    return (r[0][0], json.loads(r[0][1])) if r else (None, {})


queue = app("review-queue")
in_range = one(f"SELECT COUNT(*) FROM pairs WHERE {RANGE}")
check("queue: every pair from 0.5 up to but not including 0.7 that is not hash-identical", queue["total"] == in_range == queue["badge"] and in_range > 0,
      f"{queue['total']} vs {in_range}")
check("queue: nothing decided yet", queue["verdicts"] == [] and queue["pending_changes"] == 0 and one("SELECT COUNT(*) FROM verdicts") == 0)
check("queue: each pair says in plain words why it is uncertain", all(len(p["why"]) > 20 for p in queue["pairs"]))
first, second, third = queue["pairs"][0], queue["pairs"][1], queue["pairs"][2]
if SHOTS:
    snapshot(SHOTS, "review")

# ---- verdicts -----------------------------------------------------------------------------------------
given = app("verdict", "--pair", f"{first['b']},{first['a']}", "--verdict", "same")        # ids the other way round on purpose
check("verdict: saved with the smaller id first", given["saved"] and rows("SELECT a, b, verdict FROM verdicts") == [(first["a"], first["b"], "same")])
check("verdict: logged", one("SELECT COUNT(*) FROM run_log WHERE event = 'verdict'") == 1)
check("verdict: the pair leaves the queue, the count follows", given["review"] == in_range - 1)
app("verdict", "--pair", f"{second['a']},{second['b']}", "--verdict", "different")
app("verdict", "--pair", f"{third['a']},{third['b']}", "--verdict", "same")
app("verdict", "--pair", f"{third['a']},{third['b']}", "--verdict", "different")                 # a change of mind
queue = app("review-queue")
check("verdict: three pairs decided, one of them twice", queue["total"] == in_range - 3 and len(queue["verdicts"]) == 3
      and one("SELECT verdict FROM verdicts WHERE a = ? AND b = ?", (third["a"], third["b"])) == "different"
      and one("SELECT COUNT(*) FROM run_log WHERE event = 'verdict'") == 4)
check("verdict: they wait for the next matcher run", queue["pending_changes"] >= 3 and all(v["pending"] for v in queue["verdicts"]))
check("verdict: the pairs table is the engine's and is untouched", pair(first["a"], first["b"])[0] == first["confidence"])
if SHOTS:
    snapshot(SHOTS + "/pending", "review")

# ---- the matcher takes them up ------------------------------------------------------------------------
before = one("SELECT value FROM meta WHERE key = 'match_updated_at'")
ran = app("engine-match", "--seconds", 240)
check("matcher: started by the app and finished", ran["started"] and ran["finished"] and one("SELECT value FROM meta WHERE key = 'match_updated_at'") != before, str(ran))
confidence, evidence = pair(first["a"], first["b"])
check("matcher: a pair confirmed as the same has confidence 1", confidence == 1.0 and "confirmed by you" in evidence.get("notes", []), f"{confidence} {evidence.get('notes')}")
confidence, evidence = pair(second["a"], second["b"])
check("matcher: a pair marked as different has confidence 0", confidence == 0 and "marked as different by you" in evidence.get("notes", []), f"{confidence} {evidence.get('notes')}")
check("matcher: files marked as different share no group",
      one("SELECT COUNT(*) FROM group_members x JOIN group_members y ON x.group_id = y.group_id WHERE x.file_id = ? AND y.file_id = ?", (second["a"], second["b"])) == 0)
queue = app("review-queue")
check("after the run: nothing waits any more", queue["pending_changes"] == 0 and not any(v["pending"] for v in queue["verdicts"]) and len(queue["verdicts"]) == 3)
check("after the run: the queue is what the database says", queue["total"] == queue["badge"] ==
      one(f"SELECT COUNT(*) FROM pairs p WHERE {RANGE} AND NOT EXISTS (SELECT 1 FROM verdicts v WHERE v.a = p.a AND v.b = p.b)"))

# ---- undo ---------------------------------------------------------------------------------------------
undone = app("verdict", "--pair", f"{second['a']},{second['b']}", "--verdict", "none")
check("undo: the verdict is withdrawn and logged", undone["saved"] and one("SELECT COUNT(*) FROM verdicts WHERE a = ? AND b = ?", (second["a"], second["b"])) == 0
      and one("SELECT COUNT(*) FROM run_log WHERE event = 'verdict'") == 5)
queue = app("review-queue")
check("undo: it too waits for the next matcher run", queue["pending_changes"] == 1 and len(queue["verdicts"]) == 2)
ran = app("engine-match", "--seconds", 240)
confidence, evidence = pair(second["a"], second["b"])
queue = app("review-queue")
check("undo: after the run the pair is uncertain again and back in the queue",
      ran["finished"] and confidence == second["confidence"] and any(p["a"] == second["a"] and p["b"] == second["b"] for p in queue["pairs"])
      and queue["pending_changes"] == 0, f"{confidence}")
if SHOTS:
    snapshot(SHOTS + "/after", "review,activity")
finish("review end to end")