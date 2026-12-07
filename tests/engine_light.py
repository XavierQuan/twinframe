#!/usr/bin/env python3
"""The matcher's light pass gives what a full pass gives. On the LOCAL test library (tests/make_testlib.sh).

A full pass keeps what its costly steps found. When afterwards only verdicts, exact-moment checks or removals
change, the next pass reuses that and takes seconds. This script makes such changes through the app, runs
a light pass, then a full one on the same inputs, and compares the two results row by row.
Leaves the test library changed: rebuild it afterwards with tests/make_testlib.sh.
"""
import time

from e2e_common import *  # noqa: F401,F403

guard()


def match(*extra):
    t = time.time()
    code, out, err = engine_python("-m", "dupelim.match", "run", *extra)
    assert code == 0, err[-2000:]
    return time.time() - t, one("SELECT value FROM meta WHERE key = 'match_light'")


def engine_python(*args):
    env = dict(os.environ, DUPELIM_DATA=DATA, PYTHONPATH=REPO + "/lab")
    p = subprocess.run([REPO + "/lab/.venv/bin/python", "-W", "ignore", *args], capture_output=True, text=True, env=env, timeout=1200)
    return p.returncode, p.stdout, p.stderr


def tables():
    pairs = rows("SELECT a, b, relation, confidence, exact, evidence_json FROM pairs ORDER BY a, b")
    groups = rows("SELECT id, kind, n_files, total_size, reclaimable, keeper, confidence, signals, summary_json FROM groups ORDER BY id")
    members = rows("SELECT group_id, file_id, role, rank, note FROM group_members ORDER BY group_id, file_id")
    return pairs, groups, members


seconds_full, light = match("--full")
check("a full pass keeps its state for a light one", light == "0" and os.path.exists(DATA + "/match_state.pickle"), str(light))
seconds_again, light = match()
check("nothing changed: the next pass is light, and gives the same", light == "1", str(light))

# ---- changes a light pass can apply: a verdict, a removal ----------------------------------------------------------
queue = app("review-queue")["pairs"]
if queue:
    app("verdict", "--pair", f"{queue[0]['a']},{queue[0]['b']}", "--verdict", "same")
else:          # no uncertain pair in this library: say that two confidently linked files are different
    app("verdict", "--pair", f"{fid('Beta/s03_base.mp4')},{fid('Beta/s03_480p.mp4')}", "--verdict", "different")
copy = fid("Gamma/copy of s01_base.mp4")
app("mark", "--files", copy, "--decision", "remove")
moved = app("remove-marked")
check("the app removed a file", [m["id"] for m in moved["moved"]] == [copy], str(moved)[:200])

seconds_light, light = match()
light_tables = tables()
check("after a verdict and a removal the pass is light", light == "1", str(light))
seconds_full2, light = match("--full")
full_tables = tables()
check("a full pass on the same inputs", light == "0")
check("light and full give the same pairs", light_tables[0] == full_tables[0], f"{len(light_tables[0])} vs {len(full_tables[0])}")
check("light and full give the same groups", light_tables[1] == full_tables[1], f"{len(light_tables[1])} vs {len(full_tables[1])}")
check("light and full give the same members", light_tables[2] == full_tables[2])
check("the removed file is in no group", one("SELECT COUNT(*) FROM group_members WHERE file_id = ?", (copy,)) == 0)
print(f"      seconds: full {seconds_full:.1f}, light {seconds_light:.1f}")

# ---- a file put back: only a full pass can link it again -----------------------------------------------------------
app("put-back", "--files", copy)
seconds, light = match()
check("after a put back the pass is full", light == "0", str(light))
check("the file is grouped again", one("SELECT COUNT(*) FROM group_members WHERE file_id = ?", (copy,)) >= 1)
finish("light matcher pass")
