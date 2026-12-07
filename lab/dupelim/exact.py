"""Exact-moment picture check for links that the stored keyframes could not settle.

  python -m dupelim.exact run [--hours 3] [--threads 3] [--limit N] [--all]
  python -m dupelim.exact report

Stored keyframes of two encodes rarely fall on the same instant, so for short or fast-cut videos the
keyframe comparison can neither confirm nor reject a sound match. Two videos that merely share a
soundtrack look exactly like that. This pass decodes both files at the same moments, as aligned by
the sound (or by the picture search), embeds one second of frames around each moment, and stores
the best similarity per moment. The matcher then confirms, demotes or rejects the link.
"""
import argparse
import concurrent.futures
import json
import subprocess
import time

import numpy as np

from . import config, db

K = 6              # moments checked per link
WIN = 1.0          # seconds decoded around each moment
FPS = 5            # frames kept per second inside that window
SIDE = 224         # the embedding model's input size
SIMILAR = 0.45     # same thresholds as the keyframe comparison (visual.EMB_SIMILAR, visual.EMB_CLOSE)
CLOSE = 0.70

SCHEMA = """
CREATE TABLE IF NOT EXISTS exact_checks (
    a INTEGER NOT NULL,
    b INTEGER NOT NULL,
    sig TEXT NOT NULL,          -- the alignment this check was made for
    n INTEGER NOT NULL,         -- moments where both files gave frames
    times BLOB,                 -- float32 LE: time in a, per moment
    sims BLOB,                  -- float32 LE: best cosine similarity between the two files' frames, per moment
    checked_at REAL,
    PRIMARY KEY (a, b)
);
"""


def init(con):
    con.executescript(SCHEMA)


def signature(segments):
    """Identifies an alignment: a check is reused only while the matcher still aligns the pair the same way.

    It is the time offset at the start of the first matched segment, to half a second, and the speed ratio.
    The extent of the segments may change from one matcher run to the next without invalidating a check."""
    if not segments:
        return ""
    s0 = segments[0]
    scale = (s0["b1"] - s0["b0"]) / max(1e-6, s0["a1"] - s0["a0"])
    return f"{round((s0['b0'] - s0['a0']) * 2) / 2 + 0.0:.1f}:{scale:.2f}"


def moments(segments, k=K):
    """Up to k (time in a, time in b) pairs spread evenly over the matched segments, away from their edges."""
    spans = []
    for sg in segments:
        length = sg["a1"] - sg["a0"]
        if length <= 0:
            continue
        m = min(2.0, 0.15 * length)
        spans.append((sg["a0"] + m, sg["a1"] - m, sg))
    total = sum(e - s for s, e, _ in spans)
    if total <= 0:
        return []
    k = max(2, min(k, int(total / 1.5)))
    out = []
    for i in range(k):
        pos = (i + 0.5) / k * total
        for s, e, sg in spans:
            if pos <= e - s:
                ta = s + pos
                scale = (sg["b1"] - sg["b0"]) / max(1e-6, sg["a1"] - sg["a0"])
                out.append((ta, sg["b0"] + (ta - sg["a0"]) * scale))
                break
            pos -= e - s
    return out


def grab(path, t):
    """Frames from one second around time t, squashed to the model's input size. Returns (n, SIDE, SIDE, 3) uint8."""
    start = max(0.0, t - WIN / 2)
    cmd = [config.FFMPEG, "-nostdin", "-hide_banner", "-loglevel", "error", "-ss", f"{start:.3f}", "-t", f"{WIN:.3f}", "-i", path,
           "-map", "0:V:0", "-an", "-sn", "-vf", f"fps={FPS},scale={SIDE}:{SIDE}:flags=bilinear,setsar=1",
           "-pix_fmt", "rgb24", "-f", "rawvideo", "pipe:1"]
    try:
        p = subprocess.run(cmd, capture_output=True, timeout=180)
    except subprocess.TimeoutExpired:
        return np.zeros((0, SIDE, SIDE, 3), np.uint8)
    n = len(p.stdout) // (SIDE * SIDE * 3)
    return np.frombuffer(p.stdout[:n * SIDE * SIDE * 3], np.uint8).reshape(n, SIDE, SIDE, 3)


def wanted(con, everything=False):
    """Links worth an exact check, most useful first: [(a, b, sig, segments)]."""
    have = {(r["a"], r["b"]): r["sig"] for r in con.execute("SELECT a, b, sig FROM exact_checks")}
    out = []
    for r in con.execute("SELECT a, b, relation, confidence, exact, visual_checked, visual_agree, evidence_json FROM pairs WHERE exact = 0"):
        ev = json.loads(r["evidence_json"] or "{}")
        segs = ev.get("segments") or []
        if not segs:
            continue
        sig = signature(segs)
        if have.get((r["a"], r["b"])) == sig:
            continue
        vc, va = r["visual_checked"] or 0, r["visual_agree"] if r["visual_agree"] is not None else 0.0
        # Keyframes that clearly agree settle a link. Keyframes that clearly differ do not: before a sound match is
        # taken out of the review queue as "different pictures", frames at the same moments must say so too.
        settled = vc >= 3 and va >= 0.8
        if settled and not everything:
            continue
        # removable kinds first, then by how undecided the keyframes left it
        kind_rank = {"same_video": 0, "a_in_b": 0, "b_in_a": 0, "overlap": 2}.get(r["relation"], 3)
        doubt = 0 if (vc < 3 or 0.15 <= va < 0.8) else 1
        out.append((kind_rank + doubt, -r["confidence"], r["a"], r["b"], sig, segs))
    out.sort(key=lambda x: x[:2])
    return [(a, b, sig, segs) for _, _, a, b, sig, segs in out]


