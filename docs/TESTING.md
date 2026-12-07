# Testing

Everything here runs on a small test library that is made of rendered videos, in a temporary folder. Nothing reads or writes your own library or the app's live data folder: every script refuses to run otherwise.

## All of it

```bash
tests/run_all.sh
```

About fifteen minutes on an M2 Pro. It builds the app (set `XCODEBUILD` if needed, see [BUILDING.md](BUILDING.md)), then runs, in order:

| Step | What it checks |
|---|---|
| App self-test (`Twinframe --selftest`) | The app's logic against hand-computed cases: removal planning, quarantine paths, the ledger, file operations on a throwaway disk image, the review queue, the player's time mapping, and more |
| `tests/engine_units.py` | The inventory on throwaway folders: files moved, renamed, copied with a new date, deleted, or put in place again; twins of equal size and date; a whole folder moved |
| `tests/e2e_review.py` | The review queue and verdicts through the app, with the real matcher |
| `tests/e2e_engine.py` | The app driving the engine: doctor, start, running, stop, resume, the plan as steps |
| `tests/engine_passes.py` | No matching pass on unchanged inputs, one after a verdict, the plan published consistently |
| `tests/engine_light.py` | A light matcher pass gives the same pairs and groups as a full one, row by row |
| `tests/e2e_firstrun.py` | A first scan with no database |
| `tests/e2e_player.py` | Two files played in step; an ffmpeg preview for MKV |
| `tests/e2e_removal.py` | Mark, remove, reconcile, put back, delete for good, empty the quarantine; the disk and the database are inspected independently of the app after each step |
| `tests/e2e_moves.py` | A reorganised library through the app and the engine: moved and renamed files keep their analysis, marks and groups, nothing is read again; a kept copy that leaves the library is reported, and is no longer reported when it comes back elsewhere |
| Snapshots | Every screen and sheet rendered from the test library, light and dark, without layout warnings |

## Pieces

```bash
tests/build.sh                       # the app, Debug, into App/build
tests/make_testlib.sh                # the test library: 49 videos, scanned, embedded and matched
lab/.venv/bin/python tests/e2e_removal.py
```

The first `make_testlib.sh` renders six source videos and fifteen transformed copies of each (a few minutes) and keeps them in the test folder; later runs reuse them and take about a minute. The library is `$TWINFRAME_TEST_DIR` (default `$TMPDIR/twinframe-tests`). Most scripts change the library: rebuild it before the next one, as `run_all.sh` does.

The engine needs its Python environment in the repository for the tests: `cd lab && uv sync --extra ml --python 3.12`.

## Benchmark

```bash
cd lab
.venv/bin/python -m dupelim.bench make --out /tmp/bench --synthetic
export DUPELIM_DATA=/tmp/bench/data
.venv/bin/python -m dupelim.scan inventory --root /tmp/bench/videos
.venv/bin/python -m dupelim.scan run --workers 3 --max-size-mb 100000
.venv/bin/python -W ignore -m dupelim.embed run
.venv/bin/python -W ignore -m dupelim.match run
.venv/bin/python -W ignore -m dupelim.exact run --once
.venv/bin/python -W ignore -m dupelim.match run
.venv/bin/python -m dupelim.bench score --out /tmp/bench
```

Seven rendered sources, each with fifteen transformed copies whose expected relation is known: another container, lower resolution and bitrate, another frame rate, cropped, letterboxed, watermarked, mirrored, trimmed, a 45-second excerpt, an intro or outro from another video, sped up, without sound, with another video's sound. `score` reports how many of each were found and labelled correctly, and every confident link between different sources (false positives). Without `--synthetic`, `make` cuts the sources from videos the engine has scanned in its data folder.

Results and what they mean: [HOW_IT_WORKS.md](HOW_IT_WORKS.md#benchmark).
