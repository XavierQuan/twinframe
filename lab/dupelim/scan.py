"""Scan orchestrator: inventory, priorities and resumable quick-pass workers.

Usage:
  python -m dupelim.scan inventory --root DIR [--listing TSV]
  python -m dupelim.scan run [--workers 3] [--max-size-mb 600] [--hours 6]
  python -m dupelim.scan status
"""
import argparse
import json
import collections
import multiprocessing as mp
import os
import shutil
import sys
import time
import traceback
import unicodedata

from . import config, db
from .extract import ExtractError, process_file
from .names import NameIndex, same_title, title_code

# Files the engine works on: not in the quarantine folder and not deleted from it (see the `removals` table).
ACTIVE = "id NOT IN (SELECT file_id FROM removals WHERE restored_at IS NULL)"


def _nfc(s):
    return unicodedata.normalize("NFC", s)


SET_ASIDE_REMOVED = "#removed-"      # appended, with the file id, to the path of a removed file whose place a new file took
SET_ASIDE_GONE = "#gone-"            # the same for a file that vanished and whose place a put-back file took


def _heal_set_aside(con, root, removed):
    """A removed file that was set aside and has since been put back gets its real path again."""
    rows = con.execute("SELECT id, rel_path FROM files WHERE root=? AND path LIKE ?", (root, "%" + SET_ASIDE_REMOVED + "%")).fetchall()
    for r in rows:
        if r["id"] in removed:
            continue
        real = os.path.join(root, r["rel_path"])
        con.execute("BEGIN")
        other = con.execute("SELECT id FROM files WHERE path=?", (real,)).fetchone()
        if other:
            # The app only puts a file back when nothing is at its place, so the file that took the place is gone.
            con.execute("UPDATE files SET path=?, status='missing' WHERE id=?", (real + SET_ASIDE_GONE + str(other["id"]), other["id"]))
        con.execute("UPDATE files SET path=? WHERE id=?", (real, r["id"]))
        con.execute("COMMIT")


MTIME_SLACK = 2.0       # seconds: network shares and FAT-style volumes round modification times


def find_moves(root, new, gone, hash_file=None):
    """Pairs of (row, listing entry) for files that were moved or renamed inside the library folder.

    `new` are listing entries (key, (size, mtime, rel)) with no row at their path; `gone` are rows of files
    that are not at their path any more (already `missing` or not). A pair needs the same size in bytes and
    then either the same modification time, with one candidate on each side or the same file name to tell
    them apart, or the same sample hash (three megabytes from start, middle and end, as stored at analysis).
    The hash is read only where the time does not settle it, so a folder that was moved costs one listing.
    Nothing is paired on a name alone, and a file can be paired only once."""
    if hash_file is None:
        from .sample import quick_hash as hash_file
    by_size = collections.defaultdict(lambda: ([], []))
    for r in gone:
        by_size[r["size"]][0].append(r)
    for key, v in new:
        if v[0] in by_size:
            by_size[v[0]][1].append((key, v))
    moves = []
    for size, (rows, entries) in by_size.items():
        if not rows or not entries:
            continue
        rows, entries = list(rows), list(entries)

        def take(r, e):
            moves.append((r, e))
            rows.remove(r)
            entries.remove(e)

        # 1. the same time; one on each side, or the same name among several
        for r in list(rows):
            same_time = [e for e in entries if abs((r["mtime"] or 0) - e[1][1]) <= MTIME_SLACK]
            rows_same_time = [x for x in rows if any(abs((x["mtime"] or 0) - e[1][1]) <= MTIME_SLACK for e in same_time)]
            if len(same_time) == 1 and len(rows_same_time) == 1:
                take(r, same_time[0])
                continue
            named = [e for e in same_time if os.path.basename(e[1][2]) == r["name"]]
            if len(named) == 1 and sum(1 for x in rows if x["name"] == r["name"]) == 1:
                take(r, named[0])
        # 2. what is left: the bytes decide, where a sample hash was stored
        hashes = {}
        for r in list(rows):
            if not r["sample_hash"]:
                continue
            for e in list(entries):
                if e[0] not in hashes:
                    try:
                        hashes[e[0]] = hash_file(os.path.join(root, e[1][2]), size)
                    except OSError:
                        hashes[e[0]] = None
                if hashes[e[0]] == r["sample_hash"]:
                    take(r, e)
                    break
    return moves


