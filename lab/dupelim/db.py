"""SQLite store. The app reads this database directly, so the schema is the interface."""
import sqlite3
import time

from . import config

SCHEMA = """
CREATE TABLE IF NOT EXISTS files (
    id INTEGER PRIMARY KEY,
    path TEXT UNIQUE NOT NULL,
    root TEXT NOT NULL,
    rel_path TEXT NOT NULL,
    name TEXT NOT NULL,
    ext TEXT,
    size INTEGER NOT NULL,
    mtime REAL NOT NULL,
    priority INTEGER NOT NULL DEFAULT 0,
    duration REAL,
    container TEXT,
    vcodec TEXT,
    width INTEGER,
    height INTEGER,
    fps REAL,
    bitrate INTEGER,
    rotation INTEGER,
    acodec TEXT,
    audio_tracks INTEGER,
    channels INTEGER,
    sample_rate INTEGER,
    tags_json TEXT,
    status TEXT NOT NULL DEFAULT 'pending',
    error TEXT,
    attempts INTEGER NOT NULL DEFAULT 0,
    started_at REAL,
    finished_at REAL,
    extract_seconds REAL,
    sample_hash TEXT,
    sha256 TEXT,
    n_frames INTEGER,
    n_audio_items INTEGER
);
CREATE INDEX IF NOT EXISTS files_status ON files(status, priority DESC, size);
CREATE INDEX IF NOT EXISTS files_sha ON files(sha256);
CREATE INDEX IF NOT EXISTS files_size ON files(size);

-- uint32 little-endian arrays: the normal fingerprint and two speed variants
CREATE TABLE IF NOT EXISTS audio_fp (
    file_id INTEGER PRIMARY KEY,
    fp BLOB,
    fp_fast BLOB,
    fp_slow BLOB
);

-- one row per file: float32 timestamps, 32-byte PDQ hashes, uint8 quality, uint64 offsets (n+1) into the pack
CREATE TABLE IF NOT EXISTS frames (
    file_id INTEGER PRIMARY KEY,
    n INTEGER NOT NULL,
    width INTEGER,
    height INTEGER,
    pts BLOB,
    pdq BLOB,
    quality BLOB,
    offsets BLOB,
    pack_path TEXT
);

CREATE TABLE IF NOT EXISTS pairs (
    id INTEGER PRIMARY KEY,
    a INTEGER NOT NULL,
    b INTEGER NOT NULL,
    relation TEXT,
    confidence REAL,
    exact INTEGER NOT NULL DEFAULT 0,
    audio_matched REAL,
    audio_cov_a REAL,
    audio_cov_b REAL,
    audio_ber REAL,
    audio_offset REAL,
    audio_speed REAL,
    visual_checked INTEGER,
    visual_agree REAL,
    evidence_json TEXT,
    UNIQUE(a, b)
);
CREATE INDEX IF NOT EXISTS pairs_a ON pairs(a);
CREATE INDEX IF NOT EXISTS pairs_b ON pairs(b);

CREATE TABLE IF NOT EXISTS groups (
    id INTEGER PRIMARY KEY,
    kind TEXT NOT NULL,
    n_files INTEGER NOT NULL,
    total_size INTEGER NOT NULL,
    reclaimable INTEGER NOT NULL,
    keeper INTEGER,
    confidence REAL,
    signals TEXT,
    summary_json TEXT
);
CREATE TABLE IF NOT EXISTS group_members (
    group_id INTEGER NOT NULL,
    file_id INTEGER NOT NULL,
    role TEXT,
    rank INTEGER,
    quality_score REAL,
    note TEXT,
    PRIMARY KEY (group_id, file_id)
);
CREATE INDEX IF NOT EXISTS group_members_file ON group_members(file_id);

CREATE TABLE IF NOT EXISTS decisions (
    file_id INTEGER PRIMARY KEY,
    decision TEXT NOT NULL,
    decided_at REAL NOT NULL
);

-- written by the app when it moves a file into the quarantine folder, puts it back, or deletes it for good
CREATE TABLE IF NOT EXISTS removals (
    file_id INTEGER PRIMARY KEY,
    original_path TEXT NOT NULL,
    quarantine_path TEXT NOT NULL,
    size INTEGER NOT NULL,
    kept_file_id INTEGER,
    removed_at REAL NOT NULL,
    restored_at REAL,
    purged_at REAL
);

-- written by the app in the review queue: the user's verdict on an uncertain link (a < b)
CREATE TABLE IF NOT EXISTS verdicts (
    a INTEGER NOT NULL,
    b INTEGER NOT NULL,
    verdict TEXT NOT NULL,
    decided_at REAL NOT NULL,
    PRIMARY KEY (a, b)
);

CREATE TABLE IF NOT EXISTS meta (
    key TEXT PRIMARY KEY,
    value TEXT
);

CREATE TABLE IF NOT EXISTS run_log (
    ts REAL NOT NULL,
    event TEXT NOT NULL,
    detail TEXT
);
"""


