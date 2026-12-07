"""Shared by the end-to-end checks: runs the app's headless operations on a LOCAL test library and
looks at the disk and the database independently of the app (Python's own sqlite3 and os.lstat).

Where things are:
  TWINFRAME_TEST_DIR   the test folder, made by make_testlib.sh (default: $TMPDIR/twinframe-tests)
  TWINFRAME_APP        the app's executable (default: the Debug build in App/build, made by build.sh)

Nothing here may touch /Volumes or the live data folder; `guard()` refuses to run otherwise.
"""
import hashlib
import json
import os
import sqlite3
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
SCRATCH = os.path.abspath(os.environ.get("TWINFRAME_TEST_DIR") or os.path.join(tempfile.gettempdir(), "twinframe-tests"))
BIN = os.environ.get("TWINFRAME_APP") or REPO + "/App/build/Build/Products/Debug/Twinframe.app/Contents/MacOS/Twinframe"
ENGINE = REPO + "/lab/bin/dupelim"
LIB = SCRATCH + "/library"
DATA = SCRATCH + "/data"
DB = DATA + "/library.sqlite"
QUARANTINE = LIB + "/.twinframe-quarantine"
LIVES = [os.path.expanduser("~/Library/Application Support/" + n) for n in ("Twinframe", "DupEliminator")]

passed = 0
failed = 0


def is_temporary(path):
    real = os.path.realpath(path)
    roots = {os.path.realpath(tempfile.gettempdir()), "/private/tmp", "/private/var/folders", "/tmp"}
    return any(real == r or real.startswith(r.rstrip("/") + "/") for r in roots)


def guard():
    assert is_temporary(LIB) and "/Volumes/" not in os.path.realpath(LIB), f"the test library must be in a temporary folder: {LIB}"
    assert all(os.path.realpath(DATA) != os.path.realpath(live) for live in LIVES), "refusing to work on the live data folder"
    assert os.path.isfile(DB) and os.path.isdir(LIB), "the test library is missing: run tests/make_testlib.sh"
    assert os.path.isfile(BIN), f"the app is not built: run tests/build.sh ({BIN})"
    root = rows("SELECT value FROM meta WHERE key = 'root'")[0][0]
    assert root == LIB, f"the test database belongs to {root}"


def check(name, condition, detail=""):
    global passed, failed
    if condition:
        passed += 1
        print(f"ok    {name}")
    else:
        failed += 1
        print(f"FAIL  {name}  {detail}")


def finish(title):
    print(f"{title}: {passed} checks passed, {failed} failed")
    sys.exit(0 if failed == 0 else 1)


def app_env():
    env = dict(os.environ)
    env.pop("DUPELIM_DATA", None)          # the app has to set it itself
    return env


def app(*args, code=0, snapshot=None, engine=True):
    """One headless operation of the app on the test database. Returns the JSON it printed."""
    command = [BIN, "--db", DB, "--run", *[str(a) for a in args]]
    if engine:
        command += ["--engine", ENGINE]
    if snapshot:
        command += ["--snapshot", snapshot, "--blur-thumbnails"]
    p = subprocess.run(command, capture_output=True, text=True, env=app_env(), timeout=900)
    try:
        result = json.loads(p.stdout)
    except json.JSONDecodeError:
        raise SystemExit(f"{' '.join(str(a) for a in args)} printed no JSON (status {p.returncode}):\n{p.stdout}\n{p.stderr}")
    if code is not None and p.returncode != code:
        raise SystemExit(f"{' '.join(str(a) for a in args)} ended with status {p.returncode}, expected {code}:\n{json.dumps(result, indent=1)}")
    return result


def snapshot(directory, only, extra=()):
    """Renders screens of the test database with blurred thumbnails."""
    command = [BIN, "--db", DB, "--engine", ENGINE, "--snapshot", directory, "--blur-thumbnails", "--only", only, *extra]
    p = subprocess.run(command, capture_output=True, text=True, env=app_env(), timeout=600)
    problems = [line for line in p.stdout.splitlines() if line.startswith(("warning", "error"))]
    check(f"snapshot {only}: rendered without layout warnings", p.returncode == 0 and not problems, f"status {p.returncode} {problems}")


def rows(sql, params=()):
    """Read with a connection of our own, read-only."""
    con = sqlite3.connect(f"file:{DB}?mode=ro", uri=True, timeout=30)
    try:
        return con.execute(sql, params).fetchall()
    finally:
        con.close()


def one(sql, params=()):
    r = rows(sql, params)
    return r[0][0] if r else None


def setup_write(sql, params=()):
    """A change to the TEST database made by this script to set a scene (never by the app's code)."""
    assert os.path.realpath(DB).startswith(os.path.realpath(SCRATCH))
    con = sqlite3.connect(DB, timeout=30)
    try:
        con.execute(sql, params)
        con.commit()
    finally:
        con.close()


def fid(rel):
    value = one("SELECT id FROM files WHERE rel_path = ?", (rel,))
    assert value is not None, f"no file {rel} in the test database"
    return value


def rel(file_id):
    return one("SELECT rel_path FROM files WHERE id = ?", (file_id,))


def stat(path):
    """(inode, size) of a regular file, None when nothing is there."""
    try:
        st = os.lstat(path)
    except FileNotFoundError:
        return None
    return (st.st_ino, st.st_size)


def digest(path):
    h = hashlib.blake2b(digest_size=16)
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
    return h.hexdigest()


def library_files():
    """Every regular file below the library folder, quarantine included: {relative path: (inode, size)}."""
    found = {}
    for folder, _, names in os.walk(LIB):
        for name in names:
            if name == ".DS_Store":
                continue
            path = os.path.join(folder, name)
            found[os.path.relpath(path, LIB)] = stat(path)
    return found


def engine(*args, timeout=900):
    """The engine from the repository on the test data folder, without the app."""
    env = dict(os.environ, DUPELIM_DATA=DATA)
    p = subprocess.run([ENGINE, *map(str, args)], capture_output=True, text=True, env=env, timeout=timeout)
    return p.returncode, p.stdout, p.stderr
