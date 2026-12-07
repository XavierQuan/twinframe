#!/usr/bin/env python3
"""Checks a removal, a put back or a permanent deletion made with the app against the disk, READ-ONLY.

It opens the live database for reading only and only reads the library folder: it lists folders, stats files
and, for the hash, reads them. It never creates, moves, renames or deletes anything, on the NAS or in the
database. File names and paths are never printed: files are named by their id in the database.

Usage: removal_review.py [--no-hash] [--max-hash-gb 12] [--state FILE] [--data DIR]
  --state FILE   remember the free space and the ledger between calls, to say what changed since the last call
"""
import argparse
import hashlib
import json
import os
import sqlite3
import stat
import sys
import time
import unicodedata

_SUPPORT = os.path.expanduser("~/Library/Application Support")
DATA = os.path.join(_SUPPORT, "Twinframe")
if not os.path.exists(DATA) and os.path.exists(os.path.join(_SUPPORT, "DupEliminator")):
    DATA = os.path.join(_SUPPORT, "DupEliminator")        # the app's earlier name
DB = DATA + "/library.sqlite"
QUARANTINE = ".twinframe-quarantine"

ap = argparse.ArgumentParser()
ap.add_argument("--no-hash", action="store_true")
ap.add_argument("--max-hash-gb", type=float, default=12)
ap.add_argument("--state")
ap.add_argument("--data", help="another data folder than the live one (the local test library)")
args = ap.parse_args()
if args.data:
    DATA = args.data
    DB = DATA + "/library.sqlite"

try:
    con = sqlite3.connect(f"file:{DB}?mode=ro", uri=True, timeout=30)
    con.execute("SELECT 1 FROM meta LIMIT 1").fetchone()
except sqlite3.Error:
    con = sqlite3.connect(DB, timeout=30)
    con.execute("PRAGMA query_only = ON")
con.row_factory = sqlite3.Row

problems = []
passed = 0


def check(name, ok, detail=""):
    global passed
    if ok:
        passed += 1
        print(f"ok    {name}")
    else:
        problems.append(name)
        print(f"FAIL  {name}  {detail}")


def lstat(path):
    try:
        return os.lstat(path)
    except OSError:
        return None


def nfc(text):
    return unicodedata.normalize("NFC", text)


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:                      # opened for reading only
        for block in iter(lambda: f.read(8 << 20), b""):
            h.update(block)
    return h.hexdigest()


def hashed(path, size, recorded, what):
    """Compares the file's SHA-256 with the one recorded when it was analysed. None when not compared."""
    if args.no_hash or not recorded or size > args.max_hash_gb * 1e9:
        return None
    t = time.time()
    same = sha256(path) == recorded
    print(f"      hashed {what}: {size / 1e9:.2f} GB in {time.time() - t:.0f} s")
    return same


root = con.execute("SELECT value FROM meta WHERE key = 'root'").fetchone()[0]
quarantine = os.path.join(root, QUARANTINE)
check("the library folder is reachable", os.path.isdir(root))
if problems:
    sys.exit(1)
vfs = os.statvfs(root)
free = vfs.f_bavail * vfs.f_frsize
root_dev = os.stat(root).st_dev

files = {r["id"]: r for r in con.execute(
    "SELECT id, path, rel_path, size, sha256, status FROM files WHERE id IN (SELECT file_id FROM removals) "
    "OR id IN (SELECT kept_file_id FROM removals)")}
ledger = list(con.execute("SELECT file_id, original_path, quarantine_path, size, kept_file_id, removed_at, restored_at, purged_at FROM removals ORDER BY removed_at"))
in_q = [r for r in ledger if r["restored_at"] is None and r["purged_at"] is None]
restored = [r for r in ledger if r["restored_at"] is not None]
purged = [r for r in ledger if r["restored_at"] is None and r["purged_at"] is not None]
print(f"ledger: {len(ledger)} rows: {len(in_q)} in quarantine, {len(restored)} put back, {len(purged)} deleted for good")
print(f"free space on the library's volume: {free / 1e9:.2f} GB")

