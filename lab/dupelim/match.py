"""Matching: exact hashes, audio fingerprints with time alignment, picture agreement, grouping.

Usage:
  python -m dupelim.match run        recompute pairs and groups from everything scanned so far
  python -m dupelim.match report     print a summary of the stored results
"""
import argparse
import collections
import json
import pickle
import os
import re
import resource
import time

import numpy as np

from . import config, db, exact, sample, visual
from .names import NameIndex, same_title
from .visual import PDQ_CLOSE, PDQ_SIMILAR, equal_pairs

ITEM = config.AUDIO_ITEM_SECONDS

GMAX = 16             # ignore fingerprint values that occur more often than this (silence, shared jingles)
MIN_ITEMS = 40        # files with less audio than this (5 s) are not matched by sound
PAIR_MIN_VOTES = 10   # identical items needed before a pair is examined
PEAK_MIN_VOTES = 6    # identical items needed at one time offset
BER_THR = 0.30        # share of differing bits allowed along a match (unrelated audio gives 0.5)
SMOOTH = 24           # items, about 3 s
MIN_RUN = 60          # items, about 7.4 s: shortest matched segment
MAX_GAP = 40          # items, about 5 s: gaps shorter than this are bridged
BP_K = 4              # a passage shared with this many otherwise-unrelated files is boilerplate
FULL = 0.85           # audio coverage that counts as "the whole file"
FULL_V = 0.6          # keyframe coverage that counts as "the whole file" (keyframes of two encodes rarely coincide)
GROUP_CONF = 0.7      # links at or above this are merged into groups; weaker ones are listed for review
SAMPLE_DUR_WINDOW = 12.0   # seconds: sampled files are compared when their lengths differ by no more than this
SAMPLE_BER = 0.25
EXACT_AGREE = 0.6     # share of exactly aligned moments whose frames must look alike for the pictures to count as agreeing
EXACT_DIFFER = 0.2    # at or below this share the pictures count as different
UNCONFIRMED = 0.65    # ceiling for a sound match that no picture has confirmed: listed for review, never merged
EQUAL_LEN = 0.6       # seconds: files this close in length are compared picture against picture from a common start
EQUAL_MIN = 20.0      # ... when they are at least this long


def is_full(matched_seconds, duration_seconds):
    """Does the match cover the whole file, allowing 15% (at least 8 s) of slack for edges and added intros?"""
    return matched_seconds >= duration_seconds - max((1 - FULL) * duration_seconds, 8.0)


def load_files(con):
    rows = con.execute(
        "SELECT id, path, name, size, duration, width, height, bitrate, vcodec, fps, sha256, n_audio_items, n_frames "
        "FROM files WHERE status='done' AND id NOT IN (SELECT file_id FROM removals WHERE restored_at IS NULL)").fetchall()
    return {r["id"]: dict(r) for r in rows}


def load_fps(con, files, column="fp"):
    out = {}
    for r in con.execute(f"SELECT file_id, {column} AS fp FROM audio_fp"):
        if r["file_id"] in files and r["fp"] and len(r["fp"]) >= 4 * MIN_ITEMS:
            out[r["file_id"]] = np.frombuffer(r["fp"], dtype="<u4")
    return out


