"""Synthetic benchmark: transformed copies with known answers.

  python -m dupelim.bench make --out DIR [--sources 8] [--seconds 180]   build excerpts and variants from scanned files
  python -m dupelim.bench make --out DIR --synthetic [--sources 7]        the same from rendered videos (no one's footage)
  python -m dupelim.bench score --out DIR                                 compare the matcher's output with the expected answers

Between the two, scan and match DIR with DUPELIM_DATA pointing at DIR/data.
"""
import argparse
import collections
import concurrent.futures
import json
import os
import sqlite3
import subprocess

from . import config

ENC = ["-c:v", "h264_videotoolbox", "-b:v", "1800k", "-c:a", "aac", "-b:a", "96k", "-movflags", "+faststart"]

# name -> (expected relation between base and variant, what it tests)
EXPECTED = collections.OrderedDict([
    ("remux", ("same_video", "same streams in an MKV container")),
    ("480p", ("same_video", "rescaled to 480p, lower bitrate")),
    ("low", ("same_video", "360p, 350 kbit/s video, 32 kbit/s mono audio")),
    ("fps", ("same_video", "frame rate changed to 23.976")),
    ("crop", ("same_video", "20% cropped away and scaled back up")),
    ("letterbox", ("same_video", "black bars added")),
    ("watermark", ("same_video", "two opaque overlays")),
    ("mirror", ("same_video", "flipped horizontally")),
    ("trim", ("variant_in_base", "first 20% and last 10% removed")),
    ("clip", ("variant_in_base", "45-second excerpt")),
    ("intro", ("same_video", "8 s of another video prepended (4% longer: still the same video)")),
    ("outro", ("same_video", "10 s of another video appended (5% longer: still the same video)")),
    ("speed", ("same_video", "sped up by 25/24 with pitch")),
    ("mute", ("same_video", "audio removed")),
    ("music", ("same_video", "audio replaced with another video's")),
])


def ff(args, log):
    p = subprocess.run([config.FFMPEG, "-nostdin", "-hide_banner", "-loglevel", "error", "-y"] + args, capture_output=True, text=True)
    if p.returncode != 0:
        log.append((args[-1], (p.stderr.strip().splitlines() or ["?"])[-1][:200]))
    return p.returncode == 0


