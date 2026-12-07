"""The whole pipeline as one long-running process: list, read, sample, match, confirm.

  python -m dupelim.cli run [--root DIR] [--plan quick|complete] [--max-size-mb 1000] [--workers 3] [--until HH:MM]

Every step is one of the existing modules run as a child process, so a crash in one step cannot take the
others down. This process supervises them, keeps a heartbeat in the database for the app, and stops
cleanly when the STOP file appears or the stop time is reached.

It also tells the app where it is: the plan as a list of steps, each with its state, its progress and the
time it still needs (`engine_progress` in `meta`). A matching pass is run only when something it reads has
changed since the last finished pass (`db.matcher_inputs`). See docs/ENGINE_CONTROL.md.
"""
import json
import os
import re
import signal
import subprocess
import sys
import threading
import time

from . import config, db

HEARTBEAT = 10            # seconds between heartbeats (progress is refreshed twice as often)
STALE = 90                # a heartbeat older than this means the pipeline is gone
MATCH_EVERY = 600         # newly analysed files that trigger a matcher run during a long read
MATCH_MAX_WAIT = 3600     # ... or this many seconds, when at least one file is new
PRIORITY_LIMIT_MB = 6000  # likely duplicates up to this size are read early in the quick plan
MATCH_ROUNDS = 3          # match, check at exact moments, match again: at most this many rounds in one step
EXACT_SECONDS = 2.5       # one exact-moment check, until this machine has measured its own


class Stop(Exception):
    """The pipeline should end now; the message says why."""


def pid_alive(pid):
    try:
        os.kill(int(pid), 0)
        return True
    except (ValueError, TypeError, ProcessLookupError):
        return False
    except PermissionError:
        return True


def running_engine(con):
    """(pid, how) of a pipeline or scan that is running now, else None."""
    state = db.get_meta(con, "engine_state", "idle")
    beat = float(db.get_meta(con, "engine_heartbeat", 0) or 0)
    pid = db.get_meta(con, "engine_pid")
    if state != "idle" and time.time() - beat < STALE and pid_alive(pid):
        return int(pid), "pipeline"
    if db.get_meta(con, "scan_state") == "running" and pid_alive(db.get_meta(con, "scan_pid")):
        return int(db.get_meta(con, "scan_pid")), "scan"
    return None


def size_text(mb):
    return f"{mb / 1000:g} GB" if mb >= 1000 else f"{mb:g} MB"


def span(seconds):
    """A length of time in words: 40 s, 12 min, 2 h 5 min."""
    s = max(0, int(round(seconds)))
    if s < 90:
        return f"{s} s"
    m = int(round(s / 60))
    if m < 90:
        return f"{m} min"
    return f"{m // 60} h {m % 60} min" if m % 60 else f"{m // 60} h"


def amount(n_bytes):
    if n_bytes >= 1e12:
        return f"{n_bytes / 1e12:.2f} TB"
    if n_bytes >= 1e9:
        return f"{n_bytes / 1e9:.1f} GB"
    return f"{n_bytes / 1e6:.0f} MB"


def plural(n, word):
    return f"{n:,} {word}" if n == 1 else f"{n:,} {word}s"


class Step:
    """One step of the plan, as the app shows it."""

    FIELDS = ("key", "title", "state", "started_at", "ended_at", "note", "done", "total", "unit", "left")

    def __init__(self, key, title):
        self.key = key                    # also the value of engine_phase while the step runs
        self.title = title
        self.state = "pending"            # pending, running, done, skipped or stopped
        self.started_at = None
        self.ended_at = None
        self.note = ""                    # what is happening now, or what the step did
        self.done = None                  # progress in `unit`, out of `total`; None when the step has no such measure
        self.total = None
        self.unit = None                  # "files" or "bytes"
        self.left = None                  # seconds it still needs (pending: in all); None when not known
        self.measure = None               # callable(con): refreshes note, done, total and left while the step runs
        self.forecast = None              # callable(con): `left` while the step waits

    def headline(self):
        return f"{self.title}: {self.note}" if self.note else self.title

    def as_dict(self):
        d = {k: getattr(self, k) for k in self.FIELDS}
        if d["left"] is not None:
            d["left"] = round(max(0.0, d["left"]), 1)
        return d