def check_pair(paths, a, b, segs, embed):
    ms = moments(segs)
    times, sims = [], []
    for ta, tb in ms:
        fa = grab(paths[a], ta)
        fb = grab(paths[b], tb)
        if len(fa) == 0 or len(fb) == 0:
            continue
        ea = embed(list(fa)).astype(np.float32)
        eb = embed(list(fb)).astype(np.float32)
        times.append(ta)
        sims.append(float((ea @ eb.T).max()))
    return np.asarray(times, "<f4"), np.asarray(sims, "<f4")


def run(args):
    import threading

    from . import embed as emb

    con = db.connect()
    db.init(con)
    init(con)
    # `exact_state` tells the pipeline how far this run is: links waiting when it looked last, links checked so far.
    db.set_meta(con, "exact_state", json.dumps({"total": 0, "done": 0}))
    if args.once and not wanted(con, args.all):
        print("no link is waiting for an exact check")         # and no reason to load the model
        return
    model, dev, mean, std = emb.load_model()
    lock = threading.Lock()

    def embed(imgs):
        with lock:
            return emb.embed_images(model, dev, mean, std, imgs)

    deadline = time.time() + args.hours * 3600
    total, t0 = 0, time.time()
    while time.time() < deadline and not config.STOP_FILE.exists():
        todo = wanted(con, args.all)
        if args.limit:
            todo = todo[:max(0, args.limit - total)]
        if not todo:
            if args.once or db.get_meta(con, "scan_state") != "running":
                break
            time.sleep(120)
            continue
        waiting = total + len(todo)
        db.set_meta(con, "exact_state", json.dumps({"total": waiting, "done": total}))
        ids = {x for a, b, _, _ in todo for x in (a, b)}
        paths = {r["id"]: r["path"] for r in con.execute("SELECT id, path FROM files") if r["id"] in ids}
        batch = todo[:60]                          # then look again: the matcher may have new links by now

        def work(item):
            a, b, sig, segs = item
            try:
                return a, b, sig, check_pair(paths, a, b, segs, embed)
            except Exception as e:  # noqa: BLE001
                return a, b, sig, f"{type(e).__name__}: {e}"

        with concurrent.futures.ThreadPoolExecutor(max_workers=args.threads) as ex:
            for a, b, sig, res in ex.map(work, batch):
                if isinstance(res, str):
                    db.log(con, "exact_error", f"{a}-{b}: {res}"[:300])
                    times, sims = np.zeros(0, "<f4"), np.zeros(0, "<f4")
                else:
                    times, sims = res
                con.execute("INSERT OR REPLACE INTO exact_checks(a, b, sig, n, times, sims, checked_at) VALUES(?,?,?,?,?,?,?)",
                            (a, b, sig, len(sims), times.tobytes(), sims.tobytes(), time.time()))
                total += 1
                db.set_meta(con, "exact_state", json.dumps({"total": waiting, "done": total}))
                if time.time() > deadline or config.STOP_FILE.exists():
                    break
        db.set_meta(con, "exact_progress", f"{total} links checked at {total / max(1e-6, time.time() - t0) * 60:.1f} per minute")
        if args.limit and total >= args.limit:
            break
    db.log(con, "exact_check", f"{total} links checked in {time.time() - t0:.0f} s")
    print(f"checked {total} links in {time.time() - t0:.0f} s")


def load(con):
    """{(a, b): (sig, sims)} for the matcher."""
    try:
        rows = con.execute("SELECT a, b, sig, sims FROM exact_checks").fetchall()
    except Exception:  # noqa: BLE001  (table not created yet)
        return {}
    return {(r["a"], r["b"]): (r["sig"], np.frombuffer(r["sims"] or b"", "<f4")) for r in rows}


def report(args):
    con = db.connect(readonly=True)
    checks = load(con)
    print(f"{len(checks)} links checked at exact moments")
    rows = {(r["a"], r["b"]): r for r in con.execute("SELECT a, b, relation, confidence, visual_checked, visual_agree FROM pairs")}
    print("relation    conf  keyframes agree | moments  similar  close  median")
    out = []
    for (a, b), (sig, sims) in checks.items():
        r = rows.get((a, b))
        if r is None or len(sims) == 0:
            continue
        out.append((r["relation"], r["confidence"], r["visual_checked"] or 0, r["visual_agree"] if r["visual_agree"] is not None else -1,
                    len(sims), float((sims >= SIMILAR).mean()), float((sims >= CLOSE).mean()), float(np.median(sims))))
    for o in sorted(out, key=lambda o: (o[0], o[7])):
        print(f"{o[0]:10s} {o[1]:5.2f} {o[2]:9d} {o[3]:5.2f} | {o[4]:7d} {o[5]:8.2f} {o[6]:6.2f} {o[7]:7.2f}")


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    a = sub.add_parser("run")
    a.add_argument("--hours", type=float, default=3)
    a.add_argument("--threads", type=int, default=3)
    a.add_argument("--limit", type=int, default=0)
    a.add_argument("--all", action="store_true", help="also check links the keyframes already settled")
    a.add_argument("--once", action="store_true", help="stop when nothing is waiting instead of following the scan")
    a.set_defaults(fn=run)
    sub.add_parser("report").set_defaults(fn=report)
    args = ap.parse_args()
    args.fn(args)


if __name__ == "__main__":
    main()