def _library_sources(args):
    con = sqlite3.connect(f"file:{config.DB_PATH}?mode=ro", uri=True)
    con.row_factory = sqlite3.Row
    rows = con.execute(
        "SELECT id, path, rel_path, duration, width, height FROM files WHERE status='done' AND duration BETWEEN ? AND 2400 "
        "AND size BETWEEN 40e6 AND 600e6 AND audio_tracks >= 1 AND width > height AND vcodec='h264' AND ext='.mp4' ORDER BY id",
        (args.seconds + 120,)).fetchall()
    seen, sources = set(), []
    for r in rows[::max(1, len(rows) // (args.sources * 6))]:
        top = r["rel_path"].split("/")[0]
        if top in seen and len(seen) < 6:
            continue
        seen.add(top)
        sources.append(r)
        if len(sources) == args.sources:
            break
    return sources


def make(args):
    out = os.path.abspath(args.out)
    os.makedirs(os.path.join(out, "videos"), exist_ok=True)
    log, jobs, manifest = [], [], []
    T = args.seconds
    if args.synthetic:
        from . import synth
        sources = list(range(args.sources))
        for k in sources:
            base = os.path.join(out, "videos", f"s{k:02d}_base.mp4")
            if not os.path.exists(base):
                synth.render(base, 1000 + k, T)
            manifest.append({"source": k, "synthetic_seed": 1000 + k, "base": os.path.basename(base)})
    else:
        sources = _library_sources(args)
        for k, r in enumerate(sources):
            base = os.path.join(out, "videos", f"s{k:02d}_base.mp4")
            if not os.path.exists(base):
                ff(["-ss", str(max(0, r["duration"] / 2 - T / 2)), "-t", str(T), "-i", r["path"], "-c", "copy", "-movflags", "+faststart", base], log)
            manifest.append({"source": k, "file_id": r["id"], "base": os.path.basename(base)})
    w, h = 1280, 720
    for k in range(len(sources)):
        base = os.path.join(out, "videos", f"s{k:02d}_base.mp4")
        donor = os.path.join(out, "videos", f"s{(k + 1) % len(sources):02d}_base.mp4")

        def v(name, ext="mp4", k=k):
            return os.path.join(out, "videos", f"s{k:02d}_{name}.{ext}")
        norm = f"scale={w}:{h}:force_original_aspect_ratio=decrease,pad={w}:{h}:(ow-iw)/2:(oh-ih)/2,setsar=1,fps=30"
        anorm = "aresample=44100,aformat=sample_fmts=fltp:channel_layouts=stereo"
        jobs += [
            (["-i", base, "-c", "copy", v("remux", "mkv")]),
            (["-i", base, "-vf", "scale=-2:480", "-c:v", "h264_videotoolbox", "-b:v", "900k", "-c:a", "aac", "-b:a", "64k", v("480p")]),
            (["-i", base, "-vf", "scale=-2:360", "-c:v", "h264_videotoolbox", "-b:v", "350k", "-c:a", "aac", "-b:a", "32k", "-ac", "1", v("low")]),
            (["-i", base, "-vf", "fps=24000/1001"] + ENC + [v("fps")]),
            (["-i", base, "-vf", "crop=iw*0.8:ih*0.8,scale=trunc(iw/0.8/2)*2:trunc(ih/0.8/2)*2"] + ENC + [v("crop")]),
            (["-i", base, "-vf", "pad=iw:trunc(iw*3/4/2)*2:0:(oh-ih)/2:black"] + ENC + [v("letterbox")]),
            (["-i", base, "-vf", "drawbox=x=iw*0.72:y=ih*0.06:w=iw*0.24:h=ih*0.10:color=white@0.85:t=fill,"
                                 "drawbox=x=iw*0.02:y=ih*0.90:w=iw*0.30:h=ih*0.07:color=red@0.7:t=fill"] + ENC + [v("watermark")]),
            (["-i", base, "-vf", "hflip"] + ENC + [v("mirror")]),
            (["-ss", str(T * 0.2), "-t", str(T * 0.7), "-i", base] + ENC + [v("trim")]),
            (["-ss", str(T * 0.4), "-t", "45", "-i", base] + ENC + [v("clip")]),
            (["-t", "8", "-i", donor, "-i", base, "-filter_complex",
              f"[0:v]{norm}[v0];[1:v]{norm}[v1];[0:a]{anorm}[a0];[1:a]{anorm}[a1];[v0][a0][v1][a1]concat=n=2:v=1:a=1[v][a]",
              "-map", "[v]", "-map", "[a]"] + ENC + [v("intro")]),
            (["-i", base, "-t", "10", "-i", donor, "-filter_complex",
              f"[0:v]{norm}[v0];[1:v]{norm}[v1];[0:a]{anorm}[a0];[1:a]{anorm}[a1];[v0][a0][v1][a1]concat=n=2:v=1:a=1[v][a]",
              "-map", "[v]", "-map", "[a]"] + ENC + [v("outro")]),
            (["-i", base, "-filter_complex", "[0:v]setpts=PTS/1.0416667[v];[0:a]aresample=44100,asetrate=44100*1.0416667,aresample=44100[a]",
              "-map", "[v]", "-map", "[a]"] + ENC + [v("speed")]),
            (["-i", base, "-an", "-c:v", "h264_videotoolbox", "-b:v", "1800k", "-movflags", "+faststart", v("mute")]),
            (["-i", base, "-i", donor, "-map", "0:v:0", "-map", "1:a:0", "-shortest"] + ENC + [v("music")]),
        ]
    todo = [j for j in jobs if not os.path.exists(j[-1])]
    with concurrent.futures.ThreadPoolExecutor(max_workers=3) as ex:
        list(ex.map(lambda j: ff(j, log), todo))
    json.dump({"sources": manifest, "seconds": T}, open(os.path.join(out, "manifest.json"), "w"), indent=1)
    made = len([f for f in os.listdir(os.path.join(out, "videos")) if not f.startswith(".")])
    print(f"benchmark: {len(sources)} sources, {made} files in {out}/videos; {len(log)} encode failures")
    for name, err in log[:8]:
        print("  failed:", os.path.basename(name), "-", err)


def score(args):
    out = os.path.abspath(args.out)
    con = sqlite3.connect(f"file:{os.path.join(out, 'data', 'library.sqlite')}?mode=ro", uri=True)
    con.row_factory = sqlite3.Row
    files = {r["name"]: r for r in con.execute("SELECT id, name, status, error, duration, sha256 FROM files")}
    # two sources can turn out to be copies of each other in the library: keep the first, set the rest aside
    seen_sha, dup_src = {}, set()
    for name in sorted(files):
        if name.endswith("_base.mp4") and files[name]["sha256"]:
            if files[name]["sha256"] in seen_sha:
                dup_src.add(name[:3])
            seen_sha.setdefault(files[name]["sha256"], name[:3])
    if dup_src:
        print(f"sources set aside because they duplicate another source: {sorted(dup_src)}")
    files = {n: f for n, f in files.items() if n[:3] not in dup_src}
    by_id = {r["id"]: r["name"] for r in files.values()}
    pairs = {(r["a"], r["b"]): r for r in con.execute("SELECT * FROM pairs") if r["a"] in by_id and r["b"] in by_id}
    n_src = len({n[:3] for n in files})
    res = collections.OrderedDict((k, [0, 0, 0]) for k in EXPECTED)   # found, relation right, total
    detail = collections.defaultdict(list)
    for name, f in files.items():
        src, _, rest = name.partition("_")
        var = rest.rsplit(".", 1)[0]
        if var == "base" or var not in EXPECTED:
            continue
        base = files.get(f"{src}_base.mp4")
        if base is None:
            continue
        res[var][2] += 1
        a, b = sorted((base["id"], f["id"]))
        p = pairs.get((a, b))
        if p is None:
            detail[var].append("not found")
            continue
        res[var][0] += 1
        rel = p["relation"]
        base_is_a = base["id"] == a
        got = {"same_video": "same_video", "identical": "same_video", "overlap": "overlap",
               "a_in_b": "base_in_variant" if base_is_a else "variant_in_base",
               "b_in_a": "variant_in_base" if base_is_a else "base_in_variant"}.get(rel, rel)
        if got == EXPECTED[var][0]:
            res[var][1] += 1
        else:
            detail[var].append(f"{got} (conf {p['confidence']:.2f})")
    print(f"{'transformation':11s} found  right  of   what it tests")
    for var, (found, right, total) in res.items():
        note = ("   e.g. " + collections.Counter(detail[var]).most_common(1)[0][0]) if detail[var] and right < total else ""
        print(f"{var:11s} {found:5d} {right:6d} {total:3d}   {EXPECTED[var][1]}{note}")
    # false links: pairs between different sources, other than the expected shared passages
    wrong = collections.Counter()
    for (a, b), p in pairs.items():
        na, nb = by_id[a], by_id[b]
        if na[:3] != nb[:3]:
            va, vb = na.partition("_")[2].rsplit(".", 1)[0], nb.partition("_")[2].rsplit(".", 1)[0]
            level = "confident" if p["confidence"] >= 0.7 else "for review"
            kind = "replaced-audio copy against the audio's donor" if "music" in (va, vb) else "/".join(sorted((va, vb)))
            wrong[(level, kind)] += 1
    print(f"\nlinks between different sources ({n_src} sources): {sum(wrong.values())}")
    for k, c in sorted(wrong.items()):
        print("  ", c, k)
    print("confident links between different sources (false positives):", sum(c for k, c in wrong.items() if k[0] == "confident"))
    failed = [(n, f["error"]) for n, f in files.items() if f["status"] != "done"]
    if failed:
        print("not scanned:", failed[:5])


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    a = sub.add_parser("make")
    a.add_argument("--out", required=True)
    a.add_argument("--sources", type=int, default=8)
    a.add_argument("--seconds", type=int, default=180)
    a.add_argument("--synthetic", action="store_true", help="render the sources instead of cutting them from the scanned library")
    a.set_defaults(fn=make)
    a = sub.add_parser("score")
    a.add_argument("--out", required=True)
    a.set_defaults(fn=score)
    args = ap.parse_args()
    args.fn(args)


if __name__ == "__main__":
    main()