def connect(path=None, readonly=False):
    config.DATA_DIR.mkdir(parents=True, exist_ok=True)
    p = str(path or config.DB_PATH)
    if readonly:
        con = sqlite3.connect(f"file:{p}?mode=ro", uri=True, timeout=60)
    else:
        con = sqlite3.connect(p, timeout=60, isolation_level=None)
        con.execute("PRAGMA journal_mode=WAL")
        con.execute("PRAGMA synchronous=NORMAL")
    con.execute("PRAGMA busy_timeout=60000")
    con.row_factory = sqlite3.Row
    return con


def init(con):
    con.executescript(SCHEMA)


def set_meta(con, key, value):
    con.execute("INSERT INTO meta(key, value) VALUES(?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", (key, str(value)))


def get_meta(con, key, default=None):
    r = con.execute("SELECT value FROM meta WHERE key=?", (key,)).fetchone()
    return r[0] if r else default


def log(con, event, detail=""):
    con.execute("INSERT INTO run_log(ts, event, detail) VALUES(?, ?, ?)", (time.time(), event, detail))


def matcher_inputs(con):
    """A short text that changes whenever something the matcher reads has changed: which files are analysed,
    sampled or gone, their picture fingerprints, the exact-moment checks, the user's verdicts and the removals.
    The matcher stores it as `match_inputs` when a pass has finished; the pipeline starts another pass only when
    the text is different by then, so that a pass is never repeated on the same inputs."""
    return "|".join(_inputs(con))


def matcher_inputs_heavy(con):
    """The part of `matcher_inputs` that the costly steps of a pass read: which files are analysed, sampled or
    gone, and their fingerprints. While it is unchanged, a pass can reuse what the last full pass found and only
    apply exact-moment checks, verdicts and removals again (a light pass, seconds instead of minutes)."""
    return "|".join(_inputs(con)[:5])


def _inputs(con):
    tables = {r[0] for r in con.execute("SELECT name FROM sqlite_master WHERE type='table'")}
    columns = {r[1] for r in con.execute("PRAGMA table_info(files)")}

    def one(sql, needs=None):
        if needs and needs not in tables:
            return "-"
        return ",".join(str(v) for v in con.execute(sql).fetchone())

    return [
        config.VERSION,
        one("SELECT COUNT(*), COALESCE(SUM(size), 0), COALESCE(MAX(finished_at), 0) FROM files WHERE status='done'"),
        one("SELECT COUNT(*), COALESCE(MAX(sampled_at), 0) FROM files WHERE sampled_at IS NOT NULL") if "sampled_at" in columns else "-",
        one("SELECT COUNT(*) FROM files WHERE status='missing'"),
        one("SELECT COUNT(*) FROM embeddings", "embeddings"),
        one("SELECT COUNT(*), COALESCE(MAX(checked_at), 0) FROM exact_checks", "exact_checks"),
        one("SELECT COUNT(*), COALESCE(MAX(decided_at), 0), COALESCE(SUM(verdict = 'same'), 0) FROM verdicts", "verdicts"),
        one("SELECT COUNT(*), COALESCE(SUM(file_id), 0), COALESCE(MAX(removed_at), 0) FROM removals WHERE restored_at IS NULL", "removals"),
    ]
