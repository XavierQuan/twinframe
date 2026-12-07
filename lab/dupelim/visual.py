"""Picture matching on keyframe PDQ hashes: candidate search without audio, and agreement at aligned times."""
import collections

import numpy as np

PDQ_SIMILAR = 88      # of 256 bits; unrelated pictures sit near 128
PDQ_CLOSE = 40
VOTE_DIST = 64        # a keyframe pair this close counts as a vote
GMAX_V = 24           # ignore hash chunks shared by more frames than this (black frames, logos, title cards)
MIN_VOTES = 4
WINDOW = 3.5          # seconds: keyframes of two encodes rarely fall on the same instant


def _mirror_mask():
    # flipping a picture left-to-right negates the DCT terms with odd horizontal frequency
    bits = np.zeros((16, 16), dtype=bool)
    bits[:, 0::2] = True
    return np.packbits(bits.reshape(256))


MIRROR = _mirror_mask()


def equal_pairs(vals, gmax):
    """Index pairs (i, j) with vals[i] == vals[j], skipping values that occur more than gmax times."""
    order = np.argsort(vals, kind="stable")
    sv = vals[order]
    bounds = np.flatnonzero(sv[1:] != sv[:-1]) + 1
    starts = np.concatenate(([0], bounds))
    sizes = np.diff(np.concatenate((starts, [len(order)])))
    oi, oj = [], []
    for m in range(2, gmax + 1):
        st = starts[sizes == m]
        if len(st) == 0:
            continue
        ent = order[st[:, None] + np.arange(m)[None, :]]
        for i in range(m):
            for j in range(i + 1, m):
                oi.append(ent[:, i])
                oj.append(ent[:, j])
    if not oi:
        return np.zeros(0, np.int64), np.zeros(0, np.int64)
    return np.concatenate(oi), np.concatenate(oj)


def load_frames(con, files, min_quality=50):
    """Returns {file_id: (pts, hashes (n, 32), quality)} for files that have keyframes."""
    out = {}
    for r in con.execute("SELECT file_id, n, pts, pdq, quality FROM frames WHERE n > 0"):
        if r["file_id"] in files:
            out[r["file_id"]] = (np.frombuffer(r["pts"], "<f4"), np.frombuffer(r["pdq"], np.uint8).reshape(-1, 32), np.frombuffer(r["quality"], np.uint8))
    return out


def _dist(h64, i, j):
    return np.bitwise_count(h64[i] ^ h64[j]).sum(axis=1)


def candidates(frames, min_quality=50):
    """Vote on (file pair, time offset, mirrored) from keyframes whose hashes nearly agree.

    Returns {(a, b, mirrored): (offset_seconds, votes)} with a < b; offset is time in b minus time in a.
    """
    ids = sorted(frames)
    if len(ids) < 2:
        return {}
    hs, ps, fs = [], [], []
    for k, fid in enumerate(ids):
        pts, h, q = frames[fid]
        keep = q >= min_quality
        hs.append(h[keep])
        ps.append(pts[keep])
        fs.append(np.full(int(keep.sum()), k, dtype=np.int32))
    H = np.ascontiguousarray(np.concatenate(hs))
    P = np.concatenate(ps)
    F = np.concatenate(fs)
    n = len(H)
    if n < 2:
        return {}
    Hm = H ^ MIRROR
    h64 = H.view("<u8").reshape(n, 4)
    hm64 = np.ascontiguousarray(Hm).view("<u8").reshape(n, 4)
    votes = collections.defaultdict(list)

    def keys(arr, t):
        return (arr[:, 3 * t].astype(np.uint32) << 16) | (arr[:, 3 * t + 1].astype(np.uint32) << 8) | arr[:, 3 * t + 2].astype(np.uint32)

    for mirrored in (False, True):
        seen = set()
        for t in range(10):
            if not mirrored:
                i, j = equal_pairs(keys(H, t), GMAX_V)
            else:
                # cross join: mirrored queries against plain references
                both = np.concatenate((keys(Hm, t), keys(H, t)))
                i, j = equal_pairs(both, GMAX_V)
                q_i, q_j = i < n, j < n
                ok = q_i != q_j
                i, j = i[ok], j[ok]
                qi = np.where(i < n, i, j)
                rj = np.where(i < n, j, i) - n
                i, j = qi, rj
            if len(i) == 0:
                continue
            ok = F[i] != F[j]
            i, j = i[ok], j[ok]
            if len(i) == 0:
                continue
            d = np.bitwise_count((hm64 if mirrored else h64)[i] ^ h64[j]).sum(axis=1)
            ok = d <= VOTE_DIST
            for a, b in zip(i[ok].tolist(), j[ok].tolist()):
                if (a, b) in seen or (b, a) in seen:
                    continue
                seen.add((a, b))
                fa, fb = int(F[a]), int(F[b])
                if fa < fb:
                    votes[(fa, fb, mirrored)].append(float(P[b] - P[a]))
                else:
                    votes[(fb, fa, mirrored)].append(float(P[a] - P[b]))
    out = {}
    for (fa, fb, mirrored), offs in votes.items():
        if len(offs) < MIN_VOTES:
            continue
        o = np.sort(np.array(offs))
        best, best_n = None, 0
        for k in range(len(o)):
            m = int(np.searchsorted(o, o[k] + 8.0, side="right") - k)
            if m > best_n:
                best_n, best = m, float(np.median(o[k:k + m]))
        if best_n >= MIN_VOTES:
            out[(ids[fa], ids[fb], mirrored)] = (best, best_n)
    return out


