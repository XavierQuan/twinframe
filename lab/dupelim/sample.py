"""Sampled pass for files the full scan has not reached: probe, then short samples by seeking.

  python -m dupelim.sample run [--min-size-mb 1000] [--threads 3] [--hours 5]     three samples per file, largest files first
  python -m dupelim.sample verify [--hours 5]                                     six more samples for files that already matched

For each file it reads the header and three megabytes for a quick content hash, then at fixed
fractions of the running time it fingerprints 20 seconds of audio and stores one frame. That reads
a few percent of the file. The matcher compares samples between files of similar length; files that
match get six more samples so the link rests on nine points; a full scan confirms later.
"""
import argparse
import concurrent.futures
import hashlib
import io
import os
import subprocess
import time

import numpy as np
from PIL import Image

from . import config, db
from .chromaprint import Fingerprinter
from .extract import ExtractError, frame_size, probe
from .pdq import pdq_batch

PRIMARY = (0.2, 0.5, 0.8)                       # sample index 0..2
EXTRA = (0.1, 0.3, 0.4, 0.6, 0.7, 0.9)          # sample index 3..8, taken only for files that matched
FRACTIONS = PRIMARY + EXTRA
SNIP = 20.0

SCHEMA = """
CREATE TABLE IF NOT EXISTS samples (
    file_id INTEGER NOT NULL,
    k INTEGER NOT NULL,
    t REAL NOT NULL,
    fp BLOB,
    PRIMARY KEY (file_id, k)
);
"""


def init(con):
    con.executescript(SCHEMA)
    try:
        con.execute("ALTER TABLE files ADD COLUMN sampled_at REAL")
    except Exception:  # noqa: BLE001  (column already there)
        pass