def inventory(con, root, dry_run=False, on_progress=None):
    """List the library folder and bring the file table in line with it. Returns a one-line summary.

    New files are added. A file whose size changed is analysed again. A file that is no longer at its path is
    marked `missing`, and comes back when it reappears. A file that was moved or renamed inside the library
    keeps its row, and with it its analysis, the owner's marks and verdicts, and its place in groups
    (`find_moves`). Folders whose names start with a dot are skipped, which keeps the quarantine folder out.
    Paths are compared in one Unicode form, because a network share may hand back another form than the one
    stored."""
    root = os.path.abspath(root)
    if not os.path.isdir(root):
        raise RuntimeError(f"the library folder is not reachable: {root}")
    found = {}
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = [d for d in dirnames if not d.startswith((".", "@", "#recycle"))]
        for fn in filenames:
            if fn.startswith("._") or os.path.splitext(fn)[1].lower() not in config.VIDEO_EXTS:
                continue
            full = os.path.join(dirpath, fn)
            try:
                st = os.stat(full)
            except OSError:
                continue
            if st.st_size > 0:
                rel = os.path.relpath(full, root)
                found[_nfc(rel)] = (st.st_size, st.st_mtime, rel)
                if on_progress and len(found) % 200 == 0:
                    on_progress(len(found))
    removed = {r[0] for r in con.execute("SELECT file_id FROM removals WHERE restored_at IS NULL")}
    if not dry_run:
        _heal_set_aside(con, root, removed)
    # Rows set aside (see below) stand for files that are no longer at their path: they take no part in the listing.
    known = {_nfc(r["rel_path"]): r for r in con.execute(
        "SELECT id, rel_path, name, size, mtime, status, finished_at, sha256, sample_hash, n_frames FROM files "
        "WHERE root=? AND path NOT LIKE ? AND path NOT LIKE ?",
        (root, "%" + SET_ASIDE_REMOVED + "%", "%" + SET_ASIDE_GONE + "%"))}
    # A file found where a removed file used to be is a new file. The removed file's row keeps its story under a
    # path of its own, so that the new file can have a row like any other.
    reused = [k for k in found if k in known and known[k]["id"] in removed]
    if not dry_run and reused:
        con.execute("BEGIN")
        for k in reused:
            r = known.pop(k)
            con.execute("UPDATE files SET path=? WHERE id=?", (os.path.join(root, r["rel_path"]) + SET_ASIDE_REMOVED + str(r["id"]), r["id"]))
        con.execute("COMMIT")
    elif dry_run:
        for k in reused:
            known.pop(k)
    new = [(k, v) for k, v in found.items() if k not in known]
    changed = [(known[k], v) for k, v in found.items() if k in known and known[k]["id"] not in removed and known[k]["size"] != v[0]]
    back = [known[k] for k in found if k in known and known[k]["status"] == "missing" and known[k]["id"] not in removed]
    away = [r for k, r in known.items() if k not in found and r["id"] not in removed]
    moves = find_moves(root, new, away)
    moved_keys = {e[0] for _, e in moves}
    moved_ids = {r["id"] for r, _ in moves}
    new = [(k, v) for k, v in new if k not in moved_keys]
    gone = [r for r in away if r["status"] != "missing" and r["id"] not in moved_ids]
    # a share that is half mounted lists few files: never conclude from that that the library was emptied
    keep_gone = bool(known) and len(gone) > max(50, 0.2 * len(known))
    summary = (f"{len(found)} video files listed; {len(new)} new" + (f" ({len(reused)} at the place of a removed file)" if reused else "")
               + (f", {len(moves)} moved or renamed" if moves else "")
               + f", {len(changed)} changed in size, {len(back)} back, "
               f"{len(gone)} no longer there" + (" (too many to believe: none marked missing)" if keep_gone else ""))
    if dry_run:
        return summary
    tables = {r[0] for r in con.execute("SELECT name FROM sqlite_master WHERE type='table'")}
    has_sampled = any(r[1] == "sampled_at" for r in con.execute("PRAGMA table_info(files)"))
    con.execute("BEGIN")
    for key, (size, mtime, rel) in new:
        con.execute("INSERT INTO files(path, root, rel_path, name, ext, size, mtime) VALUES(?,?,?,?,?,?,?) ON CONFLICT(path) DO NOTHING",
                    (os.path.join(root, rel), root, rel, os.path.basename(rel), os.path.splitext(rel)[1].lower(), size, mtime))
    for r, (size, mtime, rel) in changed:
        con.execute("UPDATE files SET size=?, mtime=?, status='pending', attempts=0, error=NULL, sha256=NULL, sample_hash=NULL, "
                    "n_frames=NULL, n_audio_items=NULL, finished_at=NULL WHERE id=?", (size, mtime, r["id"]))
        if has_sampled:
            con.execute("UPDATE files SET sampled_at=NULL WHERE id=?", (r["id"],))
        for t in ("frames", "audio_fp", "embeddings", "samples"):
            if t in tables:
                con.execute(f"DELETE FROM {t} WHERE file_id=?", (r["id"],))
    for r in back:
        analysed = r["finished_at"] and (r["sha256"] or r["n_frames"] is not None)
        con.execute("UPDATE files SET status=? WHERE id=?", ("done" if analysed else "pending", r["id"]))
    for r, (key, (size, mtime, rel)) in moves:
        status = r["status"]
        if status == "missing":
            status = "done" if r["finished_at"] and (r["sha256"] or r["n_frames"] is not None) else "pending"
        con.execute("UPDATE files SET path=?, rel_path=?, name=?, ext=?, mtime=?, status=? WHERE id=?",
                    (os.path.join(root, rel), rel, os.path.basename(rel), os.path.splitext(rel)[1].lower(), mtime, status, r["id"]))
    if moves:
        db.log(con, "moved", f"{len(moves)} files moved or renamed inside the library; ids "
               + ",".join(str(r["id"]) for r, _ in moves[:200]) + (" and more" if len(moves) > 200 else ""))
    if not keep_gone:
        con.executemany("UPDATE files SET status='missing' WHERE id=?", [(r["id"],) for r in gone])
    con.execute("COMMIT")
    set_priorities(con)
    db.set_meta(con, "root", root)
    db.set_meta(con, "inventory_at", time.time())
    db.log(con, "inventory", summary)
    return summary


