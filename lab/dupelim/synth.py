"""Synthetic source videos for the benchmark and the test library: no one's real footage.

Each source is rendered from its own random seed: scenes of a few seconds, each with its own background
and moving shapes, and a soundtrack of random notes in a few voices. Different seeds give videos that
look and sound unrelated, which is what the matcher has to tell apart; the same seed gives the same video.

  python -m dupelim.synth --out DIR --sources 3 --seconds 180
"""
import argparse
import math
import os
import random
import subprocess
import sys
import wave

import numpy as np
from PIL import Image, ImageDraw

from . import config

W, H, FPS = 960, 540, 25
RATE = 44100


def _palette(rng):
    base = rng.random()
    out = []
    for i in range(6):
        h = (base + rng.uniform(-0.18, 0.18) + (0.5 if i % 3 == 2 else 0)) % 1.0
        s, v = rng.uniform(0.35, 1.0), rng.uniform(0.25, 1.0)
        out.append(tuple(int(255 * c) for c in _hsv(h, s, v)))
    return out


def _hsv(h, s, v):
    i = int(h * 6) % 6
    f = h * 6 - int(h * 6)
    p, q, t = v * (1 - s), v * (1 - f * s), v * (1 - (1 - f) * s)
    return [(v, t, p), (q, v, p), (p, v, t), (p, q, v), (t, p, v), (v, p, q)][i]


def _scenes(rng, seconds):
    t, out = 0.0, []
    while t < seconds:
        length = min(rng.uniform(2.0, 6.0), seconds - t)
        colors = _palette(rng)
        shapes = []
        for _ in range(rng.randint(5, 12)):
            size = rng.uniform(0.06, 0.35) * H
            shapes.append({
                "kind": rng.choice(["ellipse", "rect", "poly"]),
                "x": rng.uniform(-0.1, 1.1) * W, "y": rng.uniform(-0.1, 1.1) * H,
                "dx": rng.uniform(-60, 60), "dy": rng.uniform(-40, 40),
                "size": size, "spin": rng.uniform(-1.2, 1.2), "angle": rng.uniform(0, math.tau),
                "sides": rng.randint(3, 7), "color": rng.choice(colors), "outline": rng.choice(colors),
            })
        stripes = [(rng.uniform(0, W), rng.uniform(8, 80), rng.choice(colors)) for _ in range(rng.randint(0, 6))]
        out.append({"start": t, "end": t + length, "top": colors[0], "bottom": colors[1], "shapes": shapes,
                    "stripes": stripes, "drift": rng.uniform(-30, 30)})
        t += length
    return out


def _frame(scene, t):
    img = Image.new("RGB", (W, H))
    top, bottom = np.array(scene["top"], float), np.array(scene["bottom"], float)
    ramp = np.linspace(0, 1, H)[:, None]
    grad = (top * (1 - ramp) + bottom * ramp).astype(np.uint8)
    img.paste(Image.fromarray(np.repeat(grad[:, None, :], W, axis=1)))
    d = ImageDraw.Draw(img)
    local = t - scene["start"]
    for x, width, color in scene["stripes"]:
        x = (x + scene["drift"] * local) % W
        d.rectangle([x, 0, x + width, H], fill=color)
    for s in scene["shapes"]:
        x, y, r = s["x"] + s["dx"] * local, s["y"] + s["dy"] * local, s["size"]
        a = s["angle"] + s["spin"] * local
        if s["kind"] == "ellipse":
            d.ellipse([x - r, y - r * 0.7, x + r, y + r * 0.7], fill=s["color"], outline=s["outline"], width=4)
        elif s["kind"] == "rect":
            pts = [(x + r * math.cos(a + k * math.pi / 2 + 0.6), y + r * 0.6 * math.sin(a + k * math.pi / 2 + 0.6)) for k in range(4)]
            d.polygon(pts, fill=s["color"], outline=s["outline"])
        else:
            pts = [(x + r * math.cos(a + k * math.tau / s["sides"]), y + r * math.sin(a + k * math.tau / s["sides"])) for k in range(s["sides"])]
            d.polygon(pts, fill=s["color"], outline=s["outline"])
    return img