def agreement(fa, fb, offset, mirrored=False, a0=None, a1=None, min_quality=50, scale=1.0):
    """For each usable keyframe of a (optionally within [a0, a1]), the smallest hash distance to keyframes of b near the same moment.

    Returns (times in a, distances); distance 999 means b has no keyframe near that moment.
    """
    pa, ha, qa = fa
    pb, hb, _ = fb
    sel = qa >= min_quality
    if a0 is not None:
        sel &= (pa >= a0) & (pa <= a1)
    idx = np.flatnonzero(sel)
    dists = np.full(len(idx), 999, dtype=np.int32)
    if len(idx) == 0 or len(pb) == 0:
        return pa[idx], dists
    hb64 = np.ascontiguousarray(hb).view("<u8").reshape(len(hb), 4)
    lo = np.searchsorted(pb, pa[idx] * scale + offset - WINDOW)
    hi = np.searchsorted(pb, pa[idx] * scale + offset + WINDOW)
    for n_, k in enumerate(idx):
        if hi[n_] > lo[n_]:
            h = ha[k] ^ MIRROR if mirrored else ha[k]
            q = np.ascontiguousarray(h).view("<u8")
            dists[n_] = int(np.bitwise_count(hb64[lo[n_]:hi[n_]] ^ q).sum(axis=1).min())
    return pa[idx], dists


# --- copy-detection embeddings (SSCD), when available ---------------------------------------------

EMB_SIMILAR = 0.45    # cosine; set from calibration on sound-confirmed pairs of a real library
EMB_CLOSE = 0.70
EMB_VOTE = 0.72       # a keyframe pair this similar counts as a vote in the picture-only search
EMB_HUB = 48          # a frame similar to more frames than this in other files is a logo, title card or blank
BRUTE_MAX = 150_000   # up to this many keyframes every pair is compared; above it the search goes through an index
IVF_ROWS = 1500       # keyframes per index cell, on average
IVF_PROBE = 16        # index cells searched per keyframe
HUB_GUARD = 4 * EMB_HUB   # look-alikes inside one compared block beyond which a keyframe is set aside at once
GPU_RESIDENT_BYTES = 2 * 1024 ** 3   # keep the keyframe embeddings on the GPU during the search when they are no larger than this


class Embeddings(dict):
    """{file_id: (n, 512) float16}. Every row lives in one array, `data`, so searching copies nothing;
    `start[file_id]` is the row where a file begins."""
    data = None
    start = None