def quick_hash(path, size):
    """Same formula as the full scan's sample_hash: the size plus three megabytes from start, middle and end."""
    h = hashlib.sha256(str(size).encode())
    with open(path, "rb", buffering=0) as f:
        for off in (0, max(0, size // 2 - 512 * 1024), max(0, size - 1024 * 1024)):
            f.seek(off)
            h.update(f.read(1024 * 1024))
    return h.hexdigest()


def sample_file(path, size, file_id, tmpdir, ks=(0, 1, 2)):
    info, has_v, has_a, sar = probe(path)
    dur = info.get("duration") or 0.0
    snippets, jpegs, pts = [], [], []
    fw = fh = None
    if dur >= 60 and has_a:
        if has_v:
            fw, fh = frame_size(info["width"], info["height"], info.get("rotation"), sar)
        for k in ks:
            t = FRACTIONS[k] * dur
            jpg = os.path.join(tmpdir, f"{file_id}_{k}.jpg")
            cmd = [config.FFMPEG, "-nostdin", "-hide_banner", "-loglevel", "error", "-ss", f"{t:.3f}", "-t", str(SNIP), "-i", path,
                   "-map", "0:a:0", "-vn", "-ac", "1", "-ar", str(config.AUDIO_RATE), "-f", "s16le", "pipe:1"]
            if has_v:
                cmd += ["-map", "0:V:0", "-an", "-frames:v", "1", "-update", "1", "-vf", f"scale={fw}:{fh}:flags=bilinear,setsar=1", "-q:v", "4", "-y", jpg]
            try:
                p = subprocess.run(cmd, capture_output=True, timeout=240)
            except subprocess.TimeoutExpired:
                raise ExtractError("sample: timeout")
            pcm = p.stdout
            if len(pcm) >= 2 * config.AUDIO_RATE * 10:
                fp = Fingerprinter(config.AUDIO_RATE)
                fp.feed(pcm[:len(pcm) // 2 * 2])
                snippets.append((k, t, fp.finish()))
            if has_v and os.path.exists(jpg):
                with open(jpg, "rb") as f:
                    jpegs.append(f.read())
                pts.append(t)
                os.unlink(jpg)
    try:
        qh = quick_hash(path, size)
    except OSError:
        qh = None
    return info, snippets, (fw, fh, pts, jpegs), qh


def _has_table(con, name):
    return con.execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", (name,)).fetchone() is not None


def store(con, file_id, info, snippets, frames, qh):
    fw, fh, pts, jpegs = frames
    con.execute("BEGIN IMMEDIATE")
    con.execute(
        "UPDATE files SET duration=?, container=?, vcodec=?, width=?, height=?, fps=?, bitrate=?, rotation=?, acodec=?, audio_tracks=?, "
        "channels=?, sample_rate=?, tags_json=?, sampled_at=?, sample_hash=COALESCE(?, sample_hash) WHERE id=? AND status != 'done'",
        (info["duration"], info["container"], info["vcodec"], info["width"], info["height"], info["fps"], info["bitrate"], info["rotation"],
         info["acodec"], info["audio_tracks"], info["channels"], info["sample_rate"], info["tags_json"], time.time(), qh, file_id))
    for k, t, fp in snippets:
        con.execute("INSERT OR REPLACE INTO samples(file_id, k, t, fp) VALUES(?,?,?,?)", (file_id, k, t, fp.astype("<u4").tobytes()))
    done = con.execute("SELECT status FROM files WHERE id=?", (file_id,)).fetchone()[0] == "done"
    if jpegs and not done:
        # merge with frames stored by an earlier sampling round, keeping them in time order
        old = con.execute("SELECT n, pts, offsets, pack_path FROM frames WHERE file_id=?", (file_id,)).fetchone()
        items = list(zip(pts, jpegs))
        if old and old["n"] and old["pack_path"] and os.path.exists(old["pack_path"]):
            opts = np.frombuffer(old["pts"], "<f4")
            ooff = np.frombuffer(old["offsets"], "<u8")
            with open(old["pack_path"], "rb") as f:
                data = f.read()
            have = {round(float(t), 1) for t, _ in items}
            items += [(float(opts[i]), data[int(ooff[i]):int(ooff[i + 1])]) for i in range(old["n"]) if round(float(opts[i]), 1) not in have]
        items.sort(key=lambda x: x[0])
        grays = [np.asarray(Image.open(io.BytesIO(j)).convert("L").resize((64, 64), Image.Resampling.BOX)) for _, j in items]
        hashes, quality = pdq_batch(np.stack(grays))
        d = config.FRAMES_DIR / f"{file_id // 1000:04d}"
        d.mkdir(parents=True, exist_ok=True)
        pack = d / f"{file_id}.jpgs"
        offsets = np.zeros(len(items) + 1, dtype=np.uint64)
        tmp = pack.with_suffix(".tmp")
        with open(tmp, "wb") as f:
            pos = 0
            for i, (_, j) in enumerate(items):
                offsets[i] = pos
                f.write(j)
                pos += len(j)
            offsets[len(items)] = pos
        os.replace(tmp, pack)
        con.execute("INSERT OR REPLACE INTO frames(file_id, n, width, height, pts, pdq, quality, offsets, pack_path) VALUES(?,?,?,?,?,?,?,?,?)",
                    (file_id, len(items), fw, fh, np.asarray([t for t, _ in items], "<f4").tobytes(), hashes.tobytes(), quality.tobytes(),
                     offsets.astype("<u8").tobytes(), str(pack)))
        if _has_table(con, "embeddings"):
            con.execute("DELETE FROM embeddings WHERE file_id=?", (file_id,))
    con.execute("COMMIT")


def _pump(con, rows, ks_for, threads, deadline, label):
    tmpdir = str(config.DATA_DIR / "tmp")
    os.makedirs(tmpdir, exist_ok=True)
    root = db.get_meta(con, "root")
    n_ok = n_fail = 0
    t0 = time.time()

    def work(r):
        try:
            return r["id"], sample_file(r["path"], r["size"], r["id"], tmpdir, ks_for(r)), None
        except ExtractError as e:
            return r["id"], None, str(e)
        except Exception as e:  # noqa: BLE001
            return r["id"], None, f"{type(e).__name__}: {e}"

    with concurrent.futures.ThreadPoolExecutor(max_workers=threads) as ex:
        it = iter(rows)
        pending = set()
        while True:
            while len(pending) < threads * 2 and time.time() < deadline and not config.STOP_FILE.exists():
                if root and not os.path.isdir(root):
                    time.sleep(30)
                    continue
                r = next(it, None)
                if r is None:
                    break
                pending.add(ex.submit(work, r))
            if not pending:
                break
            done, pending = concurrent.futures.wait(pending, return_when=concurrent.futures.FIRST_COMPLETED)
            for fut in done:
                fid, res, err = fut.result()
                if res is None:
                    n_fail += 1
                    con.execute("UPDATE files SET sampled_at=?, error=? WHERE id=? AND status != 'done'", (time.time(), ("sample: " + err)[:300], fid))
                else:
                    store(con, fid, *res)
                    n_ok += 1
            if (n_ok + n_fail) % 25 == 0:
                db.set_meta(con, f"{label}_progress", f"{n_ok + n_fail}/{len(rows)} at {(n_ok + n_fail) / max(1e-6, time.time() - t0) * 60:.1f} files/min")
    return n_ok, n_fail, time.time() - t0


def run(args):
    con = db.connect()
    db.init(con)
    init(con)
    rows = con.execute(
        "SELECT id, path, size FROM files WHERE status='pending' AND sampled_at IS NULL AND size >= ? "
        "AND id NOT IN (SELECT file_id FROM removals WHERE restored_at IS NULL) ORDER BY size DESC",
        (args.min_size_mb * 1e6,)).fetchall()
    print(f"sampling {len(rows)} files of {args.min_size_mb:.0f} MB or more")
    db.log(con, "sample_start", f"{len(rows)} files, threads={args.threads}")
    n_ok, n_fail, dt = _pump(con, rows, lambda r: (0, 1, 2), args.threads, time.time() + args.hours * 3600, "sample")
    db.set_meta(con, "sample_progress", f"{n_ok + n_fail}/{len(rows)} finished")
    db.log(con, "sample_stop", f"ok={n_ok} failed={n_fail} in {dt:.0f} s")
    print(f"sampled {n_ok} files, {n_fail} failed, in {dt:.0f} s")


def verify(args):
    """Six more samples for every not-yet-scanned file that takes part in a sample-based link."""
    con = db.connect()
    db.init(con)
    init(con)
    deadline = time.time() + args.hours * 3600
    total = 0
    while time.time() < deadline and not config.STOP_FILE.exists():
        ids = set()
        for r in con.execute("SELECT a, b FROM pairs WHERE json_extract(evidence_json, '$.sampled') = 1"):
            ids.update((r["a"], r["b"]))
        rows = []
        for fid in sorted(ids):
            f = con.execute("SELECT id, path, size, status FROM files WHERE id=?", (fid,)).fetchone()
            have = {r["k"] for r in con.execute("SELECT k FROM samples WHERE file_id=?", (fid,))}
            if f and f["status"] == "pending" and not set(range(3, 9)) <= have:
                rows.append(f)
        if rows:
            n_ok, n_fail, dt = _pump(con, rows, lambda r: tuple(range(3, 9)), 1, deadline, "verify")
            total += n_ok
            db.log(con, "sample_verify", f"ok={n_ok} failed={n_fail} in {dt:.0f} s")
        else:
            time.sleep(120)
    print(f"verified {total} files")


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    a = sub.add_parser("run")
    a.add_argument("--min-size-mb", type=float, default=1000)
    a.add_argument("--threads", type=int, default=3)
    a.add_argument("--hours", type=float, default=5)
    a.set_defaults(fn=run)
    a = sub.add_parser("verify")
    a.add_argument("--hours", type=float, default=5)
    a.set_defaults(fn=verify)
    args = ap.parse_args()
    args.fn(args)


if __name__ == "__main__":
    main()
