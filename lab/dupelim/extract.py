"""Quick pass for one file.

One sequential read of the file (in large blocks, which also computes its SHA-256) keeps the page
cache ahead of a single ffmpeg process that decodes the whole audio track and the video keyframes.
Audio goes to Chromaprint (normal speed plus two speed variants); keyframes become small JPEG
thumbnails and PDQ hashes.
"""
import hashlib
import io
import json
import os
import re
import subprocess
import threading
import time

import numpy as np
from PIL import Image

from . import config
from .chromaprint import Fingerprinter
from .feeder import Feeder
from .pdq import pdq_batch

PTS_RE = re.compile(r"pts_time:\s*(-?[0-9]+\.?[0-9]*)")


class ExtractError(Exception):
    pass


def _f(x):
    try:
        v = float(x)
        return v if v == v else None
    except (TypeError, ValueError):
        return None


def _i(x):
    try:
        return int(float(x))
    except (TypeError, ValueError):
        return None


def probe(path, source=None, timeout=60):
    """What ffprobe says about the file. `source` replaces the path as its input (options, then the input)."""
    try:
        p = subprocess.run([config.FFPROBE, "-v", "error", "-print_format", "json", "-show_format", "-show_streams"] + (source or [path]),
                           capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        raise ExtractError("ffprobe: timeout" + (" (as a stream too)" if source else ""))
    if p.returncode != 0:
        raise ExtractError("ffprobe: " + (p.stderr.strip().splitlines() or ["failed"])[-1][:200])
    try:
        j = json.loads(p.stdout)
    except ValueError:
        raise ExtractError("ffprobe: unreadable output")
    fmt = j.get("format", {})
    info = {
        "container": fmt.get("format_name"), "duration": _f(fmt.get("duration")), "bitrate": _i(fmt.get("bit_rate")),
        "tags_json": json.dumps(fmt.get("tags"), ensure_ascii=False)[:4000] if fmt.get("tags") else None,
        "vcodec": None, "width": None, "height": None, "fps": None, "rotation": None,
        "acodec": None, "audio_tracks": 0, "channels": None, "sample_rate": None,
    }
    streams = j.get("streams", [])
    vs = [s for s in streams if s.get("codec_type") == "video" and not s.get("disposition", {}).get("attached_pic")]
    aus = [s for s in streams if s.get("codec_type") == "audio"]
    info["audio_tracks"] = len(aus)
    if aus:
        info["acodec"], info["channels"], info["sample_rate"] = aus[0].get("codec_name"), _i(aus[0].get("channels")), _i(aus[0].get("sample_rate"))
    sar = None
    if vs:
        v = vs[0]
        info["vcodec"], info["width"], info["height"] = v.get("codec_name"), _i(v.get("width")), _i(v.get("height"))
        num, _, den = (v.get("avg_frame_rate") or "0/1").partition("/")
        n, d = _f(num), _f(den or 1)
        info["fps"] = round(n / d, 3) if n and d else None
        rot = None
        for sd in v.get("side_data_list", []) or []:
            if "rotation" in sd:
                rot = _i(sd["rotation"])
        if rot is None:
            rot = _i((v.get("tags") or {}).get("rotate"))
        info["rotation"] = rot
        sar = v.get("sample_aspect_ratio")
        if info["duration"] is None:
            info["duration"] = _f(v.get("duration"))
    return info, bool(vs and info["width"] and info["height"]), bool(aus), sar


def frame_size(width, height, rotation, sar):
    w, h = float(width), float(height)
    if sar and ":" in sar:
        a, _, b = sar.partition(":")
        a, b = _f(a), _f(b)
        if a and b and a > 0 and b > 0 and abs(a / b - 1) > 0.01:
            w = w * a / b
    if rotation and abs(int(rotation)) % 180 == 90:
        w, h = h, w
    side = config.FRAME_LONG_SIDE
    if w >= h:
        return side, max(2, int(round(h * side / w / 2)) * 2)
    return max(2, int(round(w * side / h / 2)) * 2), side


def _read_exact(f, n):
    chunks, got = [], 0
    while got < n:
        b = f.read(n - got)
        if not b:
            return None
        chunks.append(b)
        got += len(b)
    return chunks[0] if len(chunks) == 1 else b"".join(chunks)


def process_file(path, size, file_id, direct=False):
    """Returns a dict of results. Raises ExtractError when nothing useful could be extracted.

    By default ffmpeg is fed from memory (see feeder.py). With direct=True it reads the file itself while a
    second thread reads ahead through the system's file cache: the earlier method, kept as the fallback."""
    opened = []
    try:
        return _process_file(path, size, file_id, direct, opened.append)
    finally:
        for f in opened:
            f.close()


def _process_file(path, size, file_id, direct, keep):
    t0 = time.time()
    streamed = False
    try:
        info, has_v, has_a, sar = probe(path)
    except ExtractError as e:
        if direct or "timeout" not in str(e):
            raise
        # Some MP4 files are cut into thousands of small data boxes. With a seekable input ffmpeg lists them all
        # before it starts, one round trip to the NAS per box, which takes minutes. Read as a stream, from memory
        # and without seeking, it stops at the first box and takes the rest as it comes.
        first = Feeder(path, ["p"])
        keep(first)
        first.start()
        try:
            info, has_v, has_a, sar = probe(path, ["-seekable", "0", first.url("p")], timeout=600)
        finally:
            first.close()
        streamed = True
        if info.get("bitrate") is None and info.get("duration"):
            info["bitrate"] = int(size * 8 / info["duration"])
    duration = info.get("duration") or 0.0
    state = {"prefetched": 0, "frames": 0, "audio": 0, "sha": None, "err": None}
    out = {}
    stop = threading.Event()

    def prefetch():
        h = hashlib.sha256()
        try:
            with open(path, "rb", buffering=0) as f:
                while not stop.is_set():
                    # stay at most ~1.5 GB ahead of the decoder so the cache is not evicted before use
                    if duration > 0 and size > 2 * 1024 ** 3 and has_a:
                        consumed = size * min(1.0, (state["audio"] / config.AUDIO_RATE) / duration)
                        if state["prefetched"] - consumed > 1.5 * 1024 ** 3 and not out.get("ffmpeg_done"):
                            time.sleep(0.05)
                            continue
                    b = f.read(config.PREFETCH_BLOCK)
                    if not b:
                        break
                    h.update(b)
                    state["prefetched"] += len(b)
            if not stop.is_set():
                state["sha"] = h.hexdigest()
        except OSError as e:
            state["err"] = f"read: {e}"

    feeder = None
    tp = threading.Thread(target=prefetch, daemon=True)
    if direct:
        tp.start()
    else:
        feeder = Feeder(path, [who for who, has in (("a", has_a), ("v", has_v)) if has])
        keep(feeder)
        feeder.start()

    def source(who):
        if feeder:
            # forward skips of up to 8 MB are read through rather than answered with a new request
            return ["-short_seek_size", str(8 * 1024 * 1024)] + (["-seekable", "0"] if streamed else []) + ["-i", feeder.url(who)]
        return ["-i", path]

    # Sound and picture are decoded by two ffmpeg processes, so that each reads its own track straight through
    # the file. One process reading both follows the timestamps, and has to jump back and forth in files that
    # store the sound for a moment far from its picture.
    threads, procs = [], {}
    base = [config.FFMPEG, "-nostdin", "-hide_banner", "-nostats"]
    ar = vr = None
    if has_a:
        ar, aw = os.pipe()
        cmd = base + ["-loglevel", "error"] + source("a") + [
            "-map", "0:a:0", "-vn", "-ac", "1", "-ar", str(config.AUDIO_RATE), "-f", "s16le", f"pipe:{aw}"]
        procs["a"] = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, pass_fds=[aw])
        os.close(aw)
    if has_v:
        vr, vw = os.pipe()
        fw, fh = frame_size(info["width"], info["height"], info.get("rotation"), sar)
        vf = (f"select='isnan(prev_selected_t)+gte(t-prev_selected_t,{config.FRAME_MIN_SPACING})',"
              f"scale={fw}:{fh}:flags=bilinear,setsar=1,showinfo=checksum=0")
        cmd = base + ["-loglevel", "info", "-skip_frame:v", "nokey"] + source("v") + [
            "-map", "0:V:0", "-an", "-vf", vf, "-fps_mode", "passthrough", "-pix_fmt", "rgb24", "-f", "rawvideo", f"pipe:{vw}"]
        procs["v"] = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, pass_fds=[vw])
        os.close(vw)

    def audio_reader():
        try:
            rates = [config.AUDIO_RATE, round(config.AUDIO_RATE * config.SPEED_FAST), round(config.AUDIO_RATE * config.SPEED_SLOW)]
            fps = [Fingerprinter(r) for r in rates]
            rem = b""
            with os.fdopen(ar, "rb", buffering=0) as f:
                while True:
                    b = f.read(1 << 16)
                    if not b:
                        break
                    if rem:
                        b = rem + b
                    if len(b) & 1:
                        rem, b = b[-1:], b[:-1]
                    else:
                        rem = b""
                    for fp in fps:
                        fp.feed(b)
                    state["audio"] += len(b) // 2
            out["fp"] = [fp.finish() for fp in fps]
        except Exception as e:  # noqa: BLE001
            state["err"] = f"audio: {e}"

    def video_reader():
        try:
            nbytes = fw * fh * 3
            grays, jpegs = [], []
            with os.fdopen(vr, "rb", buffering=0) as f:
                while True:
                    buf = _read_exact(f, nbytes)
                    if buf is None:
                        break
                    img = Image.frombuffer("RGB", (fw, fh), buf, "raw", "RGB", 0, 1)
                    grays.append(np.asarray(img.convert("L").resize((64, 64), Image.Resampling.BOX)))
                    bio = io.BytesIO()
                    img.save(bio, "JPEG", quality=config.JPEG_QUALITY)
                    jpegs.append(bio.getvalue())
                    state["frames"] += 1
            out["grays"], out["jpegs"] = grays, jpegs
        except Exception as e:  # noqa: BLE001
            state["err"] = f"video: {e}"

    def err_reader(who):
        pts, tail = [], []
        for line in procs[who].stderr:
            s = line.decode("utf-8", "replace")
            if "Parsed_showinfo" in s:
                m = PTS_RE.search(s)
                if m:
                    pts.append(float(m.group(1)))
            else:
                s = s.strip()
                if s:
                    tail.append(s)
                    del tail[:-8]
        out["tail_" + who] = tail
        if who == "v":
            out["pts"] = pts

    if has_a:
        threads.append(threading.Thread(target=audio_reader, daemon=True))
    if has_v:
        threads.append(threading.Thread(target=video_reader, daemon=True))
    for who in procs:
        threads.append(threading.Thread(target=err_reader, args=(who,), daemon=True))
    for t in threads:
        t.start()

    def reading():
        return feeder.reader.is_alive() if feeder else tp.is_alive()

    def running():
        return [who for who, pr in procs.items() if pr.poll() is None]

    stalled = False
    last, last_change = None, time.time()
    ended = set()
    while running() or reading():
        time.sleep(0.2)
        for who, pr in procs.items():
            if pr.poll() is not None and who not in ended:
                ended.add(who)
                if feeder:
                    feeder.finish(who)
        if not running():
            out["ffmpeg_done"] = True
            if feeder and not feeder.draining:
                feeder.drain()                  # nothing left to decode: only the hash still needs the rest of the file
        if feeder:
            state["prefetched"] = feeder.read_pos
        cur = (state["prefetched"], state["frames"], state["audio"])
        if cur != last:
            last, last_change = cur, time.time()
        elif time.time() - last_change > config.STALL_SECONDS:
            stalled = True
            stop.set()
            for who in running():
                procs[who].kill()
            break
    for t in threads:
        t.join(timeout=30)
    if feeder:
        feeder.reader.join(timeout=30)
        state["sha"] = feeder.digest
        state["err"] = state["err"] or feeder.err
        out["feeder"] = (feeder.direct_bytes, feeder.connections)
        feeder.close()
    else:
        tp.join(timeout=30)
    if stalled:
        raise ExtractError("stalled: no progress for %d s" % config.STALL_SECONDS)
    if state["err"] and state["sha"] is None:
        raise ExtractError(state["err"])

    fps = out.get("fp") or [np.zeros(0, np.uint32)] * 3
    jpegs = out.get("jpegs") or []
    grays = out.get("grays") or []
    pts = out.get("pts") or []
    n = min(len(jpegs), len(pts))
    warn = []
    if len(jpegs) != len(pts):
        warn.append(f"frames {len(jpegs)} vs timestamps {len(pts)}")
    for who, pr in procs.items():
        if pr.returncode not in (0, None):
            what = "sound" if who == "a" else "picture"
            warn.append("ffmpeg (%s) exit %s: %s" % (what, pr.returncode, (out.get("tail_" + who) or ["?"])[-1][:160]))
    if state["err"]:
        warn.append(state["err"])
    if (has_v or has_a) and n == 0 and len(fps[0]) == 0:
        msg = "; ".join(warn) or "no audio or video could be decoded"
        raise ExtractError(msg[:400])

    hashes, quality = pdq_batch(np.stack(grays[:n]) if n else np.zeros((0, 64, 64), np.uint8))
    pack_path = None
    offsets = np.zeros(n + 1, dtype=np.uint64)
    if n:
        d = config.FRAMES_DIR / f"{file_id // 1000:04d}"
        d.mkdir(parents=True, exist_ok=True)
        pack_path = d / f"{file_id}.jpgs"
        pos = 0
        tmp = pack_path.with_suffix(".tmp")
        with open(tmp, "wb") as f:
            for k in range(n):
                offsets[k] = pos
                f.write(jpegs[k])
                pos += len(jpegs[k])
            offsets[n] = pos
        os.replace(tmp, pack_path)

    sample = hashlib.sha256(str(size).encode())
    try:
        with open(path, "rb", buffering=0) as f:
            for off in (0, max(0, size // 2 - 512 * 1024), max(0, size - 1024 * 1024)):
                f.seek(off)
                sample.update(f.read(1024 * 1024))
        sample_hash = sample.hexdigest()
    except OSError:
        sample_hash = None

    res = dict(info)
    res.update({
        "sha256": state["sha"], "sample_hash": sample_hash,
        "fp": fps[0].astype("<u4").tobytes(), "fp_fast": fps[1].astype("<u4").tobytes(), "fp_slow": fps[2].astype("<u4").tobytes(),
        "n_audio_items": int(len(fps[0])), "n_frames": int(n),
        "frame_w": fw if has_v else None, "frame_h": fh if has_v else None,
        "pts": np.asarray(pts[:n], dtype="<f4").tobytes(), "pdq": hashes.tobytes(), "quality": quality.tobytes(),
        "offsets": offsets.astype("<u8").tobytes(), "pack_path": str(pack_path) if pack_path else None,
        "extract_seconds": time.time() - t0, "warning": "; ".join(warn)[:400] or None,
        "feeder": out.get("feeder"),
    })
    return res