def load_embeddings(con, files):
    """Returns {file_id: (n, 512) float16}, row k belonging to keyframe k of the file."""
    out = Embeddings()
    out.start = {}
    out.data = np.zeros((0, 512), np.float16)
    try:
        want = {r["file_id"]: (r["n"], r["dim"]) for r in con.execute("SELECT file_id, n, dim FROM embeddings WHERE n > 0") if r["file_id"] in files}
    except Exception:  # noqa: BLE001  (table absent until the embedder has run)
        return out
    if not want:
        return out
    dim = next(iter(want.values()))[1]
    data = np.empty((sum(n for n, _ in want.values()), dim), np.float16)
    pos = 0
    for r in con.execute("SELECT file_id, n, emb FROM embeddings WHERE n > 0"):
        fid, n = r["file_id"], r["n"]
        if fid in out or want.get(fid, (None, None))[0] != n or pos + n > len(data):
            continue                                # the table changed between the two queries: leave this file for the next run
        data[pos:pos + n] = np.frombuffer(r["emb"], np.float16).reshape(n, dim)
        out.start[fid] = pos
        out[fid] = data[pos:pos + n]
        pos += n
    out.data = data[:pos]
    return out


def agreement_emb(fa, ea, fb, eb, offset, a0=None, a1=None, min_quality=50, scale=1.0):
    """Like agreement(), with cosine similarity: returns (times in a, best similarity near the same moment in b, -1 if none)."""
    pa, _, qa = fa
    pb = fb[0]
    n = min(len(pa), len(ea))
    sel = qa[:n] >= min_quality
    if a0 is not None:
        sel &= (pa[:n] >= a0) & (pa[:n] <= a1)
    idx = np.flatnonzero(sel)
    sims = np.full(len(idx), -1.0, dtype=np.float32)
    m = min(len(pb), len(eb))
    if len(idx) == 0 or m == 0:
        return pa[idx], sims
    lo = np.searchsorted(pb[:m], pa[idx] * scale + offset - WINDOW)
    hi = np.searchsorted(pb[:m], pa[idx] * scale + offset + WINDOW)
    has = hi > lo
    if not has.any():
        return pa[idx], sims
    b0, b1 = int(lo[has].min()), int(hi[has].max())      # only the part of b that any keyframe of a can reach
    s = ea[idx].astype(np.float32) @ eb[b0:b1].astype(np.float32).T
    for k in np.flatnonzero(has):
        sims[k] = s[k, lo[k] - b0:hi[k] - b0].max()
    return pa[idx], sims


def _usable(frames, embs, min_quality):
    """Rows of embs.data that may vote: (rows, file index per row, time per row, ids)."""
    ids = sorted(set(frames) & set(embs))
    rows, fs, ps = [], [], []
    for k, fid in enumerate(ids):
        pts, _, q = frames[fid]
        n = min(len(pts), len(embs[fid]))
        keep = np.flatnonzero(q[:n] >= min_quality)
        rows.append(embs.start[fid] + keep)
        ps.append(pts[:n][keep])
        fs.append(np.full(len(keep), k, dtype=np.int32))
    if not rows:
        return np.zeros(0, np.int64), np.zeros(0, np.int32), np.zeros(0, np.float32), ids
    return np.concatenate(rows).astype(np.int64), np.concatenate(fs), np.concatenate(ps).astype(np.float32), ids


def _block_hits(q, r, fq, fr):
    """Pairs (row of q, row of r) in different files with similarity of EMB_VOTE or more.

    Rows or columns with more look-alikes than 4 x EMB_HUB inside this one block can only be logos, title cards or
    blanks: they are left out, and returned so that their hits elsewhere are discarded too.
    Returns (hits (m, 2), hub rows, hub columns) as numpy arrays."""
    import torch
    s = (q @ r.T) >= EMB_VOTE
    s &= fq[:, None] != fr[None, :]
    guard = HUB_GUARD
    bad_r = s.sum(1) > guard
    bad_c = s.sum(0) > guard
    s &= ~bad_r[:, None]
    s &= ~bad_c[None, :]
    hit = torch.nonzero(s).cpu().numpy()
    bad = torch.cat((bad_r, bad_c)).cpu().numpy()
    return hit, np.flatnonzero(bad[:len(bad_r)]), np.flatnonzero(bad[len(bad_r):])


