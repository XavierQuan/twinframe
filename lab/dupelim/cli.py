"""The engine's single entry point, as the app uses it: dupelim <command>.

  dupelim doctor                 is everything the engine needs in place?
  dupelim status                 what is the engine doing?
  dupelim start [options]        start the pipeline in the background
  dupelim stop                   ask it to stop after the files in progress
  dupelim match                  start one matcher run in the background
  dupelim run [options]          the pipeline itself, in the foreground

Every command prints one JSON object on standard output. See docs/ENGINE_CONTROL.md.
"""
import argparse
import json
import os
import shutil
import subprocess
import sys
import time

from . import config, db

VERSION = config.VERSION


def out(obj, code=0):
    print(json.dumps(obj, ensure_ascii=False))
    return code


def cmd_doctor(args):
    checks = []

    def check(name, fn):
        try:
            ok, detail = fn()
        except Exception as e:  # noqa: BLE001
            ok, detail = False, f"{type(e).__name__}: {e}"[:200]
        checks.append({"name": name, "ok": bool(ok), "detail": detail})

    def tool(path):
        def run():
            p = subprocess.run([path, "-version"], capture_output=True, text=True, timeout=20)
            return p.returncode == 0, (p.stdout.splitlines() or [p.stderr.strip()[:120] or "no output"])[0][:120]
        return run

    def chromaprint():
        from .chromaprint import Fingerprinter
        Fingerprinter(config.AUDIO_RATE).finish()
        return True, config.CHROMAPRINT_LIB

    def model():
        from .embed import MODEL_PATH
        size = MODEL_PATH.stat().st_size if MODEL_PATH.exists() else 0
        return size > 50e6, f"{MODEL_PATH} ({size / 1e6:.0f} MB)" if size else f"missing: {MODEL_PATH} (lab/install.sh downloads it)"

    def gpu():
        import torch
        ok = torch.backends.mps.is_available()
        return True, "Apple GPU" if ok else "no GPU found: embeddings will be slow"

    def data():
        config.DATA_DIR.mkdir(parents=True, exist_ok=True)
        free = shutil.disk_usage(config.DATA_DIR).free
        return os.access(config.DATA_DIR, os.W_OK) and free > config.MIN_FREE_BYTES, f"{config.DATA_DIR} ({free / 1e9:.0f} GB free)"

    def database():
        con = db.connect()
        db.init(con)
        n = con.execute("SELECT COUNT(*) FROM files").fetchone()[0]
        return True, f"{n} files known"

    def library():
        con = db.connect()
        db.init(con)
        root = db.get_meta(con, "root")
        if not root:
            return True, "no library folder chosen yet"
        return os.path.isdir(root), root if os.path.isdir(root) else f"not reachable: {root}"

    check("ffmpeg", tool(config.FFMPEG))
    check("ffprobe", tool(config.FFPROBE))
    check("Chromaprint", chromaprint)
    check("Embedding model", model)
    check("GPU", gpu)
    check("Data folder", data)
    check("Database", database)
    check("Library folder", library)
    return out({"ok": all(c["ok"] for c in checks), "version": VERSION, "checks": checks})


def _state(con):
    from .pipeline import STALE, running_engine
    keys = ("engine_state", "engine_pid", "engine_heartbeat", "engine_phase", "engine_phase_text", "engine_plan", "engine_max_size",
            "engine_workers", "engine_until", "engine_started_at", "engine_stopped_at", "engine_message", "scan_state", "root",
            "match_updated_at")
    st = {k: db.get_meta(con, k) for k in keys}
    live = running_engine(con)
    st["running"] = live is not None
    st["running_as"] = live[1] if live else None
    st["files"] = {r["status"]: r["n"] for r in con.execute("SELECT status, COUNT(*) AS n FROM files GROUP BY status")}
    try:                                     # the plan as steps, with progress and the time still needed
        st["progress"] = json.loads(db.get_meta(con, "engine_progress") or "null")
    except ValueError:
        st["progress"] = None
    st["version"] = VERSION
    return st


def cmd_status(args):
    con = db.connect()
    db.init(con)
    return out(_state(con))


