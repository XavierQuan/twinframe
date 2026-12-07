#!/usr/bin/env python3
"""Checks of single engine functions on throwaway folders, with no video decoding: about ten seconds.

  lab/.venv/bin/python tests/engine_units.py

Covers the inventory's handling of files that were moved, renamed, copied elsewhere, deleted or put in
the same place again, and the kept-copy check that the app relies on. Every folder is a new temporary one.
"""
import os
import shutil
import sqlite3
import sys
import tempfile
import time

WORK = tempfile.mkdtemp(prefix="twinframe-units-")
os.environ["DUPELIM_DATA"] = os.path.join(WORK, "data")
os.makedirs(os.environ["DUPELIM_DATA"])
sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "lab"))

from dupelim import config, db, scan  # noqa: E402
from dupelim.sample import quick_hash  # noqa: E402

assert str(config.DATA_DIR).startswith(WORK)
passed = failed = 0


def check(name, condition, detail=""):
    global passed, failed
    if condition:
        passed += 1
        print(f"ok    {name}")
    else:
        failed += 1
        print(f"FAIL  {name}  {detail}")


ROOT = os.path.join(WORK, "library")


def write(rel, size, seed, mtime=None):
    path = os.path.join(ROOT, rel)
    os.makedirs(os.path.dirname(path), exist_ok=True)
    block = (seed.to_bytes(4, "little") * 1024)
    with open(path, "wb") as f:
        left = size
        while left > 0:
            f.write(block[:left])
            left -= len(block)
    if mtime is not None:
        os.utime(path, (mtime, mtime))
    return path


def analyse_all(con):
    """Stands in for the scanner: every listed file is 'done' with the sample hash a scan stores."""
    for r in con.execute("SELECT id, path, size FROM files WHERE status = 'pending'").fetchall():
        con.execute("UPDATE files SET status='done', finished_at=?, sha256=?, sample_hash=?, n_frames=3 WHERE id=?",
                    (time.time(), f"sha-{r['id']}", quick_hash(r["path"], r["size"]), r["id"]))
    con.commit()


def ids(con):
    return {r["rel_path"]: r["id"] for r in con.execute("SELECT id, rel_path FROM files WHERE status != 'missing'")}


def status(con, file_id):
    return con.execute("SELECT status FROM files WHERE id=?", (file_id,)).fetchone()[0]


con = db.connect()
db.init(con)
con.execute("CREATE TABLE IF NOT EXISTS decisions (file_id INTEGER PRIMARY KEY, decision TEXT NOT NULL, decided_at REAL NOT NULL)")
con.execute("CREATE TABLE IF NOT EXISTS removals (file_id INTEGER PRIMARY KEY, original_path TEXT NOT NULL, quarantine_path TEXT NOT NULL, "
            "size INTEGER NOT NULL, kept_file_id INTEGER, removed_at REAL NOT NULL, restored_at REAL, purged_at REAL)")
con.commit()

t0 = time.time() - 86400
write("A/one.mp4", 3_000_000, 1, t0)
write("A/two.mp4", 3_000_001, 2, t0)
write("A/three.mkv", 3_000_002, 3, t0)
write("B/twin1.mp4", 3_000_003, 4, t0)           # two files of equal size and time, different bytes
write("B/twin2.mp4", 3_000_003, 5, t0)
write("C/copied.mp4", 3_000_004, 6, t0)
write("C/deleted.mp4", 3_000_005, 7, t0)
write("C/removed.mp4", 3_000_006, 8, t0)
for k in range(60):
    write(f"Big/f{k:02d}.mp4", 2_000_000 + k, 100 + k, t0)
summary = scan.inventory(con, ROOT)
analyse_all(con)
before = ids(con)
check("first listing: every file has a row", len(before) == 68, summary)
con.execute("INSERT INTO decisions VALUES (?, 'keep', ?)", (before["A/one.mp4"], time.time()))
con.execute("INSERT INTO removals VALUES (?, ?, ?, ?, ?, ?, NULL, NULL)",
            (before["C/removed.mp4"], os.path.join(ROOT, "C/removed.mp4"), os.path.join(ROOT, ".q/C/removed.mp4"), 3_000_006, before["A/two.mp4"], time.time()))
con.commit()
os.makedirs(os.path.join(ROOT, ".q/C"))
os.rename(os.path.join(ROOT, "C/removed.mp4"), os.path.join(ROOT, ".q/C/removed.mp4"))

# ---- the owner reorganises ----------------------------------------------------------------------------
os.makedirs(os.path.join(ROOT, "New/Deep"))
os.rename(os.path.join(ROOT, "A/one.mp4"), os.path.join(ROOT, "New/Deep/one.mp4"))          # moved
os.rename(os.path.join(ROOT, "A/two.mp4"), os.path.join(ROOT, "A/two renamed.mp4"))         # renamed
os.rename(os.path.join(ROOT, "A/three.mkv"), os.path.join(ROOT, "New/3.mkv"))               # moved and renamed
os.rename(os.path.join(ROOT, "B/twin1.mp4"), os.path.join(ROOT, "New/twin1.mp4"))           # twins moved: told apart by name
os.rename(os.path.join(ROOT, "B/twin2.mp4"), os.path.join(ROOT, "New/twin2.mp4"))
shutil.copy(os.path.join(ROOT, "C/copied.mp4"), os.path.join(ROOT, "New/copied again.mp4"))  # a copy with a new time ...
os.remove(os.path.join(ROOT, "C/copied.mp4"))                                                 # ... and the original deleted
os.remove(os.path.join(ROOT, "C/deleted.mp4"))
write("New/same size.mp4", 3_000_005, 99)          # the deleted file's size, other bytes: a new file
os.rename(os.path.join(ROOT, "Big"), os.path.join(ROOT, "Moved Big"))                       # a whole folder, 60 files