for r in ledger:
    fid, f = r["file_id"], files.get(r["file_id"])
    tag = f"file {fid}"
    if f is None:
        check(f"{tag}: the ledger row belongs to a file in the database", False)
        continue
    expected_original = os.path.join(root, f["rel_path"])
    check(f"{tag}: the recorded original path is the file's place in the library", nfc(r["original_path"]) == nfc(expected_original))
    q = r["quarantine_path"]
    q_rel = os.path.relpath(q, quarantine)
    stem, ext = os.path.splitext(f["rel_path"])
    plain = nfc(q_rel) == nfc(f["rel_path"])
    numbered = nfc(q_rel).startswith(nfc(stem) + " (") and nfc(q_rel).endswith(")" + nfc(ext))
    check(f"{tag}: the quarantine path is inside the quarantine folder, under the same relative path", not q_rel.startswith("..") and (plain or numbered))
    check(f"{tag}: the recorded size is the size the file had when it was analysed", r["size"] == f["size"])
    kept = files.get(r["kept_file_id"])
    so, sq = lstat(r["original_path"]), lstat(q)
    if r["restored_at"] is not None:
        check(f"{tag}: put back: it is at its original place, a regular file of the recorded size",
              so is not None and stat.S_ISREG(so.st_mode) and so.st_size == r["size"])
        check(f"{tag}: put back: nothing is left at its quarantine path", sq is None)
        if so is not None:
            same = hashed(r["original_path"], so.st_size, f["sha256"], tag)
            if same is not None:
                check(f"{tag}: put back: its bytes are the ones analysed (SHA-256)", same)
        continue
    check(f"{tag}: it is no longer at its original place", so is None)
    if r["purged_at"] is None:
        check(f"{tag}: in quarantine: a regular file of the recorded size is at the quarantine path",
              sq is not None and stat.S_ISREG(sq.st_mode) and sq.st_size == r["size"], f"{None if sq is None else sq.st_size} vs {r['size']}")
        if sq is not None:
            check(f"{tag}: in quarantine: on the same volume as the library", sq.st_dev == root_dev)
            same = hashed(q, sq.st_size, f["sha256"], tag)
            if same is not None:
                check(f"{tag}: in quarantine: its bytes are the ones analysed (SHA-256)", same)
    else:
        check(f"{tag}: deleted for good: nothing is left at its quarantine path", sq is None)
        check(f"{tag}: deleted for good: recorded after the removal", r["purged_at"] >= r["removed_at"])
    # the copy that stays
    if kept is None:
        check(f"{tag}: a kept copy is recorded", False)
        continue
    ktag = f"kept copy {kept['id']} of file {fid}"
    sk = lstat(kept["path"])
    kept_removed = con.execute("SELECT 1 FROM removals WHERE file_id = ? AND restored_at IS NULL", (kept["id"],)).fetchone()
    check(f"{ktag}: it is in the library, a regular file of the size analysed, and not itself removed",
          sk is not None and stat.S_ISREG(sk.st_mode) and sk.st_size == kept["size"] and kept_removed is None and kept["status"] == "done")
    if sk is not None:
        same = hashed(kept["path"], sk.st_size, kept["sha256"], ktag)
        if same is not None:
            check(f"{ktag}: its bytes are the ones analysed (SHA-256)", same)
    link = con.execute("SELECT relation, confidence, exact FROM pairs WHERE a = ? AND b = ?", (min(fid, kept["id"]), max(fid, kept["id"]))).fetchone()
    if link is not None:
        print(f"      link between them: {link['relation']}, confidence {link['confidence']:.2f}, same bytes: {'yes' if link['exact'] else 'no'}")
        if link["exact"]:
            check(f"{ktag}: recorded with the same SHA-256 as the removed file", bool(kept["sha256"]) and kept["sha256"] == f["sha256"])
    else:
        print("      (the matcher has run since: the pair is no longer listed)")

# the quarantine folder against the ledger
on_disk = {}
if os.path.isdir(quarantine):
    for folder, _, names in os.walk(quarantine):
        for name in names:
            if name == ".DS_Store" or name.startswith("._"):
                continue
            p = os.path.join(folder, name)
            on_disk[nfc(p)] = os.lstat(p).st_size
expected = {nfc(r["quarantine_path"]): r["size"] for r in in_q}
check("the quarantine folder holds exactly the files the ledger says are in it", on_disk == expected,
      f"{len(on_disk)} on disk, {len(expected)} in the ledger, {len(set(on_disk) ^ set(expected))} differ")
if not in_q:
    empty_dirs = sum(1 for _ in os.walk(quarantine)) if os.path.isdir(quarantine) else 0
    print(f"quarantine folder: {'not there' if empty_dirs == 0 else f'there, with {empty_dirs} folder(s) and no file'}")

# the database
moved_ids = [r["file_id"] for r in ledger if r["restored_at"] is None]
if moved_ids:
    marks = con.execute(f"SELECT COUNT(*) FROM decisions WHERE file_id IN ({','.join(map(str, moved_ids))})").fetchone()[0]
    check("no decision is left on a removed file", marks == 0, f"{marks}")
events = {r[0]: r[1] for r in con.execute("SELECT event, COUNT(*) FROM run_log WHERE event IN ('removed', 'restored', 'purged') GROUP BY event")}
print(f"log events: removed {events.get('removed', 0)}, restored {events.get('restored', 0)}, purged {events.get('purged', 0)}")
check("the log has an event for every removal, put back and deletion",
      events.get("removed", 0) >= len(ledger) and events.get("restored", 0) >= len(restored) and events.get("purged", 0) == len(purged))
missing = con.execute("SELECT COUNT(*) FROM files WHERE status = 'missing'").fetchone()[0]
print(f"files the engine has marked missing: {missing}")

if args.state:
    now = {"free": free, "in_quarantine": sorted(r["file_id"] for r in in_q), "restored": sorted(r["file_id"] for r in restored),
           "purged": sorted(r["file_id"] for r in purged), "purged_bytes": sum(r["size"] for r in purged), "at": time.time()}
    if os.path.exists(args.state):
        was = json.load(open(args.state))
        gained = now["free"] - was["free"]
        newly = now["purged_bytes"] - was.get("purged_bytes", 0)
        print(f"since the last check: free space {gained / 1e9:+.2f} GB; deleted for good since then {newly / 1e9:.2f} GB")
        if newly > 0:
            # other writers on the NAS may change the free space too: allow 2% or 50 MB
            check("the volume gained about the size of what was deleted for good", abs(gained - newly) <= max(0.02 * newly, 50e6),
                  f"gained {gained / 1e9:.2f} GB, deleted {newly / 1e9:.2f} GB")
    json.dump(now, open(args.state, "w"))

print(f"{passed} checks passed, {len(problems)} failed")
sys.exit(1 if problems else 0)