def _detached(argv, log_name):
    config.LOG_DIR.mkdir(parents=True, exist_ok=True)
    env = dict(os.environ, PYTHONPATH=os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    with open(config.LOG_DIR / log_name, "a") as log:
        return subprocess.Popen([sys.executable, "-W", "ignore", "-m", *argv], env=env, stdin=subprocess.DEVNULL, stdout=log, stderr=log,
                                start_new_session=True)


def cmd_start(args):
    from .pipeline import running_engine
    con = db.connect()
    db.init(con)
    live = running_engine(con)
    if live:
        what = "the pipeline" if live[1] == "pipeline" else "a scan started outside the app"
        return out({"started": False, "reason": f"{what} is already running (process {live[0]})"}, 1)
    known = db.get_meta(con, "root")
    root = os.path.abspath(args.root) if args.root else known
    if not root:
        return out({"started": False, "reason": "no library folder has been chosen"}, 1)
    if known and os.path.abspath(known) != root:
        return out({"started": False, "reason": f"this database belongs to the library folder {known}"}, 1)
    if not os.path.isdir(root):
        return out({"started": False, "reason": f"the library folder is not reachable: {root}"}, 1)
    argv = ["dupelim.cli", "run", "--root", root, "--plan", args.plan, "--max-size-mb", str(args.max_size_mb), "--workers", str(args.workers)]
    if args.until:
        argv += ["--until", args.until]
    p = _detached(argv, "engine.out")
    for _ in range(50):                               # up to 5 s for the pipeline to report itself
        time.sleep(0.1)
        if p.poll() is not None:
            return out({"started": False, "reason": "the pipeline ended at once; see logs/engine.out"}, 1)
        if db.get_meta(con, "engine_pid") == str(p.pid) and db.get_meta(con, "engine_state") == "running":
            break
    return out({"started": True, "pid": p.pid})


def cmd_stop(args):
    from .pipeline import running_engine
    con = db.connect()
    db.init(con)
    live = running_engine(con)
    if not live:
        return out({"stopping": False, "reason": "nothing is running"}, 1)
    config.STOP_FILE.touch()
    if live[1] == "pipeline":
        db.set_meta(con, "engine_state", "stopping")
    return out({"stopping": True, "reason": "each step finishes the file it is working on"})


def cmd_match(args):
    from .pipeline import pid_alive
    lock = config.DATA_DIR / "match.lock"
    if lock.exists():
        try:
            if pid_alive(int(lock.read_text())):
                return out({"ran": False, "reason": "a matcher run is already in progress"}, 1)
        except ValueError:
            pass
    argv = ["dupelim.match", "run"] + (["--light-only"] if getattr(args, "light_only", False) else [])
    p = _detached(argv, "match.log")
    return out({"ran": True, "pid": p.pid, "reason": "started in the background; meta.match_updated_at changes when it has finished"})


def cmd_run(args):
    from .pipeline import Pipeline
    config.LOG_DIR.mkdir(parents=True, exist_ok=True)
    return Pipeline(args).run()


def main(argv=None):
    ap = argparse.ArgumentParser(prog="dupelim")
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("doctor").set_defaults(fn=cmd_doctor)
    sub.add_parser("status").set_defaults(fn=cmd_status)
    sub.add_parser("stop").set_defaults(fn=cmd_stop)
    a = sub.add_parser("match")
    a.add_argument("--light-only", action="store_true",
                   help="only apply removals, verdicts and exact-moment checks to the last full pass; do nothing if that is not possible")
    a.set_defaults(fn=cmd_match)
    for name, fn in (("start", cmd_start), ("run", cmd_run)):
        a = sub.add_parser(name)
        a.add_argument("--root")
        a.add_argument("--plan", choices=("quick", "complete"), default="quick")
        a.add_argument("--max-size-mb", type=float, default=1000)
        a.add_argument("--workers", type=int, default=3)
        a.add_argument("--until", help="HH:MM, the time of day to stop at")
        a.set_defaults(fn=fn)
    args = ap.parse_args(argv)
    if getattr(args, "until", None):
        try:
            hh, mm = (int(x) for x in args.until.split(":"))
            assert 0 <= hh < 24 and 0 <= mm < 60
        except Exception:  # noqa: BLE001
            return out({"started": False, "reason": "--until takes a time of day such as 07:30"}, 1)
    return args.fn(args) or 0


if __name__ == "__main__":
    sys.exit(main())