summary = scan.inventory(con, ROOT)
after = ids(con)
check("summary: the moves are counted, nothing else is new but one file", "66 moved or renamed" in summary and "; 1 new" in summary and "1 no longer there" in summary, summary)
check("moved: the same row at the new path", after.get("New/Deep/one.mp4") == before["A/one.mp4"])
check("renamed: the same row with the new name", after.get("A/two renamed.mp4") == before["A/two.mp4"]
      and con.execute("SELECT name FROM files WHERE id=?", (before["A/two.mp4"],)).fetchone()[0] == "two renamed.mp4")
check("moved and renamed, other extension case kept", after.get("New/3.mkv") == before["A/three.mkv"])
check("twins of equal size and time: each keeps its own row", after.get("New/twin1.mp4") == before["B/twin1.mp4"]
      and after.get("New/twin2.mp4") == before["B/twin2.mp4"])
check("a copy with a new time: recognised by its bytes", after.get("New/copied again.mp4") == before["C/copied.mp4"])
check("a whole folder of 60 files: every one recognised, none marked missing",
      all(after.get(f"Moved Big/f{k:02d}.mp4") == before[f"Big/f{k:02d}.mp4"] for k in range(60)))
check("a deleted file is marked missing", status(con, before["C/deleted.mp4"]) == "missing")
check("a file of the same size with other bytes is a new file", after.get("New/same size.mp4") not in before.values()
      and after.get("New/same size.mp4") is not None)
check("analysis stays with the moved file", con.execute("SELECT status, sha256 FROM files WHERE id=?", (before["A/one.mp4"],)).fetchone()[:]
      == ("done", f"sha-{before['A/one.mp4']}"))
check("the owner's mark stays with the moved file", con.execute("SELECT COUNT(*) FROM decisions WHERE file_id=?", (before["A/one.mp4"],)).fetchone()[0] == 1)
check("a removed file is never taken for a moved one", con.execute("SELECT path FROM files WHERE id=?", (before["C/removed.mp4"],)).fetchone()[0]
      == os.path.join(ROOT, "C/removed.mp4"))
check("the log says what moved", (con.execute("SELECT detail FROM run_log WHERE event='moved'").fetchone() or [""])[0].startswith("66 files moved"))

# ---- a file that went missing in an earlier listing turns up elsewhere ------------------------------------
os.rename(os.path.join(ROOT, "New/Deep/one.mp4"), os.path.join(WORK, "outside.mp4"))
scan.inventory(con, ROOT)
check("gone for a while: missing", status(con, before["A/one.mp4"]) == "missing")
os.makedirs(os.path.join(ROOT, "Back"))
os.rename(os.path.join(WORK, "outside.mp4"), os.path.join(ROOT, "Back/one.mp4"))
summary = scan.inventory(con, ROOT)
check("back at another place: the same row, analysed again needs nothing", ids(con).get("Back/one.mp4") == before["A/one.mp4"]
      and status(con, before["A/one.mp4"]) == "done", summary)

# ---- a dry run changes nothing ----------------------------------------------------------------------------
os.rename(os.path.join(ROOT, "Back/one.mp4"), os.path.join(ROOT, "Back/one again.mp4"))
dry = scan.inventory(con, ROOT, dry_run=True)
check("dry run: counts the move, writes nothing", "1 moved or renamed" in dry and ids(con).get("Back/one.mp4") == before["A/one.mp4"], dry)

# ---- find_moves on its own: no pair on a name alone, no file paired twice -----------------------------------
rows = [{"id": 1, "size": 10, "mtime": 100.0, "name": "x.mp4", "sample_hash": None},
        {"id": 2, "size": 10, "mtime": 100.0, "name": "y.mp4", "sample_hash": None}]
entries = [("k1", (10, 100.0, "n/z.mp4")), ("k2", (10, 100.0, "n/w.mp4"))]
check("two of equal size and time with other names and no hash: left alone", scan.find_moves(ROOT, entries, rows, hash_file=lambda p, s: "h") == [])
rows = [{"id": 1, "size": 10, "mtime": 100.0, "name": "x.mp4", "sample_hash": None}]
entries = [("k1", (11, 100.0, "n/x.mp4"))]
check("the same name with another size: not a move", scan.find_moves(ROOT, entries, rows, hash_file=lambda p, s: "h") == [])
rows = [{"id": 1, "size": 10, "mtime": 5.0, "name": "x.mp4", "sample_hash": "h"}, {"id": 2, "size": 10, "mtime": 6.0, "name": "y.mp4", "sample_hash": "h"}]
entries = [("k1", (10, 900.0, "n/a.mp4"))]
pairs = scan.find_moves(ROOT, entries, rows, hash_file=lambda p, s: "h")
check("one file, two rows with its bytes: paired once", len(pairs) == 1)

shutil.rmtree(WORK, ignore_errors=True)
print(f"engine units: {passed} checks passed, {failed} failed")
sys.exit(0 if failed == 0 else 1)
