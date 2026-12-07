"""Copy-detection embeddings (SSCD) for the stored keyframe thumbnails.

  python -m dupelim.embed run [--hours 6]     embed every scanned file that has thumbnails but no embeddings yet
  python -m dupelim.embed bench               time the model on this machine

Embeddings are L2-normalised 512-dimensional vectors stored as float16, one row per file.
"""
import argparse
import concurrent.futures
import io
import time

import numpy as np
import torch
from PIL import Image

from . import config, db

MODEL_NAME = "sscd_disc_mixup"
MODEL_PATH = config.MODELS_DIR / "sscd_disc_mixup.torchscript.pt"
SIZE = 224
BATCH = 64

SCHEMA = """
CREATE TABLE IF NOT EXISTS embeddings (
    file_id INTEGER PRIMARY KEY,
    model TEXT NOT NULL,
    dim INTEGER NOT NULL,
    n INTEGER NOT NULL,
    emb BLOB
);
"""


def load_model():
    dev = torch.device("mps" if torch.backends.mps.is_available() else "cpu")
    model = torch.jit.load(str(MODEL_PATH), map_location="cpu").eval().to(dev)
    mean = torch.tensor([0.485, 0.456, 0.406], device=dev).view(1, 3, 1, 1)
    std = torch.tensor([0.229, 0.224, 0.225], device=dev).view(1, 3, 1, 1)
    return model, dev, mean, std


def decode(jpeg):
    return np.asarray(Image.open(io.BytesIO(jpeg)).convert("RGB").resize((SIZE, SIZE), Image.Resampling.BILINEAR))


def embed_images(model, dev, mean, std, imgs):
    out = []
    for s in range(0, len(imgs), BATCH):
        x = torch.from_numpy(np.stack(imgs[s:s + BATCH])).to(dev).permute(0, 3, 1, 2).float().div_(255.0)
        with torch.no_grad():
            e = torch.nn.functional.normalize(model((x - mean) / std), dim=1)
        out.append(e.float().cpu().numpy())
    return np.concatenate(out).astype(np.float16) if out else np.zeros((0, 512), np.float16)


def run(args):
    con = db.connect()
    con.executescript(SCHEMA)
    model, dev, mean, std = load_model()
    pool = concurrent.futures.ThreadPoolExecutor(max_workers=4)
    deadline = time.time() + args.hours * 3600
    done_frames, t0 = 0, time.time()
    while time.time() < deadline and not config.STOP_FILE.exists():
        rows = con.execute(
            "SELECT fr.file_id, fr.n, fr.offsets, fr.pack_path FROM frames fr LEFT JOIN embeddings e ON e.file_id = fr.file_id "
            "WHERE fr.n > 0 AND e.file_id IS NULL LIMIT 200").fetchall()
        if not rows:
            if db.get_meta(con, "scan_state") != "running":
                break
            time.sleep(20)
            continue
        for r in rows:
            off = np.frombuffer(r["offsets"], "<u8")
            try:
                with open(r["pack_path"], "rb") as f:
                    data = f.read()
                imgs = list(pool.map(decode, [data[int(off[k]):int(off[k + 1])] for k in range(r["n"])]))
                emb = embed_images(model, dev, mean, std, imgs)
            except Exception as e:  # noqa: BLE001
                db.log(con, "embed_error", f"{r['file_id']}: {type(e).__name__}: {e}"[:300])
                emb = np.zeros((0, 512), np.float16)
            con.execute("INSERT OR REPLACE INTO embeddings(file_id, model, dim, n, emb) VALUES(?,?,?,?,?)",
                        (r["file_id"], MODEL_NAME, 512, len(emb), emb.tobytes()))
            done_frames += len(emb)
        db.set_meta(con, "embed_rate", f"{done_frames / max(1e-6, time.time() - t0):.0f}")
    print(f"embedded {done_frames} frames in {time.time() - t0:.0f} s")


def bench(args):
    model, dev, mean, std = load_model()
    imgs = [np.random.randint(0, 255, (SIZE, SIZE, 3), dtype=np.uint8) for _ in range(BATCH * 4)]
    embed_images(model, dev, mean, std, imgs[:BATCH])
    t0 = time.time()
    e = embed_images(model, dev, mean, std, imgs)
    dt = time.time() - t0
    print(f"device {dev}; {len(imgs) / dt:.0f} images/s at {SIZE}x{SIZE}, batch {BATCH}; output {e.shape}, norm {np.linalg.norm(e[0].astype(np.float32)):.3f}")


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest="cmd", required=True)
    a = sub.add_parser("run")
    a.add_argument("--hours", type=float, default=6)
    a.set_defaults(fn=run)
    sub.add_parser("bench").set_defaults(fn=bench)
    args = ap.parse_args()
    args.fn(args)


if __name__ == "__main__":
    main()