def cmd_inventory(args):
    con = db.connect()
    db.init(con)
    root = os.path.abspath(args.root)
    rows = []
    if not args.listing:
        print("inventory:", inventory(con, root, dry_run=args.dry_run))
        return
    if args.listing:
        for line in open(args.listing, encoding="utf-8", errors="replace"):
            p = line.rstrip("\n").split("\t", 2)
            if len(p) != 3:
                continue
            rel = p[2][2:] if p[2].startswith("./") else p[2]
            rows.append((int(p[0]), float(p[1]), rel))
    else:
        for dirpath, dirnames, filenames in os.walk(root):
            dirnames[:] = [d for d in dirnames if not d.startswith((".", "@", "#recycle"))]
            for fn in filenames:
                if fn.startswith("._") or fn == ".DS_Store":
                    continue
                full = os.path.join(dirpath, fn)
                try:
                    st = os.stat(full)
                except OSError:
                    continue
                rows.append((st.st_size, st.st_mtime, os.path.relpath(full, root)))
    n = 0
    con.execute("BEGIN")
    for size, mtime, rel in rows:
        ext = os.path.splitext(rel)[1].lower()
        if ext not in config.VIDEO_EXTS or size <= 0:
            continue
        con.execute(
            "INSERT INTO files(path, root, rel_path, name, ext, size, mtime) VALUES(?,?,?,?,?,?,?) "
            "ON CONFLICT(path) DO UPDATE SET size=excluded.size, mtime=excluded.mtime",
            (os.path.join(root, rel), root, rel, os.path.basename(rel), ext, size, mtime))
        n += 1
    con.execute("COMMIT")
    set_priorities(con)
    db.set_meta(con, "root", root)
    db.set_meta(con, "inventory_at", time.time())
    db.log(con, "inventory", f"{n} video files under {root}")
    tot = con.execute("SELECT COUNT(*), SUM(size) FROM files").fetchone()
    pr = con.execute("SELECT priority, COUNT(*), SUM(size) FROM files GROUP BY priority ORDER BY priority DESC").fetchall()
    print(f"inventory: {tot[0]} files, {tot[1] / 1024 ** 4:.2f} TiB")
    for p, c, s in pr:
        print(f"  priority {p}: {c} files, {s / 1024 ** 3:.0f} GiB")