def _cat(xs):
    return np.concatenate(xs).astype(np.int64) if xs else np.zeros(0, np.int64)


def _hits_brute(data, rows, F, dev):
    """Every keyframe against every other. Returns (i, j, hub rows) as indexes into rows."""
    import torch
    n = len(rows)
    R = torch.from_numpy(data[rows].astype(np.float32)).to(dev)
    Fg = torch.from_numpy(F).to(dev)
    QC, RC = 2048, 131072
    ii, jj, hub = [], [], []
    for qs in range(0, n, QC):
        for rs in range(qs, n, RC):               # later rows only: each pair once
            hit, hq, hr = _block_hits(R[qs:qs + QC], R[rs:rs + RC], Fg[qs:qs + QC], Fg[rs:rs + RC])
            hub += [hq + qs, hr + rs]
            if len(hit):
                ii.append(hit[:, 0] + qs)
                jj.append(hit[:, 1] + rs)
    return _cat(ii), _cat(jj), _cat(hub)


def _kmeans(x, k, iters=8, seed=1):
    """Spherical k-means on unit rows. Returns (k, d) float32 unit centroids."""
    rng = np.random.default_rng(seed)
    c = x[rng.choice(len(x), k, replace=False)].copy()
    for _ in range(iters):
        a = np.empty(len(x), np.int32)
        for s in range(0, len(x), 32768):
            a[s:s + 32768] = (x[s:s + 32768] @ c.T).argmax(1)
        o = np.argsort(a, kind="stable")
        starts = np.searchsorted(a[o], np.arange(k))
        sums = np.add.reduceat(x[o], np.minimum(starts, len(x) - 1), axis=0)
        empty = np.bincount(a, minlength=k) == 0
        if empty.any():
            sums[empty] = x[rng.choice(len(x), int(empty.sum()))]
        c = (sums / np.maximum(1e-9, np.linalg.norm(sums, axis=1, keepdims=True))).astype(np.float32)
    return c