class Pipeline:
    def __init__(self, args):
        self.args = args
        self.con = db.connect()
        db.init(self.con)
        self.py = [sys.executable, "-W", "ignore", "-m"]
        self.env = dict(os.environ, PYTHONPATH=os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
        self.deadline = self._deadline(args.until)
        self.children = []
        self.side = None                 # the matcher or exact-check job running beside a long read
        self.side_kind = None
        self.side_inputs = None          # what the pass running beside the read is based on
        self.side_queue = []
        self.embedder = None
        self.last_match_done = self._count("status='done'")
        self.last_match_at = time.time()
        self.steps = []
        self.lock = threading.Lock()     # the heartbeat thread measures the steps while this thread moves through them
        self.started_at = time.time()
        self.ended_at = None
        self.message = None
        self.rates = self._load_rates()  # how fast the steps went in earlier runs, for the estimates
        self.alive = True
        self.log = open(config.LOG_DIR / "engine.log", "a", buffering=1)

    # ---- small helpers -------------------------------------------------------------------------------------

    @staticmethod
    def _deadline(until):
        if not until:
            return None
        hh, mm = (int(x) for x in until.split(":"))
        now = time.localtime()
        t = time.mktime((now.tm_year, now.tm_mon, now.tm_mday, hh, mm, 0, 0, 0, -1))
        return t if t > time.time() + 30 else t + 86400

    def note(self, text):
        line = f"{time.strftime('%Y-%m-%d %H:%M:%S')} {text}"
        self.log.write(line + "\n")
        print(line, file=sys.stderr, flush=True)

    def _count(self, where, con=None):
        return (con or self.con).execute(f"SELECT COUNT(*) FROM files WHERE {where}").fetchone()[0]

    def _sum(self, where, con=None):
        """(files, bytes) of the files that match."""
        r = (con or self.con).execute(f"SELECT COUNT(*), COALESCE(SUM(size), 0) FROM files WHERE {where}").fetchone()
        return r[0], r[1]

    def _has(self, table, con=None):
        return (con or self.con).execute("SELECT 1 FROM sqlite_master WHERE type='table' AND name=?", (table,)).fetchone() is not None

    def _col(self, name, con=None):
        return any(r[1] == name for r in (con or self.con).execute("PRAGMA table_info(files)"))

    def hours_left(self):
        return max(0.01, (self.deadline - time.time()) / 3600) if self.deadline else 100000

    def check(self):
        """Raise when the pipeline has been asked to stop or its time is up."""
        if config.STOP_FILE.exists():
            raise Stop("stopped on request")
        if self.deadline and time.time() >= self.deadline:
            raise Stop("reached the stop time")

    def spawn(self, module, *args, log=None):
        out = open(config.LOG_DIR / (log or module.split(".")[-1] + ".out"), "a")
        p = subprocess.Popen(self.py + [module, *args], env=self.env, stdin=subprocess.DEVNULL, stdout=out, stderr=subprocess.STDOUT)
        out.close()
        self.children.append(p)
        return p

    def wait(self, proc, tick=None):
        """Wait for a child while keeping the side jobs going. Returns its exit status."""
        while proc.poll() is None:
            time.sleep(2)
            if tick:
                tick()
        self.children = [c for c in self.children if c.poll() is None]
        return proc.returncode

    def run_step(self, module, *args, log=None, tick=None):
        return self.wait(self.spawn(module, *args, log=log), tick)

    # ---- the plan, as the app sees it ------------------------------------------------------------------------

    def _load_rates(self):
        try:
            rates = json.loads(db.get_meta(self.con, "engine_rates") or "{}")
        except ValueError:
            rates = {}
        return rates if isinstance(rates, dict) else {}

    def learn(self, key, value, smooth=True):
        """Remember how fast a step went, for the estimates of the next run."""
        if isinstance(value, (int, float)):
            if value <= 0:
                return
            old = self.rates.get(key)
            value = round(0.5 * old + 0.5 * value, 4) if smooth and isinstance(old, (int, float)) else round(value, 4)
        self.rates[key] = value
        db.set_meta(self.con, "engine_rates", json.dumps(self.rates))

    def add(self, key, title, at=None):
        st = Step(key, title)
        with self.lock:
            self.steps.insert(len(self.steps) if at is None else at, st)
        return st

    def before_waiting(self):
        """Where a step that turns out to be needed goes: before the steps that have not begun."""
        i = len(self.steps)
        while i > 0 and self.steps[i - 1].state == "pending":
            i -= 1
        return i

    def begin(self, st, measure=None):
        with self.lock:
            st.state, st.started_at, st.measure, st.left = "running", time.time(), measure, None
        db.set_meta(self.con, "engine_phase", st.key)
        self.note(f"phase {st.key}: {st.title}")
        self.refresh(self.con)
        db.set_meta(self.con, "engine_phase_text", st.headline())

    def end(self, st, note=None, state="done"):
        with self.lock:
            st.state, st.ended_at, st.left, st.measure = state, time.time(), None, None
            if st.total is not None and state == "done":
                st.done = st.total
            if note is not None:
                st.note = note
        self.note(f"step {state} ({st.key}): {st.note}")
        self.publish(self.con)

    def skip(self, st, note):
        with self.lock:
            st.state, st.note, st.left, st.measure = "skipped", note, None, None
        self.note(f"step skipped ({st.key}): {note}")
        self.publish(self.con)

    def refresh(self, con):
        """Measure the running step, estimate the waiting ones, and publish. The heartbeat calls this."""
        with self.lock:
            for st in self.steps:
                try:
                    if st.state == "running" and st.measure:
                        st.measure(con)
                    elif st.state == "pending" and st.forecast:
                        st.left = st.forecast(con)
                except Exception:  # noqa: BLE001  (an estimate must never end the scan)
                    st.left = None
        self.publish(con)

    def publish(self, con):
        with self.lock:
            steps = [s.as_dict() for s in self.steps]
        waiting = [s for s in steps if s["state"] in ("running", "pending")]
        doc = {"plan": self.args.plan, "started_at": self.started_at, "updated_at": time.time(), "ended_at": self.ended_at,
               "message": self.message,
               # the time the known steps still need, and whether a step is still without an estimate
               "left": round(sum(s["left"] for s in waiting if s["left"] is not None), 1),
               "open": any(s["left"] is None for s in waiting),
               "steps": steps}
        db.set_meta(con, "engine_progress", json.dumps(doc, ensure_ascii=False))

    def current(self):
        with self.lock:
            return next((s for s in self.steps if s.state == "running"), None)

    # ---- estimates -------------------------------------------------------------------------------------------

    def need_match(self, con=None):
        """True when something the matcher reads has changed since the last finished pass."""
        con = con or self.con
        return db.matcher_inputs(con) != (db.get_meta(con, "match_inputs") or "")

    def expected_passes(self, con=None):
        """Passes a matching step will probably need: two when files were analysed since the last pass (the new
        links usually bring exact-moment checks, and those a second pass), one for any other change."""
        con = con or self.con
        now, last = db.matcher_inputs(con), db.get_meta(con, "match_inputs") or ""
        if now == last:
            return 0
        a, b = now.split("|"), last.split("|")
        return 2 if len(b) < 3 or a[1:3] != b[1:3] else 1

    def pass_seconds(self, con=None):
        """How long one matching pass takes: the last one, scaled to the number of files analysed by now."""
        con = con or self.con
        last = self.rates.get("pass")
        if isinstance(last, list) and len(last) == 2:
            seconds, files = last
        elif db.get_meta(con, "match_seconds"):
            seconds, files = db.get_meta(con, "match_seconds"), db.get_meta(con, "match_files") or 0
        else:                                           # a database from before the engine recorded it
            r = con.execute("SELECT detail FROM run_log WHERE event='match' ORDER BY ts DESC LIMIT 1").fetchone()
            m = re.match(r"(\d+) files, .* in (\d+) s", r[0] or "") if r else None
            if not m:
                return None
            files, seconds = m.group(1), m.group(2)
        try:
            seconds, files = float(seconds), float(files)
        except (TypeError, ValueError):
            return None
        done = self._count("status='done'", con)
        return max(5.0, seconds * max(1.0, done / files if files > 0 else 1.0))

    def match_forecast(self, con, new_files):
        d = self.pass_seconds(con)
        if d is None:
            return None
        if new_files:
            return 2 * d + 30
        return d + 30 if self.need_match(con) else 15.0

    def read_forecast(self, con, key, where):
        from .scan import ACTIVE
        _, size = self._sum(f"status='pending' AND attempts < 2 AND {ACTIVE} AND ({where})", con)
        if not size:
            return 0.0
        bps = self.rates.get(f"read_bps:{key}") or self.rates.get("read_bps")
        return size / bps if bps else None

    def sample_forecast(self, con, min_mb):
        from .scan import ACTIVE
        cond = f"status='pending' AND size >= {min_mb * 1e6} AND {ACTIVE}" + (" AND sampled_at IS NULL" if self._col("sampled_at", con) else "")
        n = self._count(cond, con)
        if not n:
            return 0.0
        spf = self.rates.get("sample_spf")
        return n * spf if spf else None

    # ---- helpers that run beside a long read ---------------------------------------------------------------

    def _without_embedding(self, con=None):
        if not self._has("embeddings", con):
            return 0
        return (con or self.con).execute("SELECT COUNT(*) FROM frames fr LEFT JOIN embeddings e ON e.file_id = fr.file_id "
                                         "WHERE fr.n > 0 AND e.file_id IS NULL").fetchone()[0]

    def keep_embedding(self):
        if self.embedder is not None and self.embedder.poll() is None:
            return
        left = self._without_embedding() if self._has("embeddings") else 1
        if left and not config.STOP_FILE.exists():
            self.embedder = self.spawn("dupelim.embed", "run", "--hours", "1")

    def side_jobs(self):
        """Beside a long read, so that results appear while it runs: a matching pass now and then, followed by the
        exact-moment checks it asks for. The next pass takes those in."""
        if self.side is not None and self.side.poll() is None:
            return
        self.side = None
        if self.side_queue:
            module, args = self.side_queue.pop(0)
            self.side, self.side_kind = self.spawn(module, *args), module.split(".")[-1]
            return
        done = self._count("status='done'")
        new = done - self.last_match_done
        if new >= MATCH_EVERY or (new > 0 and time.time() - self.last_match_at > MATCH_MAX_WAIT):
            self.last_match_done, self.last_match_at = done, time.time()
            self.side_queue = [("dupelim.exact", ("run", "--once", "--threads", "2"))]
            self.side_inputs = db.matcher_inputs(self.con)
            self.side, self.side_kind = self.spawn("dupelim.match", "run"), "match"

    def tick_read(self):
        self.keep_embedding()
        self.side_jobs()

    def wait_for_other_matcher(self):
        """A matcher started by hand holds the lock: wait for it instead of starting a second one."""
        lock = config.DATA_DIR / "match.lock"
        while True:
            try:
                pid = int(lock.read_text())
            except (OSError, ValueError):
                return
            if not pid_alive(pid):
                return
            self.check()
            time.sleep(2)

    def _exact_state(self, con):
        try:
            state = json.loads(db.get_meta(con, "exact_state") or "{}")
            return int(state.get("total", 0)), int(state.get("done", 0))
        except (ValueError, TypeError, AttributeError):
            return 0, 0

    # ---- matching ------------------------------------------------------------------------------------------

    def settle(self, st):
        """Match what has changed since the last pass, check undecided links at exact moments, and match again when
        that added something. Returns the number of passes it ran."""
        m = {"stage": "wait", "since": time.time(), "passes": 0, "expected": 0, "n": 0}

        def stage(name):
            m.update(stage=name, since=time.time())
            self.refresh(self.con)

        def measure(con):
            d = self.pass_seconds(con)
            elapsed = time.time() - m["since"]
            later = max(0, m["expected"] - m["passes"])          # passes still to come, the running one included
            if m["stage"] == "pass":
                k = m["passes"] + 1
                st.note = f"Pass {k} of {max(k, m['expected'])}, " + (f"{span(elapsed)} of about {span(d)}" if d else f"{span(elapsed)} so far")
                now = max(15.0, d - elapsed) if d else None
                rest = (later - 1) * (d or 0) + (30.0 if k == 1 else 10.0)
            elif m["stage"] == "exact":
                total, done = self._exact_state(con)
                st.note = (f"Checking undecided pairs at exact moments: {done:,} of {total:,}" if total
                           else "Looking for pairs to check at exact moments")
                now = max(5.0, (total - done) * self.rates.get("exact_spp", EXACT_SECONDS)) if total else 10.0
                rest = later * (d or 0)
            elif m["stage"] == "embed":
                st.note = f"Waiting for the picture fingerprints of {plural(m['n'], 'file')}"
                now, rest = 20.0, later * (d or 0) + 30.0
            else:
                st.note = "Waiting for the pass that is already running"
                now, rest = (max(15.0, d - elapsed) if d else None), later * (d or 0) + 30.0
            st.left = None if now is None or (d is None and later > 0) else now + rest

        with self.lock:
            st.measure = measure
        # A pass that began beside the read is worth waiting for only when nothing has changed since it began.
        if self.side is not None and self.side.poll() is None:
            if self.side_kind == "match" and self.side_inputs != db.matcher_inputs(self.con):
                self.note("ending the pass that ran beside the read: files were analysed after it began")
                self.side.terminate()
            while self.side.poll() is None:
                time.sleep(1)
        self.side, self.side_queue = None, []
        self.children = [c for c in self.children if c.poll() is None]
        self.wait_for_other_matcher()
        t0 = time.time()
        while time.time() - t0 < 1800 and not config.STOP_FILE.exists():      # the embedder catches up
            self.keep_embedding()
            m["n"] = self._without_embedding()
            if (self.embedder is None or self.embedder.poll() is not None) and not m["n"]:
                break
            if m["stage"] != "embed":
                stage("embed")
            time.sleep(3)
        m["expected"] = self.expected_passes()
        for _ in range(MATCH_ROUNDS):
            self.check()
            if self.need_match():
                self.match_pass(stage, m)
            self.check()
            stage("exact")
            t1 = time.time()
            self.run_step("dupelim.exact", "run", "--once", "--threads", "2")
            _, checked = self._exact_state(self.con)
            if checked >= 5:
                self.learn("exact_spp", max(0.2, time.time() - t1 - 8) / checked)      # about 8 s to load the model
            if not self.need_match():
                break
            m["expected"] = max(m["expected"], m["passes"] + 1)
        else:
            if self.need_match():
                self.match_pass(stage, m)
        m["expected"] = m["passes"]
        self.last_match_done, self.last_match_at = self._count("status='done'"), time.time()
        return m["passes"]

    def match_pass(self, stage, m):
        """One matching pass. Raises when the matcher fails twice: the results would be out of date."""
        for _ in range(2):
            self.wait_for_other_matcher()
            if not self.need_match():                 # a matcher started by hand has done the work meanwhile
                return
            stage("pass")
            t, before = time.time(), db.get_meta(self.con, "match_updated_at")
            rc = self.run_step("dupelim.match", "run")
            if rc == 0 and db.get_meta(self.con, "match_updated_at") != before:
                m["passes"] += 1
                self.learn("pass", [round(time.time() - t, 1), self._count("status='done'")])
                return
            self.note(f"the matcher ended with status {rc} and stored no result")
            self.check()
        raise RuntimeError("the matcher failed twice; see logs/match.out")

    def match_step(self, st):
        self.begin(st)
        passes = self.settle(st)
        groups = self.con.execute("SELECT COUNT(*) FROM groups").fetchone()[0] if self._has("groups") else 0
        self.end(st, f"{passes} {'pass' if passes == 1 else 'passes'}, {plural(groups, 'group')} in all" if passes
                 else "Nothing had changed since the last pass")
        return passes

    # ---- the steps -----------------------------------------------------------------------------------------

    def read(self, st, where, scan_args, workers):
        """Run the reading step until nothing matching `where` is left, restarting it if it dies. Returns the
        number of files it had to read."""
        from .scan import ACTIVE
        cond = f"status='pending' AND attempts < 2 AND {ACTIVE} AND ({where})"
        busy = f"status='running' AND {ACTIVE}"
        total_files, total_bytes = self._sum(cond)
        if not total_files:
            self.skip(st, "Nothing to read")
            return 0
        start_done = self._count("status='done'")
        usual = self.rates.get(f"read_bps:{st.key}") or self.rates.get("read_bps")

        def measure(con):
            left_files, left_bytes = self._sum(cond, con)
            busy_files, busy_bytes = self._sum(busy, con)
            read_files = max(0, total_files - left_files - busy_files)
            read_bytes = max(0, total_bytes - left_bytes - busy_bytes)
            st.unit, st.total = "bytes", total_bytes
            st.done = min(total_bytes, read_bytes + busy_bytes // 2)        # a file in progress counts as half read
            st.note = f"{read_files:,} of {plural(total_files, 'file')}, {amount(read_bytes)} of {amount(total_bytes)}"
            elapsed = time.time() - st.started_at
            measured = (read_bytes + 0.5 * busy_bytes) / elapsed if elapsed >= 60 and read_files >= 1 else None
            if measured and usual:
                w = min(1.0, read_files / 8)                                # trust this run's rate once a few files are in
                bps = w * measured + (1 - w) * usual
            else:
                bps = measured or usual
            st.left = (left_bytes + 0.5 * busy_bytes) / bps if bps else None

        self.begin(st, measure)
        t = time.time()
        for attempt in range(6):
            self.check()
            if not self._count(cond):
                break
            rc = self.run_step("dupelim.scan", "run", "--workers", str(workers), "--hours", f"{self.hours_left():.3f}", *scan_args,
                               log="scan.out", tick=self.tick_read)
            self.note(f"reading step ended with status {rc}; {self._count(cond)} files left")
        self.check()
        analysed = self._count("status='done'") - start_done
        _, left_bytes = self._sum(cond)
        if time.time() - t >= 120 and analysed >= 3:
            self.learn(f"read_bps:{st.key}", (total_bytes - left_bytes) / (time.time() - t))
        self.note(f"{st.key}: {analysed} files analysed")
        not_read = total_files - analysed
        self.end(st, f"{plural(analysed, 'file')} read, {amount(total_bytes - left_bytes)}" + (f"; {plural(not_read, 'file')} could not be read" if not_read > 0 else ""))
        return total_files

    def sample(self, st, min_mb):
        from .scan import ACTIVE
        base = f"status='pending' AND size >= {min_mb * 1e6} AND {ACTIVE}"

        def cond(con=None):
            return base + (" AND sampled_at IS NULL" if self._col("sampled_at", con) else "")

        total = self._count(cond())
        if not total:
            self.skip(st, "No large file is waiting to be sampled")
            return
        usual = self.rates.get("sample_spf")

        def measure(con):
            left = self._count(cond(con), con)
            done = max(0, total - left)
            st.unit, st.total, st.done = "files", total, done
            st.note = f"{done:,} of {plural(total, 'file')}"
            elapsed = time.time() - st.started_at
            measured = elapsed / done if done >= 10 and elapsed >= 15 else None
            if measured and usual:
                w = min(1.0, done / 60)
                spf = w * measured + (1 - w) * usual
            else:
                spf = measured or usual
            st.left = left * spf if spf else None

        self.begin(st, measure)
        t = time.time()
        self.run_step("dupelim.sample", "run", "--min-size-mb", str(min_mb), "--threads", "3", "--hours", f"{self.hours_left():.3f}",
                      tick=self.keep_embedding)
        self.check()
        done = total - self._count(cond())
        if done >= 10:
            self.learn("sample_spf", (time.time() - t) / done)
        self.end(st, f"{plural(done, 'file')} sampled")

    def confirm(self, s_match, s_read, s_again):
        """Match, then read in full the files that matched on samples only or share a name; repeat while new ones turn up."""
        from .scan import ACTIVE
        self.match_step(s_match)
        queued = f"status='pending' AND attempts < 2 AND priority >= 200 AND {ACTIVE}"
        for round_ in range(4):
            self.check()
            self.run_step("dupelim.scan", "queue-matched")
            if not self._count(queued):
                if round_ == 0:
                    self.skip(s_read, "No large file needs a full read")
                    self.skip(s_again, "Not needed")
                return
            if round_ > 0:
                at = self.before_waiting()
                s_read = self.add("confirm", "Read in full the large files that matched since", at)
                s_again = self.add("match", "Match again", at + 1)
            self.read(s_read, "priority >= 200", ["--max-size-mb", "0", "--max-priority-size-mb", "100000000", "--min-priority", "200"],
                      min(2, self.args.workers))
            self.match_step(s_again)

    def run(self):
        con, args = self.con, self.args
        other = running_engine(con)
        if other and other[0] != os.getpid():
            raise SystemExit(f"already running: {other[1]} with process id {other[0]}")
        root = args.root or db.get_meta(con, "root")
        if not root:
            raise SystemExit("no library folder: pass --root the first time")
        root = os.path.abspath(root)
        known = db.get_meta(con, "root")
        if known and os.path.abspath(known) != root:
            raise SystemExit(f"this database belongs to the library folder {known}")
        if config.STOP_FILE.exists():
            config.STOP_FILE.unlink()
        for k, v in (("engine_state", "running"), ("engine_pid", os.getpid()), ("engine_heartbeat", time.time()), ("engine_plan", args.plan),
                     ("engine_max_size", args.max_size_mb * 1e6), ("engine_workers", args.workers), ("engine_until", self.deadline or ""),
                     ("engine_started_at", self.started_at), ("engine_stopped_at", ""), ("engine_message", ""), ("engine_phase", "inventory"),
                     ("engine_phase_text", "Starting")):
            db.set_meta(con, k, v)
        db.log(con, "engine_start", f"plan={args.plan} max_size_mb={args.max_size_mb:g} workers={args.workers}")
        signal.signal(signal.SIGTERM, lambda *_: config.STOP_FILE.touch())
        awake = subprocess.Popen(["/usr/bin/caffeinate", "-ims", "-w", str(os.getpid())], stdin=subprocess.DEVNULL,
                                 stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        message = "finished"
        try:
            from .scan import ACTIVE, inventory
            limit = args.max_size_mb
            small = f"size <= {limit * 1e6} OR (priority >= 90 AND size <= {PRIORITY_LIMIT_MB * 1e6})"
            s_list = self.add("inventory", "List the library folder")
            s_scan = self.add("scan", f"Read files up to {size_text(limit)} in full")
            s_sample = self.add("sample", f"Sample files larger than {size_text(limit)} at three points")
            s_match = self.add("match", "Match what has been analysed")
            s_read = self.add("confirm", "Read in full the large files that matched on samples or by name")
            s_again = self.add("match", "Match again")
            listing = lambda: s_list.state in ("pending", "running")                      # noqa: E731
            s_scan.forecast = lambda c: None if listing() else self.read_forecast(c, "scan", small)
            s_sample.forecast = lambda c: None if listing() else self.sample_forecast(c, limit)
            s_match.forecast = lambda c: self.match_forecast(c, s_scan.state != "skipped" or s_sample.state != "skipped")
            s_again.forecast = lambda c: None if s_read.state == "pending" else self.match_forecast(c, True)
            if args.plan == "complete":
                s_all = self.add("scan_all", "Read every remaining file in full")
                s_last = self.add("match", "Match everything")
                s_all.forecast = lambda c: None if listing() else self.read_forecast(c, "scan_all", "1")
                s_last.forecast = lambda c: self.match_forecast(c, True)
            threading.Thread(target=self._heartbeat, daemon=True).start()

            listed = [0]
            before = self._count(f"status != 'missing' AND {ACTIVE}")

            def measure(c):
                n, elapsed = listed[0], time.time() - s_list.started_at
                s_list.unit, s_list.done, s_list.total = "files", n, (max(before, n) if before else None)
                s_list.note = f"{plural(n, 'file')} so far"
                if before and n >= 50 and elapsed >= 5:
                    s_list.left = elapsed * max(0, before - n) / n
                else:
                    usual = self.rates.get("inventory_seconds")
                    s_list.left = max(0.0, usual - elapsed) if usual else None

            self.begin(s_list, measure)
            t = time.time()
            summary = inventory(con, root, on_progress=lambda n: listed.__setitem__(0, n))
            self.note("inventory: " + summary)
            self.learn("inventory_seconds", time.time() - t)
            with self.lock:
                s_list.total = None                      # the summary says it; no "n of m" for a finished listing
            self.end(s_list, summary[:1].upper() + summary[1:])
            # One more try for files that failed: a time-out goes through the reader again, which now falls back to
            # reading the file as a stream; anything else is read the earlier, direct way.
            con.execute("UPDATE files SET status='pending', attempts=0 WHERE status='failed' AND error LIKE 'ffprobe: timeout' ")
            con.execute("UPDATE files SET status='pending' WHERE status='failed' AND attempts < 2")
            self.check()
            self.read(s_scan, small, ["--max-size-mb", str(limit), "--max-priority-size-mb", str(max(limit, PRIORITY_LIMIT_MB))], args.workers)
            self.sample(s_sample, limit)
            self.confirm(s_match, s_read, s_again)
            if args.plan == "complete":
                self.read(s_all, "1", ["--max-size-mb", "100000000", "--max-priority-size-mb", "100000000"], args.workers)
                self.match_step(s_last)
            self.check()
            if self.need_match():                         # a verdict or a removal made while the last pass ran
                self.match_step(self.add("finish", "Match once more: something changed during the scan"))
        except Stop as s:
            message = str(s)
        except KeyboardInterrupt:
            message = "stopped on request"
        except Exception as e:  # noqa: BLE001
            message = f"error: {type(e).__name__}: {e}"[:300]
        finally:
            db.set_meta(con, "engine_state", "stopping")
            db.set_meta(con, "engine_phase_text", "Stopping: finishing the files in progress")
            if message != "finished":
                config.STOP_FILE.touch()                 # tells every child to finish the file it is on
            for c in self.children:
                try:
                    c.wait(timeout=1800)
                except subprocess.TimeoutExpired:
                    c.kill()
            if config.STOP_FILE.exists():
                config.STOP_FILE.unlink()
            self.alive = False
            self.ended_at, self.message = time.time(), message
            with self.lock:
                for st in self.steps:
                    if st.state == "running":
                        st.state, st.ended_at, st.left, st.measure = "stopped", self.ended_at, None, None
                    elif st.state == "pending":
                        st.left = None
            self.publish(con)
            for k, v in (("engine_state", "idle"), ("engine_stopped_at", self.ended_at), ("engine_message", message),
                         ("engine_phase_text", ""), ("scan_state", "stopped")):
                db.set_meta(con, k, v)
            db.log(con, "engine_stop", message)
            self.note("pipeline ended: " + message)
            awake.terminate()
        return 0 if message == "finished" or message.startswith(("stopped", "reached")) else 1

    def _heartbeat(self):
        con = db.connect()
        while self.alive:
            try:
                db.set_meta(con, "engine_heartbeat", time.time())
                state = db.get_meta(con, "engine_state")
                if config.STOP_FILE.exists() and state == "running":
                    db.set_meta(con, "engine_state", "stopping")
                    db.set_meta(con, "engine_phase_text", "Stopping: finishing the files in progress")
                if self.alive:
                    self.refresh(con)
                    st = self.current()
                    if st and state == "running" and not config.STOP_FILE.exists():
                        db.set_meta(con, "engine_phase_text", st.headline())
            except Exception:  # noqa: BLE001  (a busy database must not end the heartbeat)
                pass
            time.sleep(HEARTBEAT / 2)