def set_priorities(con):
    """Likely duplicates first: identical names in different places, then identical sizes."""
    rows = con.execute(f"SELECT id, name, size FROM files WHERE status != 'missing' AND {ACTIVE}").fetchall()
    by_name, by_size = collections.defaultdict(list), collections.defaultdict(list)
    for r in rows:
        stem = os.path.splitext(r["name"])[0].lower()
        if len(stem) >= 4:
            by_name[stem].append(r["id"])
        by_size[r["size"]].append(r["id"])
    pri = {}
    for ids in by_size.values():
        if len(ids) > 1:
            for i in ids:
                pri[i] = 90
    for ids in by_name.values():
        if len(ids) > 1:
            for i in ids:
                pri[i] = 100
    con.execute("BEGIN")
    con.execute("UPDATE files SET priority=0 WHERE priority != 200")      # 200 marks files queued for a full read: keep it
    con.executemany("UPDATE files SET priority=? WHERE id=? AND priority != 200", [(p, i) for i, p in pri.items()])
    con.execute("COMMIT")


def claim(con, max_size, max_priority_size, min_priority=0):
    con.execute("BEGIN IMMEDIATE")
    r = con.execute(
        f"SELECT id, path, size, attempts FROM files WHERE status='pending' AND attempts < 2 AND {ACTIVE} AND priority >= ? "
        "AND (size <= ? OR (priority >= 90 AND size <= ?)) ORDER BY priority DESC, size ASC LIMIT 1",
        (min_priority, max_size, max_priority_size)).fetchone()
    if r is None:
        con.execute("COMMIT")
        return None
    con.execute("UPDATE files SET status='running', started_at=?, attempts=attempts+1, error=NULL WHERE id=?", (time.time(), r["id"]))
    con.execute("COMMIT")
    return r


def store(con, file_id, res):
    con.execute("BEGIN IMMEDIATE")
    con.execute(
        "UPDATE files SET duration=?, container=?, vcodec=?, width=?, height=?, fps=?, bitrate=?, rotation=?, acodec=?, audio_tracks=?, "
        "channels=?, sample_rate=?, tags_json=?, status='done', error=?, finished_at=?, extract_seconds=?, sample_hash=?, sha256=?, "
        "n_frames=?, n_audio_items=? WHERE id=?",
        (res["duration"], res["container"], res["vcodec"], res["width"], res["height"], res["fps"], res["bitrate"], res["rotation"],
         res["acodec"], res["audio_tracks"], res["channels"], res["sample_rate"], res["tags_json"], res["warning"], time.time(),
         res["extract_seconds"], res["sample_hash"], res["sha256"], res["n_frames"], res["n_audio_items"], file_id))
    con.execute("INSERT OR REPLACE INTO audio_fp(file_id, fp, fp_fast, fp_slow) VALUES(?,?,?,?)",
                (file_id, res["fp"], res["fp_fast"], res["fp_slow"]))
    con.execute("INSERT OR REPLACE INTO frames(file_id, n, width, height, pts, pdq, quality, offsets, pack_path) VALUES(?,?,?,?,?,?,?,?,?)",
                (file_id, res["n_frames"], res["frame_w"], res["frame_h"], res["pts"], res["pdq"], res["quality"], res["offsets"], res["pack_path"]))
    # a file that was sampled earlier has embeddings for its few sample frames: they no longer belong to these frames
    if con.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name='embeddings'").fetchone():
        con.execute("DELETE FROM embeddings WHERE file_id=?", (file_id,))
    con.execute("COMMIT")