def _peaks(key, delta, n):
    """Group votes by pair key and cluster their offsets. Returns {(i, j): [(delta, votes)]}."""
    o = np.argsort(key, kind="stable")
    key, delta = key[o], delta[o]
    kb = np.flatnonzero(key[1:] != key[:-1]) + 1
    ks = np.concatenate(([0], kb))
    ke = np.concatenate((kb, [len(key)]))
    big = (ke - ks) >= PAIR_MIN_VOTES
    cands = {}
    for s, e in zip(ks[big], ke[big]):
        d = np.sort(delta[s:e])
        cut = np.flatnonzero(np.diff(d) > 3) + 1
        cs = np.concatenate(([0], cut))
        ce = np.concatenate((cut, [len(d)]))
        peaks = [(int(np.median(d[a:b])), int(b - a)) for a, b in zip(cs, ce) if b - a >= PEAK_MIN_VOTES]
        if peaks:
            k = int(key[s])
            cands[(k // n, k % n)] = sorted(peaks, key=lambda t: -t[1])[:8]
    return cands


def _items(ids, fps):
    lens = np.array([len(fps[i]) for i in ids], dtype=np.int64)
    vals = np.concatenate([fps[i] for i in ids])
    fidx = np.repeat(np.arange(len(ids), dtype=np.int32), lens)
    pos = np.concatenate([np.arange(k, dtype=np.int32) for k in lens])
    keep = np.ones(len(vals), dtype=bool)
    keep[1:] = (vals[1:] != vals[:-1]) | (fidx[1:] != fidx[:-1])      # drop repeats (silence, steady tones)
    return vals[keep], fidx[keep], pos[keep]


def audio_candidates(ids, fps):
    """Vote on (file pair, offset) from identical fingerprint items. Keys are (i, j) with i < j, indexes into ids."""
    n = len(ids)
    vals, fidx, pos = _items(ids, fps)
    i, j = equal_pairs(vals, GMAX)
    del vals
    ok = fidx[i] != fidx[j]
    i, j = i[ok], j[ok]
    if len(i) == 0:
        return {}
    fa, fb, pa, pb = fidx[i], fidx[j], pos[i], pos[j]
    sw = fa > fb
    lo = np.where(sw, fb, fa).astype(np.int64)
    hi = np.where(sw, fa, fb).astype(np.int64)
    return _peaks(lo * n + hi, np.where(sw, pa - pb, pb - pa).astype(np.int32), n)


def audio_candidates_speed(ids, fps, fast):
    """Same, between each file's sped-up fingerprint (query) and every other file's normal one. Keys are (query, reference)."""
    n = len(ids)
    qv, qf, qp = _items(ids, fast)
    rv, rf, rp = _items(ids, fps)
    nq = len(qv)
    i, j = equal_pairs(np.concatenate((qv, rv)), GMAX)
    ok = (i < nq) != (j < nq)
    i, j = i[ok], j[ok]
    q = np.where(i < nq, i, j)
    r = np.where(i < nq, j, i) - nq
    ok = qf[q] != rf[r]
    q, r = q[ok], r[ok]
    if len(q) == 0:
        return {}
    return _peaks(qf[q].astype(np.int64) * n + rf[r].astype(np.int64), (rp[r] - qp[q]).astype(np.int32), n)


def _segments(fa, fb, d):
    """Matched runs when item i of a is compared with item i + d of b. Returns [(a_start, a_end, ber)] in items."""
    i0, i1 = max(0, -d), min(len(fa), len(fb) - d)
    if i1 - i0 < MIN_RUN:
        return []
    x = np.bitwise_count(fa[i0:i1] ^ fb[i0 + d:i1 + d]).astype(np.float32)
    w = SMOOTH
    c = np.concatenate(([0.0], np.cumsum(x, dtype=np.float64)))
    ok = ((c[w:] - c[:-w]) / w) <= BER_THR * 32
    if not ok.any():
        return []
    edges = np.flatnonzero(np.diff(np.concatenate(([0], ok.view(np.int8), [0]))))
    runs = [(int(edges[k]), int(edges[k + 1]) + w - 1) for k in range(0, len(edges), 2)]
    merged = [list(runs[0])]
    for s, e in runs[1:]:
        if s - merged[-1][1] <= MAX_GAP:
            merged[-1][1] = e
        else:
            merged.append([s, e])
    out = []
    for s, e in merged:
        while e - s > MIN_RUN and x[s] > 12:
            s += 1
        while e - s > MIN_RUN and x[e - 1] > 12:
            e -= 1
        if e - s >= MIN_RUN:
            out.append((i0 + s, i0 + e, float(x[s:e].mean() / 32)))
    return out


def align_pair(fa, fb, peaks):
    """Verify candidate offsets. Returns non-overlapping segments [(a0, a1, d, ber)] in items."""
    found = []
    for d0, _votes in peaks:
        best = []
        for d in (d0, d0 - 1, d0 + 1):
            segs = _segments(fa, fb, d)
            if sum(e - s for s, e, _ in segs) > sum(e - s for s, e, _, _ in best):
                best = [(s, e, d, ber) for s, e, ber in segs]
        found.extend(best)
    found.sort(key=lambda t: -(t[1] - t[0]))
    kept = []
    for s, e, d, ber in found:
        if all(e <= ks or s >= ke for ks, ke, _, _ in kept) and all(e + d <= ks + kd or s + d >= ke + kd for ks, ke, kd, _ in kept):
            kept.append((s, e, d, ber))
    return sorted(kept)


def snippet_match(fa, fb, max_shift=100, min_overlap=100):
    """Best alignment of two short fingerprints. Returns (ber, shift, overlap) with item i of a against item i + shift of b."""
    best = (1.0, 0, 0)
    for o in range(-max_shift, max_shift + 1):
        a0 = max(0, -o)
        n = min(len(fa) - a0, len(fb) - (a0 + o))
        if n < min_overlap:
            continue
        ber = float(np.bitwise_count(fa[a0:a0 + n] ^ fb[a0 + o:a0 + o + n]).mean() / 32)
        if ber < best[0]:
            best = (ber, o, n)
    return best


def name_key(name):
    stem = os.path.splitext(name)[0].lower()
    return re.sub(r"[^0-9a-z぀-ヿ一-鿿]+", " ", stem).strip()


def names_similar(a, b):
    if same_title(a, b):            # the same title code, such as ABCD-123, whatever version tag follows it
        return True
    ka, kb = name_key(a), name_key(b)
    if not ka or not kb:
        return False
    if ka == kb or (len(ka) >= 6 and ka in kb) or (len(kb) >= 6 and kb in ka):
        return True
    ta, tb = set(ka.split()), set(kb.split())
    return len(ta & tb) / max(1, len(ta | tb)) >= 0.6


def quality_key(f):
    px = (f["width"] or 0) * (f["height"] or 0)
    eff = 1.6 if (f["vcodec"] or "") in ("hevc", "av1", "vp9") else 1.0
    return (px, (f["bitrate"] or 0) * eff, f["size"])


def describe(f, keeper):
    if f["id"] == keeper["id"]:
        return "recommended"
    if f["sha256"] and f["sha256"] == keeper["sha256"]:
        return "identical file"
    notes = []
    if (f["height"] or 0) and (keeper["height"] or 0) and min(f["width"] or 0, f["height"]) < min(keeper["width"] or 0, keeper["height"]):
        notes.append(f"lower resolution ({f['width']}x{f['height']} vs {keeper['width']}x{keeper['height']})")
    elif (f["bitrate"] or 0) < 0.85 * (keeper["bitrate"] or 0):
        notes.append(f"lower bitrate ({(f['bitrate'] or 0) / 1e6:.1f} vs {(keeper['bitrate'] or 0) / 1e6:.1f} Mbit/s)")
    if f["duration"] and keeper["duration"] and f["duration"] < keeper["duration"] - 3:
        notes.append(f"{keeper['duration'] - f['duration']:.0f} s shorter")
    return "; ".join(notes) or "same picture size and similar bitrate"


def _exact_summary(sims):
    """What the app shows about an exact-moment check: moments compared, how many look alike, the median similarity."""
    if sims is None or len(sims) == 0:
        return None
    return {"n": int(len(sims)), "agree": int((sims >= exact.SIMILAR).sum()), "median": round(float(np.median(sims)), 3)}


def picture_verdict(p):
    """What the pictures say about a link: 'agree', 'differ', 'partial' or 'unknown'.

    Frames decoded from both files at the same moments (dupelim.exact) decide when they exist. Otherwise the
    stored keyframes do, which are only near the same moment, so middling agreement stays undecided."""
    ex = p.get("exact_sims")
    if ex is not None and len(ex) >= 2:
        similar = float((ex >= exact.SIMILAR).mean())
        return "agree" if similar >= EXACT_AGREE else "differ" if similar <= EXACT_DIFFER else "partial"
    va, n = p.get("visual_agree"), p.get("visual_checked", 0)
    if n >= (2 if p.get("sampled") else 3):
        return "agree" if va >= 0.5 else "differ" if va < 0.15 else "partial"
    if n >= 1 and p.get("visual_close", 0) >= 1.0:
        return "agree"          # a clip too short for three keyframes, and every keyframe it has is nearly identical
    return "unknown"


class UnionFind:
    def __init__(self):
        self.p = {}

    def find(self, x):
        self.p.setdefault(x, x)
        while self.p[x] != x:
            self.p[x] = self.p[self.p[x]]
            x = self.p[x]
        return x

    def union(self, a, b):
        self.p[self.find(a)] = self.find(b)


STATE_FILE = "match_state.pickle"


def _state_path():
    return config.DATA_DIR / STATE_FILE


def _save_state(con, files, pairs, fps, n_boiler, n_minor):
    """What steps 1 to 5 found, kept for a light pass: the links before exact checks, verdicts and grouping.

    Stored with the part of the matcher's inputs those steps read, so that it is used only while that part is
    unchanged (`db.matcher_inputs_heavy`)."""
    state = {"heavy": db.matcher_inputs_heavy(con), "files": sorted(files), "fps": sorted(fps), "pairs": pairs,
             "n_boiler": n_boiler, "n_minor": n_minor}
    tmp = _state_path().with_suffix(".tmp")
    try:
        with open(tmp, "wb") as f:
            pickle.dump(state, f, protocol=pickle.HIGHEST_PROTOCOL)
        os.replace(tmp, _state_path())
    except OSError as e:
        print(f"could not keep the matcher's state for a light pass: {e}")


def _light_state(con):
    """The state of the last full pass, when a light pass gives the same answer as a full one: the files analysed,
    sampled and missing, and their fingerprints, are as they were, and since then files have only been removed
    (never put back or added). Returns (files, pairs, fps, n_boiler, n_minor) or None."""
    try:
        with open(_state_path(), "rb") as f:
            state = pickle.load(f)
    except (OSError, EOFError, pickle.UnpicklingError, AttributeError, ValueError):
        return None
    if not isinstance(state, dict) or state.get("heavy") != db.matcher_inputs_heavy(con):
        return None
    known = set(state["files"])
    current = load_files(con)
    if not set(current) <= known:
        return None                       # a file was put back or added: only a full pass can link it
    removed = {r[0] for r in con.execute("SELECT file_id FROM removals WHERE restored_at IS NULL")}
    keep = known - removed
    rows = {}
    for chunk in range(0, len(keep), 900):
        ids_ = sorted(keep)[chunk:chunk + 900]
        q = ("SELECT id, path, name, size, duration, width, height, bitrate, vcodec, fps, sha256, n_audio_items, n_frames FROM files "
             f"WHERE id IN ({','.join('?' * len(ids_))})")
        rows.update({r["id"]: dict(r) for r in con.execute(q, ids_)})
    if set(rows) != keep:
        return None
    pairs = {k: p for k, p in state["pairs"].items() if k[0] in rows and k[1] in rows}
    fps = {i for i in state["fps"] if i in rows}
    return rows, pairs, fps, state["n_boiler"], state["n_minor"]


def run(args):
    """One matcher at a time: a second one would only compete for memory."""
    if getattr(args, "light_only", False):
        con = db.connect()
        db.init(con)
        if _light_state(con) is None:
            print("no light pass is possible now: nothing run")
            return
    lock = config.DATA_DIR / "match.lock"
    if lock.exists():
        try:
            pid = int(lock.read_text())
            os.kill(pid, 0)
            print(f"another matcher is running (process {pid}); not starting a second one")
            return
        except (ValueError, ProcessLookupError):
            pass                                   # a stale lock from a run that was killed
    lock.write_text(str(os.getpid()))
    try:
        _run(args)
    finally:
        lock.unlink(missing_ok=True)


def _run(args):
    t_start = time.time()
    con = db.connect()
    db.init(con)
    con.execute("BEGIN")          # one consistent view of the database while the scan keeps writing to it
    inputs = db.matcher_inputs(con)       # what this pass is based on; stored at the end, see db.matcher_inputs
    light = None if getattr(args, "full", False) else _light_state(con)
    if light is not None:
        files, pairs, fps, n_boiler, n_minor = light
        print(f"light pass: {len(files)} files and {len(pairs)} links from the last full pass; "
              "only exact-moment checks, verdicts and removals are applied again")
    else:
        files = load_files(con)
        scanned = set(files)          # fully scanned; `files` later also gains files that are only sampled
        print(f"{len(files)} files scanned so far")
        pairs = {}

        def pair(a, b):
            return pairs.setdefault((min(a, b), max(a, b)), {"exact": 0, "segments": [], "notes": []})

        # 1. exact duplicates
        by_sha = collections.defaultdict(list)
        for f in files.values():
            if f["sha256"]:
                by_sha[f["sha256"]].append(f["id"])
        for ids_ in by_sha.values():
            for i in range(len(ids_)):
                for j in range(i + 1, len(ids_)):
                    pair(ids_[i], ids_[j])["exact"] = 1

        # 2. audio at normal speed: candidates, then alignment
        fps = load_fps(con, files)
        ids = sorted(fps)
        t0 = time.time()
        cands = audio_candidates(ids, fps) if len(ids) > 1 else {}
        aligned = {}
        for (i, j), peaks in cands.items():
            segs = align_pair(fps[ids[i]], fps[ids[j]], peaks)
            if segs:
                aligned[(ids[i], ids[j])] = segs
        print(f"audio: {len(ids)} files with sound, {len(cands)} candidate pairs, {len(aligned)} verified, in {time.time() - t0:.0f} s")

        # 3. boilerplate: passages shared with several otherwise-unrelated files
        pop = collections.defaultdict(collections.Counter)
        for (a, b), segs in aligned.items():
            m = sum(e - s for s, e, _, _ in segs)
            if max(m / len(fps[a]), m / len(fps[b])) < 0.5:
                for s, e, d, _ in segs:
                    for t in range(int(s * ITEM), int(e * ITEM) + 1):
                        pop[a][t] += 1
                    for t in range(int((s + d) * ITEM), int((e + d) * ITEM) + 1):
                        pop[b][t] += 1
        n_boiler = n_minor = 0
        for (a, b), segs in aligned.items():
            matched = sum(e - s for s, e, _, _ in segs)
            ca, cb = matched / len(fps[a]), matched / len(fps[b])
            informative = 0.0
            for s, e, d, _ in segs:
                for t in range(int(s * ITEM), int(e * ITEM) + 1):
                    if pop[a][t] < BP_K and pop[b][int(t + d * ITEM)] < BP_K:
                        informative += 1.0
            informative = min(informative, matched * ITEM)
            full_a, full_b = is_full(matched * ITEM, len(fps[a]) * ITEM), is_full(matched * ITEM, len(fps[b]) * ITEM)
            if not (full_a or full_b) and max(ca, cb) < 0.5 and informative < 20:
                n_boiler += 1
                continue
            if not (full_a or full_b) and (informative < 60 or max(ca, cb) < 0.15):
                n_minor += 1          # a short shared passage (an intro, a jingle) between two different videos
                continue
            p = pair(a, b)
            main = max(segs, key=lambda t: t[1] - t[0])
            p.update({"audio_matched": matched * ITEM, "audio_cov_a": min(1.0, ca), "audio_cov_b": min(1.0, cb),
                      "audio_ber": float(sum((e - s) * x for s, e, _, x in segs) / matched),
                      "audio_offset": main[2] * ITEM, "audio_speed": 1.0, "informative": informative, "full_a": full_a, "full_b": full_b})
            p["segments"] = [{"a0": round(s * ITEM, 2), "a1": round(e * ITEM, 2), "b0": round((s + d) * ITEM, 2), "b1": round((e + d) * ITEM, 2),
                              "ber": round(x, 3)} for s, e, d, x in segs]
        print(f"audio: dropped {n_boiler} pairs that share only boilerplate and {n_minor} that share only a short passage")

        # 4. audio with a 25/24 speed difference
        t0 = time.time()
        fast = load_fps(con, files, "fp_fast")
        ids2 = sorted(set(fps) & set(fast))
        n_speed = 0
        if len(ids2) > 1:
            for (qi, ri), peaks in audio_candidates_speed(ids2, fps, fast).items():
                x, y = ids2[qi], ids2[ri]              # x played 25/24 faster sounds like y
                if (min(x, y), max(x, y)) in pairs and pairs[(min(x, y), max(x, y))]["segments"]:
                    continue
                segs = align_pair(fast[x], fps[y], peaks)
                if not segs:
                    continue
                m = sum(e - s for s, e, _, _ in segs)
                cx, cy = m * config.SPEED_FAST / len(fps[x]), m / len(fps[y])
                if m * ITEM < 30 or max(cx, cy) < 0.5:
                    continue
                xs = [(s * ITEM * config.SPEED_FAST, e * ITEM * config.SPEED_FAST, (s + d) * ITEM, (e + d) * ITEM, b) for s, e, d, b in segs]
                p = pair(x, y)
                x_is_a = x < y
                p.update({"audio_matched": m * ITEM, "audio_cov_a": min(1.0, cx if x_is_a else cy), "audio_cov_b": min(1.0, cy if x_is_a else cx),
                          "audio_ber": float(sum((e - s) * b for s, e, _, b in segs) / m),
                          "audio_offset": (xs[0][2] - xs[0][0]) if x_is_a else (xs[0][0] - xs[0][2]),
                          "audio_speed": config.SPEED_FAST if x_is_a else config.SPEED_SLOW, "informative": m * ITEM})
                full_x = is_full(m * ITEM * config.SPEED_FAST, len(fps[x]) * ITEM)
                full_y = is_full(m * ITEM, len(fps[y]) * ITEM)
                p["full_a"], p["full_b"] = (full_x, full_y) if x_is_a else (full_y, full_x)
                p["segments"] = [{"a0": round(t[0] if x_is_a else t[2], 2), "a1": round(t[1] if x_is_a else t[3], 2),
                                  "b0": round(t[2] if x_is_a else t[0], 2), "b1": round(t[3] if x_is_a else t[1], 2), "ber": round(t[4], 3)} for t in xs]
                p["notes"].append("one copy plays about 4% faster than the other")
                n_speed += 1
        print(f"audio: {n_speed} pairs match with a 25/24 speed difference, in {time.time() - t0:.0f} s")

        # 4b. files that are only sampled so far: three 30-second snippets, compared between files of similar length
        t0 = time.time()
        n_sampled = 0
        samp = collections.defaultdict(dict)
        try:
            for r in con.execute("SELECT file_id, k, t, fp FROM samples"):
                if r["fp"] and len(r["fp"]) >= 400:
                    samp[r["file_id"]][r["k"]] = (r["t"], np.frombuffer(r["fp"], "<u4"))
        except Exception:  # noqa: BLE001  (table absent until the sampler has run)
            pass
        allf = {r["id"]: dict(r) for r in con.execute(
            "SELECT id, path, name, size, duration, width, height, bitrate, vcodec, fps, sha256, n_audio_items, n_frames FROM files "
            "WHERE duration IS NOT NULL AND status IN ('done', 'pending', 'running') "
            "AND id NOT IN (SELECT file_id FROM removals WHERE restored_at IS NULL)")}
        if samp:

            def snippets(fid):
                if fid in fps and fid in scanned:
                    out, d = {}, allf[fid]["duration"] or 0
                    for k, frac in enumerate(sample.FRACTIONS):
                        i0 = int(round(frac * d / ITEM))
                        seg = fps[fid][i0:i0 + int(sample.SNIP / ITEM)]
                        if len(seg) >= 100:
                            out[k] = (i0 * ITEM, seg)
                    return out
                return samp.get(fid, {})

            order = sorted((f for f in allf if (f in samp or f in fps) and (allf[f]["duration"] or 0) >= 60), key=lambda f: allf[f]["duration"])
            snip_cache = {}
            for i, x in enumerate(order):
                j = i + 1
                while j < len(order) and allf[order[j]]["duration"] - allf[x]["duration"] <= SAMPLE_DUR_WINDOW:
                    y = order[j]
                    j += 1
                    if x in scanned and y in scanned:
                        continue                      # both fully scanned: already compared along their whole length
                    a, b = min(x, y), max(x, y)
                    if (a, b) in pairs:
                        continue
                    for f in (a, b):
                        if f not in snip_cache:
                            snip_cache[f] = {k: v for k, v in snippets(f).items() if len(np.unique(v[1])) >= 60}
                    sa, sb = snip_cache[a], snip_cache[b]
                    hits = []
                    for k in sorted(sa.keys() & sb.keys()):
                        (ta, fa_), (tb, fb_) = sa[k], sb[k]
                        ber, o, n = snippet_match(fa_, fb_)
                        if ber <= SAMPLE_BER:
                            a_start = max(0, -o)
                            hits.append({"a0": ta + a_start * ITEM, "a1": ta + (a_start + n) * ITEM, "b0": tb + (a_start + o) * ITEM,
                                         "b1": tb + (a_start + o + n) * ITEM, "ber": ber})
                    offs = [h["b0"] - h["a0"] for h in hits]
                    if len(hits) < 2 or max(offs) - min(offs) > 1.5:
                        continue
                    for f in (a, b):
                        files.setdefault(f, allf[f])
                    da, db_ = allf[a]["duration"], allf[b]["duration"]
                    near = abs(da - db_) <= max((1 - FULL) * max(da, db_), 8.0)
                    matched = sum(h["a1"] - h["a0"] for h in hits)
                    p = pair(a, b)
                    n_common = len(sa.keys() & sb.keys())
                    p.update({"sampled": True, "sample_hits": len(hits), "audio_matched": matched,
                              "audio_cov_a": len(hits) / n_common, "audio_cov_b": len(hits) / n_common,
                              "audio_ber": float(np.mean([h["ber"] for h in hits])), "audio_offset": float(np.median(offs)), "audio_speed": 1.0,
                              "informative": matched, "full_a": near or da <= db_, "full_b": near or db_ <= da})
                    p["segments"] = [{k: round(v, 3) for k, v in h.items()} for h in hits]
                    p["notes"].append(f"compared at {n_common} samples of {sample.SNIP:.0f} seconds ({len(hits)} agree); a full scan will confirm")
                    n_sampled += 1
        print(f"samples: {len(samp)} files sampled, {n_sampled} links from samples, in {time.time() - t0:.0f} s")

        # 4c. same size and the same three sampled megabytes: almost certainly the same file, even before either is fully read
        n_quick = 0
        by_qh = collections.defaultdict(list)
        for r in con.execute("SELECT id, size, sample_hash FROM files WHERE sample_hash IS NOT NULL AND duration IS NOT NULL"):
            by_qh[(r["size"], r["sample_hash"])].append(r["id"])
        for ids_q in by_qh.values():
            for i in range(len(ids_q)):
                for j in range(i + 1, len(ids_q)):
                    a, b = min(ids_q[i], ids_q[j]), max(ids_q[i], ids_q[j])
                    if (a in scanned and b in scanned) or a not in allf or b not in allf:
                        continue                      # two fully scanned files are settled by their SHA-256
                    for f in (a, b):
                        files.setdefault(f, allf[f])
                    p = pair(a, b)
                    p["quick_identical"] = True
                    p.update({"full_a": True, "full_b": True})
                    if not p["segments"]:
                        d = min(allf[a]["duration"], allf[b]["duration"])
                        p["segments"] = [{"a0": 0.0, "a1": round(d, 2), "b0": 0.0, "b1": round(d, 2), "ber": None}]
                        p.update({"audio_offset": 0.0, "audio_speed": 1.0})
                    p["notes"].append("same size and the same three sampled megabytes: almost certainly the same file; a full hash will confirm")
                    n_quick += 1
        print(f"quick hashes: {n_quick} links between same-size files with identical sampled bytes")

        # 5. pictures: agreement at aligned times for sound-matched pairs, then picture-only candidates
        t0 = time.time()
        frames = visual.load_frames(con, files)
        embs = visual.load_embeddings(con, files)

        def agree(a, b, off, mirrored=False, a0=None, a1=None, scale=1.0):
            """Per usable keyframe of a: time, similar to b near the same moment, nearly identical, b has a keyframe there."""
            if a in embs and b in embs:
                t, s = visual.agreement_emb(frames[a], embs[a], frames[b], embs[b], off, a0, a1, scale=scale)
                return t, s >= visual.EMB_SIMILAR, s >= visual.EMB_CLOSE, s >= 0
            t, d = visual.agreement(frames[a], frames[b], off, mirrored, a0, a1, scale=scale)
            return t, d <= PDQ_SIMILAR, d <= PDQ_CLOSE, d < 999

        for (a, b), p in pairs.items():
            if not p["segments"] or a not in frames or b not in frames:
                continue
            sim, close, has = [], [], []
            for sg in p["segments"]:
                sc = (sg["b1"] - sg["b0"]) / max(1e-6, sg["a1"] - sg["a0"]) if p.get("audio_speed", 1.0) != 1.0 else 1.0
                pad = 13.0 if p.get("sampled") else 0.0
                _, s_, c_, h_ = agree(a, b, sg["b0"] - sc * sg["a0"], a0=sg["a0"] - pad, a1=sg["a1"] + pad, scale=sc)
                sim.append(s_)
                close.append(c_)
                has.append(h_)
            sim, close, has = np.concatenate(sim), np.concatenate(close), np.concatenate(has)
            if has.sum():
                p["visual_checked"] = int(has.sum())
                p["visual_agree"] = float(sim[has].mean())
                p["visual_close"] = float(close[has].mean())
        cand = {}
        equal_length = set()
        for (a, b, mirrored), (off, votes) in sorted(visual.candidates(frames).items(), key=lambda kv: (kv[0][2], -kv[1][1])):
            cand.setdefault((a, b), (off, mirrored))
        n_pdq = len(cand)
        if len(embs) > 1:
            for (a, b), (off, votes) in visual.candidates_emb(frames, embs).items():
                cand.setdefault((a, b), (off, False))
        # Files of equal length whose keyframes agree when both start together. The searches above cannot see such a
        # pair when the picture hardly changes: every keyframe then looks like dozens of others, which reads as a logo.
        n_equal = 0
        order = sorted((f for f in scanned if f in frames and f in embs and (files[f]["duration"] or 0) >= EQUAL_MIN), key=lambda f: files[f]["duration"])
        for i, a in enumerate(order):
            j = i + 1
            while j < len(order) and files[order[j]]["duration"] - files[a]["duration"] <= EQUAL_LEN:
                b = order[j]
                j += 1
                key = (min(a, b), max(a, b))
                if key in pairs or key in cand:
                    continue
                _, s_, c_, h_ = agree(key[0], key[1], 0.0)
                if h_.sum() >= 4 and s_[h_].mean() >= 0.8 and c_[h_].mean() >= 0.5:
                    cand[key] = (0.0, False)
                    equal_length.add(key)
                    n_equal += 1
        n_visual = 0
        for (a, b), (off, mirrored) in cand.items():
            if (a, b) in pairs:
                continue
            ta, sa, ca, _ = agree(a, b, off, mirrored)
            tb, sb, cb, _ = agree(b, a, -off, mirrored)
            if len(sa) < 3 or len(sb) < 3:
                continue
            close = float((ca.mean() + cb.mean()) / 2)
            if sa.sum() < 4 or max(sa.mean(), sb.mean()) < 0.5 or close < 0.15:
                continue
            p = pair(a, b)
            a0, a1 = float(ta[sa].min()), float(ta[sa].max())
            p.update({"visual_only": True, "visual_checked": int(len(sa)), "visual_agree": float((sa.mean() + sb.mean()) / 2), "visual_close": close,
                      "vcov_a": float(sa.mean()), "vcov_b": float(sb.mean()), "audio_offset": off, "mirrored": mirrored})
            p["segments"] = [{"a0": round(a0, 2), "a1": round(a1, 2), "b0": round(a0 + off, 2), "b1": round(a1 + off, 2), "ber": None}]
            if mirrored:
                p["notes"].append("one copy is mirrored left to right")
            if (a, b) in equal_length:
                p["notes"].append("equal length and the same pictures throughout")
            n_visual += 1
        print(f"pictures: {n_pdq} hash candidates, {len(cand) - n_pdq} more from embeddings ({len(embs)} files embedded), "
              f"{n_equal} from equal lengths, {n_visual} new picture-only links, in {time.time() - t0:.0f} s")
        _save_state(con, files, pairs, fps, n_boiler, n_minor)

    # 5b. frames compared at exactly aligned moments (dupelim.exact), for the alignment each link has now
    checks = exact.load(con)
    n_exact = 0
    for (a, b), p in pairs.items():
        c = checks.get((a, b))
        if c and c[0] == exact.signature(p["segments"]) and len(c[1]) >= 2:
            p["exact_sims"] = c[1]
            n_exact += 1
    print(f"exact checks: {n_exact} links have frames compared at exactly aligned moments")

    # 6. relation and confidence
    verdicts = {(r["a"], r["b"]): r["verdict"] for r in con.execute("SELECT a, b, verdict FROM verdicts")}
    # Names: scored against every name in the library, so that a word counts for more the rarer it is.
    index = NameIndex({r["id"]: r["name"] for r in con.execute("SELECT id, name FROM files WHERE status != 'missing'")})

    def names_alike(a, b):
        return names_similar(files[a]["name"], files[b]["name"]) or index.alike(a, b)
    for (a, b), p in pairs.items():
        fa, fb = files[a], files[b]
        if p["exact"]:
            p["relation"], p["confidence"] = "identical", 1.0
            continue
        if p.get("visual_only"):
            ca, cb = p["vcov_a"], p["vcov_b"]
            full_a, full_b = ca >= FULL_V, cb >= FULL_V
        else:
            full_a, full_b = p.get("full_a", False), p.get("full_b", False)
        rel = "same_video" if full_a and full_b else "a_in_b" if full_a else "b_in_a" if full_b else "overlap"
        ex = p.get("exact_sims")
        if p.get("visual_only"):
            conf = 0.5 + 0.25 * min(1.0, p["visual_close"] / 0.5) + 0.1 * min(ca, cb)
            if a in fps and b in fps:
                conf = min(conf, 0.6)
                p["notes"].append("the pictures match but the sound differs")
            else:
                p["notes"].append("matched by picture only: at least one copy has no usable sound")
            if ex is not None and len(ex) >= 2 and float((ex >= exact.SIMILAR).mean()) <= EXACT_DIFFER:
                conf = min(conf, 0.4)       # look-alike keyframes, but the frames at the same moments are different
                p["notes"].append("the keyframes look alike, but frames at the same moments differ")
        else:
            conf = 0.55 + 0.25 * min(1.0, p.get("informative", 0) / 60) + 0.15 * max(0.0, 1 - p.get("audio_ber", 0.3) / 0.3)
            if p.get("sampled"):
                conf = min(conf, 0.80)
            verdict = p["picture"] = picture_verdict(p)
            if verdict == "agree":
                conf = min(0.99, conf + 0.15)
            elif verdict == "differ":
                # 0.5 keeps it in the review queue; once frames at the same moments confirm the difference it drops out
                conf = min(conf, 0.4 if ex is not None and len(ex) >= 2 else 0.5)
                p["notes"].append("the sound matches but the pictures differ")
            elif verdict == "partial":
                conf = min(conf, UNCONFIRMED)
                if ex is not None and len(ex) >= 2:
                    p["notes"].append(f"the sound matches, but the pictures agree at only {int((ex >= exact.SIMILAR).sum())} of {len(ex)} moments checked")
                else:
                    p["notes"].append("the sound matches and the keyframes agree only in part: waiting for a check at exact moments")
            elif (fa["width"] or fb["width"]) or p.get("audio_speed", 1.0) != 1.0:
                conf = min(conf, UNCONFIRMED)       # a sound match that no picture has confirmed yet
                p["notes"].append("the sound matches; no picture has been compared yet")
            if rel == "same_video" and p["segments"] and fa["duration"] and fb["duration"]:
                s0, s1 = p["segments"][0], p["segments"][-1]
                head = s0["b0"] - s0["a0"]
                tail = (fb["duration"] - s1["b1"]) - (fa["duration"] - s1["a1"])
                for extra, where in ((head, "start"), (tail, "end")):
                    if abs(extra) >= 3:
                        longer = fb if extra > 0 else fa
                        p["notes"].append(f"\u201c{longer['name'][:48]}\u201d has {abs(extra):.0f} s more at the {where}")
        p["name"] = {"score": round(index.score(a, b), 2), "same_numbers": index.same_numbers(a, b), "same_code": same_title(fa["name"], fb["name"])}
        if names_alike(a, b):
            conf = min(0.99, conf + 0.03)
        if (rel == "same_video" and not p.get("visual_only") and p.get("audio_ber", 1) < 0.002
                and (fa["width"], fa["height"], fa["vcodec"]) == (fb["width"], fb["height"], fb["vcodec"])
                and abs(fa["size"] - fb["size"]) <= 0.01 * max(fa["size"], fb["size"])):
            p["notes"].append("the audio is bit-for-bit the same and the sizes agree: probably the same streams with different tags or wrapper")
        if p.get("sampled"):
            conf = min(conf, 0.93 if p.get("sample_hits", 0) <= 3 else 0.97)
        if p.get("quick_identical"):
            conf = max(conf, 0.97)
        said = p["verdict"] = verdicts.get((a, b))       # the user's own answer in the review queue outranks the score
        if said == "same":
            conf = 1.0
            p["notes"].append("confirmed by you")
        elif said == "different":
            conf = 0.0
            p["notes"].append("marked as different by you")
        p["relation"], p["confidence"] = rel, round(conf, 3)

    # 7. groups
    # Strongest links first. Two files the user marked as different never end up in one group, not even through
    # a chain of other links: a union that would bring such a pair together is skipped.
    cannot = collections.defaultdict(set)
    for (a, b), v in verdicts.items():
        if v == "different":
            cannot[a].add(b)
            cannot[b].add(a)
    uf = UnionFind()
    held = {}
    links = sorted(((p["confidence"], a, b) for (a, b), p in pairs.items()
                    if p["relation"] in ("identical", "same_video") and p["confidence"] >= GROUP_CONF), reverse=True)
    for _, a, b in links:
        ra, rb = uf.find(a), uf.find(b)
        if ra == rb:
            continue
        ma, mb = held.setdefault(ra, {a}), held.setdefault(rb, {b})
        if cannot and any(cannot[x] & mb for x in ma if x in cannot):
            continue
        uf.union(a, b)
        held[uf.find(a)] = ma | mb
        del held[ra if uf.find(a) == rb else rb]
    comp = collections.defaultdict(list)
    for x in list(uf.p):
        comp[uf.find(x)].append(x)
    groups, grouped = [], {}
    for members in comp.values():
        if len(members) < 2:
            continue
        ms = sorted(members, key=lambda i: quality_key(files[i]), reverse=True)
        mset = set(ms)
        shas = {files[i]["sha256"] for i in ms}
        kind = "identical" if len(shas) == 1 and None not in shas else "same_video"
        edges = [p for (a, b), p in pairs.items() if a in mset and b in mset and p["relation"] in ("identical", "same_video")]
        strong = [e["confidence"] for e in edges if e["confidence"] >= GROUP_CONF]
        g = {"kind": kind, "members": [(i, "keep" if i == ms[0] else "duplicate") for i in ms], "keeper": ms[0],
             "confidence": min(strong, default=1.0), "edges": edges, "reclaimable": sum(files[i]["size"] for i in ms[1:]),
             "reason": "byte-identical copies" if kind == "identical" else "the same video in different encodes; the best picture is kept"}
        groups.append(g)
        for i in ms:
            grouped[i] = g
    for (a, b), p in pairs.items():
        if p["relation"] in ("identical", "same_video") and 0.5 <= p["confidence"] < GROUP_CONF and not (grouped.get(a) is not None and grouped.get(a) is grouped.get(b)):
            ms = sorted((a, b), key=lambda i: quality_key(files[i]), reverse=True)
            groups.append({"kind": "same_video", "members": [(ms[0], "keep"), (ms[1], "duplicate")], "keeper": ms[0], "confidence": p["confidence"],
                           "edges": [p], "reclaimable": 0, "potential": files[ms[1]]["size"],
                           "reason": "; ".join(p["notes"]) or "weaker evidence: review before removing"})
    contained = collections.defaultdict(list)
    for (a, b), p in pairs.items():
        if p["relation"] in ("a_in_b", "b_in_a") and p["confidence"] >= 0.5:
            small, big = (a, b) if p["relation"] == "a_in_b" else (b, a)
            if grouped.get(small) is not None and grouped.get(small) is grouped.get(big):
                continue
            sharper = quality_key(files[small])[0] > 1.25 * quality_key(files[big])[0]     # the excerpt has clearly more pixels
            weak = p["confidence"] < GROUP_CONF
            contained[(big, "review" if weak else "sharper" if sharper else "sure")].append((small, p))
    counted = {i for g in groups for i, role in g["members"] if role == "duplicate" and g["reclaimable"]}
    for (big, tier), lst in contained.items():
        smalls = sorted({s for s, _ in lst}, key=lambda i: -files[i]["size"])
        if tier == "sure":
            fresh = [s for s in smalls if s not in counted]      # do not count a file's size in two groups
            counted.update(fresh)
            groups.append({"kind": "contained", "members": [(big, "keep")] + [(s, "contained") for s in smalls], "keeper": big,
                           "confidence": min(p["confidence"] for _, p in lst), "edges": [p for _, p in lst],
                           "reclaimable": sum(files[s]["size"] for s in fresh),
                           "reason": "the shorter files are fully contained in the longest one"})
        else:
            reason = ("the shorter file is contained in the longer one, but it has the sharper picture: decide by hand" if tier == "sharper"
                      else "the shorter file may be contained in the longer one: review before removing")
            groups.append({"kind": "contained", "members": [(big, "keep")] + [(s, "related") for s in smalls], "keeper": big,
                           "confidence": min(p["confidence"] for _, p in lst), "edges": [p for _, p in lst],
                           "reclaimable": 0, "potential": sum(files[s]["size"] for s in smalls), "reason": reason})
    for (a, b), p in pairs.items():
        if p["relation"] == "overlap" and p["confidence"] >= 0.6:
            ms = sorted((a, b), key=lambda i: quality_key(files[i]), reverse=True)
            groups.append({"kind": "overlap", "members": [(ms[0], "keep"), (ms[1], "related")], "keeper": ms[0], "confidence": p["confidence"],
                           "edges": [p], "reclaimable": 0, "reason": "the files share part of their content; each has material the other lacks"})

    # 8. store
    con.execute("COMMIT")         # end of the read-only view
    con.execute("BEGIN IMMEDIATE")
    con.execute("DELETE FROM pairs")
    con.execute("DELETE FROM groups")
    con.execute("DELETE FROM group_members")
    for (a, b), p in pairs.items():
        con.execute(
            "INSERT INTO pairs(a, b, relation, confidence, exact, audio_matched, audio_cov_a, audio_cov_b, audio_ber, audio_offset, audio_speed, "
            "visual_checked, visual_agree, evidence_json) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
            (a, b, p["relation"], p["confidence"], p["exact"], p.get("audio_matched"), p.get("audio_cov_a"), p.get("audio_cov_b"), p.get("audio_ber"),
             p.get("audio_offset"), p.get("audio_speed"), p.get("visual_checked"), p.get("visual_agree"),
             json.dumps({"segments": p["segments"], "notes": p["notes"], "visual_close": p.get("visual_close"),
                         "visual_only": bool(p.get("visual_only")), "mirrored": bool(p.get("mirrored")), "sampled": bool(p.get("sampled")),
                         "picture": p.get("picture"), "exact_check": _exact_summary(p.get("exact_sims")), "verdict": p.get("verdict"), "name": p.get("name")})))
    kind_code = {"identical": 1, "same_video": 2, "contained": 3, "overlap": 4}
    used = set()
    for g in groups:
        ids_g = [i for i, _ in g["members"]]
        gid = min(ids_g) * 8 + kind_code[g["kind"]]
        while gid in used:
            gid += 8 * 1000003
        used.add(gid)
        sig = []
        if any(e["exact"] for e in g["edges"]):
            sig.append("hash")
        if any(e.get("audio_matched") for e in g["edges"]):
            sig.append("audio")
        if any(e.get("picture") == "agree" or e.get("visual_only") or e["exact"] for e in g["edges"]):
            sig.append("picture")
        if all(names_alike(ids_g[0], i) for i in ids_g[1:]):
            sig.append("name")
        keeper = files[g["keeper"]]
        con.execute("INSERT INTO groups(id, kind, n_files, total_size, reclaimable, keeper, confidence, signals, summary_json) VALUES(?,?,?,?,?,?,?,?,?)",
                    (gid, g["kind"], len(ids_g), sum(files[i]["size"] for i in ids_g), g["reclaimable"], g["keeper"], round(g["confidence"], 3),
                     ",".join(sig), json.dumps({"reason": g["reason"], "potential_reclaimable": g.get("potential", g["reclaimable"])})))
        for rank, (i, role) in enumerate(g["members"]):
            q = quality_key(files[i])
            con.execute("INSERT INTO group_members(group_id, file_id, role, rank, quality_score, note) VALUES(?,?,?,?,?,?)",
                        (gid, i, role, rank, float(q[0]) / 1e4 + float(q[1]) / 1e6, describe(files[i], keeper)))
    con.execute("COMMIT")
    db.set_meta(con, "match_updated_at", time.time())
    db.set_meta(con, "match_inputs", inputs)
    db.set_meta(con, "match_seconds", round(time.time() - t_start, 1))
    db.set_meta(con, "match_files", len(files))
    db.set_meta(con, "match_dropped_boilerplate", n_boiler)
    db.set_meta(con, "match_dropped_minor", n_minor)
    peak = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss / 1e9
    db.set_meta(con, "match_light", 1 if light is not None else 0)
    db.log(con, "match", f"{'light pass: ' if light is not None else ''}{len(files)} files, {len(pairs)} pairs, {len(groups)} groups "
           f"in {time.time() - t_start:.0f} s, peak memory {peak:.1f} GB")
    print(f"matcher: {time.time() - t_start:.0f} s in all, peak memory {peak:.1f} GB")
    report(args)


def report(args):
    con = db.connect(readonly=True)
    done = con.execute("SELECT COUNT(*), SUM(size), SUM(duration) FROM files WHERE status='done'").fetchone()
    print(f"\nscanned: {done[0]} files, {(done[1] or 0) / 1024 ** 3:.0f} GiB, {(done[2] or 0) / 3600:.0f} h")
    for r in con.execute("SELECT kind, COUNT(*) g, SUM(n_files) f, SUM(reclaimable) r, AVG(confidence) c, SUM(confidence >= 0.7) s FROM groups GROUP BY kind ORDER BY kind"):
        print(f"  {r['kind']:11s} groups {r['g']:5d} (confident {r['s']:5d})  files {r['f']:6d}  reclaimable {(r['r'] or 0) / 1024 ** 3:8.1f} GiB  mean confidence {r['c']:.2f}")
    for r in con.execute("SELECT relation, COUNT(*) c FROM pairs GROUP BY relation ORDER BY c DESC"):
        print(f"  pairs {r['relation']:11s} {r['c']}")


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    a = sub.add_parser("run")
    a.add_argument("--full", action="store_true", help="recompute everything, even when a light pass would do")
    a.add_argument("--light-only", action="store_true", help="run only if a light pass is possible (after removals or verdicts)")
    a.set_defaults(fn=run)
    sub.add_parser("report").set_defaults(fn=report)
    args = ap.parse_args()
    args.fn(args)


if __name__ == "__main__":
    main()