def _hits_ivf(data, rows, F, dev, probe=IVF_PROBE, stats=None):
    """Keyframes are sorted into cells around k-means centres; each keyframe is compared with the cells nearest to it.
    A pair is found when either keyframe searches the other's cell. Returns (i, j, hub rows) as indexes into rows."""
    import torch
    n = len(rows)
    k = int(min(8192, max(64, n // IVF_ROWS)))
    probe = min(probe, k)
    rng = np.random.default_rng(7)
    take = np.sort(rng.choice(n, min(n, max(100_000, 64 * k)), replace=False))
    cent = _kmeans(data[rows[take]].astype(np.float32), k)
    home = np.empty(n, np.int32)                    # the cell a keyframe is stored in
    near = np.empty((n, probe), np.int32)           # the cells it searches
    cg = torch.from_numpy(cent).to(dev)
    for s in range(0, n, 65536):
        x = torch.from_numpy(data[rows[s:s + 65536]].astype(np.float32)).to(dev)
        top = torch.topk(x @ cg.T, probe, dim=1).indices
        near[s:s + 65536] = top.cpu().numpy()
        home[s:s + 65536] = near[s:s + 65536, 0]
    order_r = np.argsort(home, kind="stable")
    r_start = np.searchsorted(home[order_r], np.arange(k + 1))
    flat = near.reshape(-1)
    order_q = np.argsort(flat, kind="stable")
    q_start = np.searchsorted(flat[order_q], np.arange(k + 1))
    q_rows = (order_q // probe).astype(np.int64)
    del flat, order_q, near
    Fg = torch.from_numpy(F).to(dev)
    if n * data.shape[1] * 2 <= GPU_RESIDENT_BYTES:
        # small enough to keep on the GPU: cells are then gathered there, which is several times faster
        Dg = torch.empty((n, data.shape[1]), dtype=torch.float16, device=dev)
        for s in range(0, n, 131072):
            Dg[s:s + 131072] = torch.from_numpy(data[rows[s:s + 131072]]).to(dev)

        def fetch(sel):
            g = torch.from_numpy(sel).to(dev)
            return Dg[g].float(), Fg[g]
    else:
        def fetch(sel):
            return torch.from_numpy(data[rows[sel]]).to(dev).float(), Fg[torch.from_numpy(sel).to(dev)]
    ii, jj, hub = [], [], []
    pairs = 0
    QC, RC = 16384, 16384
    for c in range(k):
        rr = order_r[r_start[c]:r_start[c + 1]]
        qq = q_rows[q_start[c]:q_start[c + 1]]
        if len(rr) == 0 or len(qq) == 0:
            continue
        pairs += len(rr) * len(qq)
        for rs in range(0, len(rr), RC):
            rsel = rr[rs:rs + RC]
            R, fr = fetch(rsel)
            for qs in range(0, len(qq), QC):
                qsel = qq[qs:qs + QC]
                Q, fq = fetch(qsel)
                hit, hq, hr = _block_hits(Q, R, fq, fr)
                hub += [qsel[hq], rsel[hr]]
                if len(hit):
                    ii.append(qsel[hit[:, 0]])
                    jj.append(rsel[hit[:, 1]])
    if stats is not None:
        stats.update({"cells": k, "probe": probe, "pairs_compared": pairs, "share_of_all_pairs": pairs / max(1, n * n)})
    return _cat(ii), _cat(jj), _cat(hub)


def frame_hits(frames, embs, min_quality=50, method="auto", probe=IVF_PROBE, stats=None):
    """Keyframe pairs in different files that look alike, each once with the earlier file first.

    Returns (i, j, F, P, ids): indexes into the usable keyframes, their file index and time, and the file ids."""
    import torch
    rows, F, P, ids = _usable(frames, embs, min_quality)
    n = len(rows)
    empty = np.zeros(0, np.int64)
    if n < 2:
        return empty, empty, F, P, ids
    dev = torch.device("mps" if torch.backends.mps.is_available() else "cpu")
    if method == "brute" or (method == "auto" and n <= BRUTE_MAX):
        i, j, hub = _hits_brute(embs.data, rows, F, dev)
    else:
        i, j, hub = _hits_ivf(embs.data, rows, F, dev, probe, stats)
    if len(i) == 0:
        return empty, empty, F, P, ids
    sw = F[i] > F[j]                                # earlier file first, each pair once
    a, b = np.where(sw, j, i), np.where(sw, i, j)
    key = np.unique(a * n + b)
    a, b = key // n, key % n
    if len(hub):
        bad = np.zeros(n, bool)
        bad[hub] = True
        ok = ~(bad[a] | bad[b])
        a, b = a[ok], b[ok]
    ok = np.bincount(a, minlength=n)[a] <= EMB_HUB  # too many look-alikes in later files
    a, b = a[ok], b[ok]
    ok = np.bincount(b, minlength=n)[b] <= EMB_HUB  # too many look-alikes in earlier files
    return a[ok], b[ok], F, P, ids


def candidates_emb(frames, embs, min_quality=50, method="auto", probe=IVF_PROBE, stats=None):
    """Picture-only candidates from embeddings: {(a, b): (offset_seconds, votes)} with a < b."""
    qi, rj, F, P, ids = frame_hits(frames, embs, min_quality, method, probe, stats)
    if len(qi) == 0:
        return {}
    key = F[qi].astype(np.int64) * len(ids) + F[rj].astype(np.int64)
    off = (P[rj] - P[qi]).astype(np.float64)
    o = np.argsort(key, kind="stable")
    key, off = key[o], off[o]
    kb = np.flatnonzero(key[1:] != key[:-1]) + 1
    ks = np.concatenate(([0], kb))
    ke = np.concatenate((kb, [len(key)]))
    out = {}
    for s, e in zip(ks, ke):
        if e - s < MIN_VOTES:
            continue
        d = np.sort(off[s:e])
        best, best_n = None, 0
        for k in range(len(d)):
            m = int(np.searchsorted(d, d[k] + 8.0, side="right") - k)
            if m > best_n:
                best_n, best = m, float(np.median(d[k:k + m]))
        if best_n >= MIN_VOTES:
            out[(ids[int(key[s] // len(ids))], ids[int(key[s] % len(ids))])] = (best, best_n)
    return out