def worker(wid, max_size, max_priority_size, deadline, min_priority=0):
    con = db.connect()
    logf = open(config.LOG_DIR / f"worker-{wid}.log", "a", buffering=1)
    root = db.get_meta(con, "root")
    while True:
        if config.STOP_FILE.exists() or time.time() > deadline:
            break
        if shutil.disk_usage(config.DATA_DIR).free < config.MIN_FREE_BYTES:
            logf.write(f"{time.strftime('%H:%M:%S')} stopping: local disk nearly full\n")
            break
        if root and not os.path.isdir(root):
            logf.write(f"{time.strftime('%H:%M:%S')} library root not reachable; waiting\n")
            time.sleep(30)
            continue
        r = claim(con, max_size, max_priority_size, min_priority)
        if r is None:
            break
        fid, path, size = r["id"], r["path"], r["size"]
        direct = r["attempts"] >= 1          # a second try reads the file the earlier way, without the in-memory feeder
        t0 = time.time()
        try:
            res = process_file(path, size, fid, direct=direct)
            store(con, fid, res)
            fed = res.get("feeder")
            how = " direct" if direct else f" seeks={fed[1]} outside={fed[0] / 1e6:.0f}MB" if fed else ""
            logf.write(f"{time.strftime('%H:%M:%S')} ok {fid} {size / 1e6:.0f} MB in {time.time() - t0:.1f} s"
                       f" frames={res['n_frames']} audio={res['n_audio_items']}{how}{' WARN ' + res['warning'] if res['warning'] else ''}\n")
        except ExtractError as e:
            if root and not os.path.isdir(root):
                con.execute("UPDATE files SET status='pending', attempts=attempts-1 WHERE id=?", (fid,))
                continue
            con.execute("UPDATE files SET status='failed', error=?, finished_at=? WHERE id=?", (str(e)[:400], time.time(), fid))
            logf.write(f"{time.strftime('%H:%M:%S')} FAIL {fid}: {e}\n")
        except Exception as e:  # noqa: BLE001
            con.execute("UPDATE files SET status='failed', error=?, finished_at=? WHERE id=?", (f"{type(e).__name__}: {e}"[:400], time.time(), fid))
            logf.write(f"{time.strftime('%H:%M:%S')} CRASH {fid}: {traceback.format_exc()}\n")


def cmd_run(args):
    config.LOG_DIR.mkdir(parents=True, exist_ok=True)
    config.FRAMES_DIR.mkdir(parents=True, exist_ok=True)
    con = db.connect()
    db.init(con)
    con.execute("UPDATE files SET status='pending' WHERE status='running'")
    if args.retry_failed:
        con.execute("UPDATE files SET status='pending', attempts=0 WHERE status='failed'")
    if config.STOP_FILE.exists():
        config.STOP_FILE.unlink()
    deadline = time.time() + args.hours * 3600
    db.set_meta(con, "scan_started_at", time.time())
    db.set_meta(con, "scan_deadline", deadline)
    db.set_meta(con, "scan_workers", args.workers)
    db.set_meta(con, "scan_max_size", args.max_size_mb * 1e6)
    db.set_meta(con, "scan_max_priority_size", args.max_priority_size_mb * 1e6)
    db.set_meta(con, "scan_min_priority", args.min_priority)
    db.set_meta(con, "scan_state", "running")
    db.set_meta(con, "scan_pid", os.getpid())
    db.log(con, "scan_start", f"workers={args.workers} max_size_mb={args.max_size_mb} hours={args.hours}")
    procs = [mp.Process(target=worker, args=(i, args.max_size_mb * 1e6, args.max_priority_size_mb * 1e6, deadline, args.min_priority))
             for i in range(args.workers)]
    for p in procs:
        p.start()
    for p in procs:
        p.join()
    done = con.execute("SELECT COUNT(*) FROM files WHERE status='done'").fetchone()[0]
    db.set_meta(con, "scan_state", "stopped")
    db.set_meta(con, "scan_stopped_at", time.time())
    db.log(con, "scan_stop", f"done={done}")
    print(f"scan finished: {done} files done")


