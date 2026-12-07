#!/usr/bin/env python3
"""On the LOCAL test library: the Compare player without a window. An .mp4 pair must become ready and
advance in step; an .mkv must get a preview clip from ffmpeg that plays in step too.

Both sides are muted. Preview clips go to a folder in the scratchpad, not to the user's cache.

Usage: e2e_player.py
"""
import json
import os
import subprocess
import time

from e2e_common import *  # noqa: F401,F403

guard()
CACHE = SCRATCH + f"/preview-cache-{int(time.time())}"


def play(a, b, seconds=5, seek=None):
    extra = ["--seek", seek] if seek is not None else []
    return app("player-check", "--files", f"{fid(a)},{fid(b)}", "--seconds", seconds, "--preview-cache", CACHE, *extra, code=None)


def probe(path):
    p = subprocess.run(["/opt/homebrew/bin/ffprobe", "-v", "error", "-show_entries", "stream=codec_name,height:format=duration", "-of", "json", path],
                       capture_output=True, text=True)
    return json.loads(p.stdout)


# ---- two files AVFoundation plays itself ------------------------------------------------------------------
r = play("Alpha/s01_base.mp4", "Alpha/s01_letterbox.mp4")
check("mp4: both panes reach ready-to-play, without a preview", r["ready"] and not r["reference"]["preview"] and not r["member"]["preview"], str(r)[:300])
check("mp4: time advances in both panes", r["advanced"]["reference"] > 3 and r["advanced"]["member"] > 3, str(r["advanced"]))
check("mp4: in step within 0.25 s after the first second", r["in_step"] and r["worst_drift_after_first_second"] <= 0.25, f"worst {r['worst_drift_after_first_second']}")
check("mp4: a jump lands both on the same moment", abs(r["seek"]["drift"]) <= 0.25 and abs(r["seek"]["reference"] - r["seek"]["target"]) <= 0.25, str(r["seek"]))
check("mp4: pushed a second out of step, the second file is put back", r["drift_corrected"]
      and abs(r["disturbance"]["drift_afterwards"][-1]) <= 0.25 and r["disturbance"]["corrections"] >= 1, str(r["disturbance"]))

# ---- an offset: one file has 8 s of something else in front -----------------------------------------------
r = play("Alpha/s01_base.mp4", "Alpha/s01_intro.mp4")
long_piece = max(r["pieces"], key=lambda p: p[1] - p[0])
offset = long_piece[2] - long_piece[0]
late = [s for s in r["samples"] if s["wall"] > 1.5]
check("offset: the second file plays the mapped moment, about 8 s later in its own time",
      r["in_step"] and 7 < offset < 9 and all(abs((s["member"] - s["reference"]) - offset) <= 0.25 for s in late), f"offset {offset} {late[:2]}")

# ---- a speed difference -----------------------------------------------------------------------------------
r = play("Alpha/s01_base.mp4", "Alpha/s01_speed.mp4", seconds=6)
piece = max(r["pieces"], key=lambda p: p[1] - p[0])
rate = (piece[3] - piece[2]) / (piece[1] - piece[0])
check("speed: the faster copy runs at its own rate and stays in step", r["in_step"] and 0.94 < rate < 0.98
      and abs(r["advanced"]["member"] / r["advanced"]["reference"] - rate) < 0.05, f"rate {rate} {r['advanced']} worst {r['worst_drift_after_first_second']}")

# ---- an .mkv: a preview is made ---------------------------------------------------------------------------
r = play("Alpha/s01_remux.mkv", "Alpha/s01_base.mp4")
clips = sorted(f for f in os.listdir(CACHE) if f.endswith(".mp4")) if os.path.isdir(CACHE) else []
check("mkv: the pane plays a preview, the other the file itself", r["ready"] and r["reference"]["preview"] and not r["member"]["preview"], str(r)[:300])
check("mkv: the preview was produced in the cache folder", len(clips) == 1 and r["preview_cache"] == CACHE, str(clips))
if clips:
    info = probe(os.path.join(CACHE, clips[0]))
    codecs = sorted(s["codec_name"] for s in info["streams"])
    heights = [s["height"] for s in info["streams"] if "height" in s]
    check("mkv: 60 s of H.264 and AAC, no more than 540 lines high", codecs == ["aac", "h264"] and heights and heights[0] <= 540
          and 55 <= float(info["format"]["duration"]) <= 61, f"{codecs} {heights} {info['format']['duration']}")
check("mkv: the preview plays and both panes advance in step", r["in_step"] and r["drift_corrected"] and r["advanced"]["reference"] > 3 and r["advanced"]["member"] > 3,
      f"{r['advanced']} worst {r['worst_drift_after_first_second']} seek {r['seek']} disturbance {r.get('disturbance')}")
window = r["reference"]["preview_window"]
check("mkv: the clip is played at its place in the file", window is not None and window["start"] <= r["seek"]["reference"] <= window["start"] + window["duration"], str(window))

# ---- the .mkv on the other side, and a jump past the first clip --------------------------------------------
r = play("Alpha/s01_base.mp4", "Alpha/s01_remux.mkv")
check("mkv as the second file: preview on that side, in step", r["ready"] and r["member"]["preview"] and not r["reference"]["preview"] and r["in_step"],
      f"worst {r['worst_drift_after_first_second']} seek {r['seek']}")
r = play("Gamma/Sub/s05_remux.mkv", "Gamma/Sub/s05_base.mp4", seek=100)
clips = sorted(f for f in os.listdir(CACHE) if f.endswith(".mp4"))
window = r["reference"]["preview_window"]
check("mkv, a jump beyond the first clip: another clip is made and played",
      r["in_step"] and r["reference"]["preview"] and window["start"] > 0 and len(clips) >= 3, f"{window} {len(clips)} clips, seek {r['seek']}")
print(f"preview clips made for this check: {len(clips)} in {CACHE}")
finish("player")