def _audio(rng, seconds):
    n = int(seconds * RATE)
    out = np.zeros((n, 2), np.float32)
    root = rng.uniform(110, 220)
    scale = rng.choice([[0, 2, 4, 5, 7, 9, 11], [0, 2, 3, 5, 7, 8, 10], [0, 3, 5, 7, 10], [0, 2, 4, 7, 9]])
    for voice in range(3):
        t = rng.uniform(0, 0.3)
        octave = [0.5, 1, 2][voice]
        pan = rng.uniform(0.2, 0.8)
        while t < seconds:
            length = rng.choice([0.12, 0.18, 0.25, 0.35, 0.5, 0.7])
            if rng.random() > 0.15:
                step = rng.choice(scale) + 12 * rng.randint(0, 1)
                f = root * octave * 2 ** (step / 12)
                i0, i1 = int(t * RATE), min(n, int((t + length) * RATE))
                tt = np.arange(i1 - i0) / RATE
                env = np.minimum(1, tt / 0.01) * np.exp(-tt * rng.uniform(2, 7))
                tone = (np.sin(math.tau * f * tt) + 0.4 * np.sin(math.tau * 2 * f * tt) + 0.2 * np.sin(math.tau * 3 * f * tt)) * env * 0.18
                out[i0:i1, 0] += tone * (1 - pan)
                out[i0:i1, 1] += tone * pan
            t += length
    # a few percussive hits
    t = 0.0
    beat = rng.uniform(0.3, 0.6)
    while t < seconds:
        if rng.random() < 0.6:
            i0 = int(t * RATE)
            k = min(n - i0, int(0.08 * RATE))
            hit = np.array([rng.uniform(-1, 1) for _ in range(k)], np.float32) * np.exp(-np.arange(k) / RATE * 50) * 0.25
            out[i0:i0 + k] += hit[:, None]
        t += beat
    peak = np.abs(out).max() or 1
    return (out / peak * 0.8 * 32767).astype(np.int16)


def render(path, seed, seconds):
    """One synthetic source video with sound, at `path` (MP4, H.264 and AAC)."""
    rng = random.Random(seed)
    scenes = _scenes(rng, seconds)
    pcm = _audio(random.Random(seed * 7919 + 1), seconds)
    wav = path + ".wav"
    with wave.open(wav, "wb") as w:
        w.setnchannels(2)
        w.setsampwidth(2)
        w.setframerate(RATE)
        w.writeframes(pcm.tobytes())
    cmd = [config.FFMPEG, "-nostdin", "-hide_banner", "-loglevel", "error", "-y",
           "-f", "rawvideo", "-pix_fmt", "rgb24", "-s", f"{W}x{H}", "-r", str(FPS), "-i", "-", "-i", wav,
           "-c:v", "h264_videotoolbox", "-b:v", "2500k", "-g", str(FPS * 2), "-pix_fmt", "yuv420p",
           "-c:a", "aac", "-b:a", "128k", "-shortest", "-movflags", "+faststart", path]
    p = subprocess.Popen(cmd, stdin=subprocess.PIPE, stderr=subprocess.PIPE)
    i = 0
    for k in range(int(seconds * FPS)):
        t = k / FPS
        while i < len(scenes) - 1 and t >= scenes[i]["end"]:
            i += 1
        p.stdin.write(_frame(scenes[i], t).tobytes())
    p.stdin.close()
    err = p.stderr.read().decode(errors="replace")
    p.wait()
    os.remove(wav)
    if p.returncode != 0:
        raise RuntimeError(f"ffmpeg failed for {path}: {err.strip()[-300:]}")
    return path


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--out", required=True)
    ap.add_argument("--sources", type=int, default=3)
    ap.add_argument("--seconds", type=int, default=180)
    ap.add_argument("--first", type=int, default=0, help="number of the first source")
    args = ap.parse_args()
    os.makedirs(args.out, exist_ok=True)
    for k in range(args.first, args.first + args.sources):
        path = os.path.join(args.out, f"s{k:02d}_base.mp4")
        if not os.path.exists(path):
            render(path, 1000 + k, args.seconds)
            print(path, file=sys.stderr)


if __name__ == "__main__":
    main()