def cmd_queue_matched(args):
    """Top priority (200) for the files that are worth reading in full although they are large:

    - files that matched on samples only, so that the match can be confirmed;
    - files whose name carries the same title code as another file (ABCD-123-C and ABCD-123-LTX) that they are
      not confidently linked to. Samples only compare files of nearly equal length, and versions of one title
      often differ by an intro or an ending;
    - files whose names have the same words and the same numbers as another file's (see names.py);
    - files the sampler could not read (an ffprobe that timed out, for one): without samples they are compared
      with nothing, and the full read has a fallback for such files that the sampler lacks."""
    con = db.connect()
    db.init(con)
    ids, confident = set(), set()
    for r in con.execute("SELECT a, b, confidence, evidence_json FROM pairs WHERE confidence >= 0.5"):
        ev = json.loads(r["evidence_json"] or "{}")
        if ev.get("sampled") or any("sampled megabytes" in n for n in ev.get("notes", [])):
            ids.update((r["a"], r["b"]))
        elif r["confidence"] >= 0.7:
            confident.add((r["a"], r["b"]))
    n_sampled = len(ids)
    by_code = collections.defaultdict(list)
    for r in con.execute(f"SELECT id, name, status FROM files WHERE status IN ('done', 'pending', 'running') AND {ACTIVE}"):
        code, _ = title_code(r["name"])
        if code:
            by_code[code].append(r)
    for same in by_code.values():
        for i in range(len(same)):
            for j in range(i + 1, len(same)):
                a, b = same[i], same[j]
                if a["status"] == "done" and b["status"] == "done":
                    continue                    # both read in full already: their content has had its say
                if same_title(a["name"], b["name"]) and (min(a["id"], b["id"]), max(a["id"], b["id"])) not in confident:
                    ids.update((a["id"], b["id"]))
    n_code = len(ids) - n_sampled
    active = {r["id"]: r for r in con.execute(f"SELECT id, name, status FROM files WHERE status IN ('done', 'pending', 'running') AND {ACTIVE}")}
    for a, b in NameIndex({i: r["name"] for i, r in active.items()}).candidates():
        if not (active[a]["status"] == "done" and active[b]["status"] == "done") and (a, b) not in confident:
            ids.update((a, b))
    unsampled = {r[0] for r in con.execute(f"SELECT id FROM files WHERE status = 'pending' AND sampled_at IS NOT NULL AND duration IS NULL "
                                           f"AND error LIKE 'sample:%' AND {ACTIVE}")}
    n_names = len(ids) - n_sampled - n_code
    ids |= unsampled
    rows = [r for r in con.execute("SELECT id, size, status FROM files") if r["id"] in ids and r["status"] == "pending"]
    con.execute("BEGIN")
    con.executemany("UPDATE files SET priority=200 WHERE id=?", [(r["id"],) for r in rows])
    con.execute("COMMIT")
    print(f"queued {len(rows)} files, {sum(r['size'] for r in rows) / 1e9:.1f} GB, for a full read "
          f"(files proposed: {n_sampled} by sample-based matches, {n_code} more by a shared title code, {n_names} more by similar names, "
          f"{len(unsampled)} that could not be sampled)")


def cmd_status(args):
    con = db.connect(readonly=True)
    for r in con.execute("SELECT status, COUNT(*) c, SUM(size) s, SUM(duration) d FROM files GROUP BY status"):
        print(f"{r['status']:8s} {r['c']:6d} files {(r['s'] or 0) / 1024 ** 3:9.1f} GiB {(r['d'] or 0) / 3600:8.1f} h")
    r = con.execute("SELECT COUNT(*) c, SUM(size) s, MIN(started_at) t0, MAX(finished_at) t1 FROM files WHERE status='done'").fetchone()
    if r["c"] and r["t1"] and r["t0"] and r["t1"] > r["t0"]:
        dt = r["t1"] - r["t0"]
        print(f"rate: {r['c'] / dt * 60:.1f} files/min, {r['s'] / dt / 1e6:.0f} MB/s over {dt / 60:.0f} min")
    for r in con.execute("SELECT error, COUNT(*) c FROM files WHERE status='failed' GROUP BY error ORDER BY c DESC LIMIT 5"):
        print(f"  failed x{r['c']}: {r['error']}")


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    a = sub.add_parser("inventory")
    a.add_argument("--root", required=True)
    a.add_argument("--listing")
    a.add_argument("--dry-run", action="store_true", help="report what a listing would change, and change nothing")
    a.set_defaults(fn=cmd_inventory)
    a = sub.add_parser("run")
    a.add_argument("--workers", type=int, default=3)
    a.add_argument("--max-size-mb", type=float, default=600)
    a.add_argument("--max-priority-size-mb", type=float, default=6000)
    a.add_argument("--hours", type=float, default=6)
    a.add_argument("--retry-failed", action="store_true")
    a.add_argument("--min-priority", type=int, default=0, help="only files with at least this priority (200 = matched on samples)")
    a.set_defaults(fn=cmd_run)
    a = sub.add_parser("queue-matched")
    a.set_defaults(fn=cmd_queue_matched)
    a = sub.add_parser("status")
    a.set_defaults(fn=cmd_status)
    args = ap.parse_args()
    args.fn(args)


if __name__ == "__main__":
    mp.set_start_method("spawn")
    main()
