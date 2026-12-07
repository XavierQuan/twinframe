# Engine control

How the app starts, stops and watches the engine. The engine is the Python package in `lab/dupelim`; the app never imports it, it runs one command and reads the database.

## Where the engine is

| | Path |
|---|---|
| Installed | `~/Library/Application Support/Twinframe/engine/bin/dupelim` |
| From the repository, for development | `lab/bin/dupelim` |

Both take the same commands. The data directory is `~/Library/Application Support/Twinframe` (or `DupEliminator`, the app's earlier name, when only that folder exists) unless the environment variable `DUPELIM_DATA` names another one; the app passes that variable through when it was started with a database elsewhere.

## Commands

Every command prints one JSON object on standard output and nothing else there. Diagnostics go to standard error and to the logs.

| Command | What it does | JSON printed |
|---|---|---|
| `dupelim doctor` | Checks ffmpeg, ffprobe, Chromaprint, the embedding model, the GPU, the data directory and the library folder | `{"ok": bool, "version": "0.2.1", "checks": [{"name": "...", "ok": bool, "detail": "..."}]}` |
| `dupelim status` | One snapshot of the engine's state | the `engine_*` values below, plus `"running": bool`, counts of files by status, and `"progress"`: the plan as steps (see below) |
| `dupelim start [options]` | Starts the pipeline in the background and returns at once. Refuses when one is already running | `{"started": true, "pid": n}` or `{"started": false, "reason": "..."}` |
| `dupelim stop` | Asks the running pipeline to stop after the files it is working on | `{"stopping": bool, "reason": "..."}` |
| `dupelim match [--light-only]` | One matcher run now, unless one is running. With `--light-only` it runs only when a light pass is possible (see below), as the app does after a removal | `{"ran": bool, "reason": "..."}` |
| `dupelim run [options]` | The pipeline itself, in the foreground. `start` launches this | progress lines on standard error |

Options of `start` and `run`:

| Option | Default | Meaning |
|---|---|---|
| `--root DIR` | the folder stored in the database | The library folder. Required the first time |
| `--plan quick` or `--plan complete` | `quick` | See below |
| `--max-size-mb N` | 1000 | In the quick plan, files up to this size are read in full |
| `--workers N` | 3 | Files read at the same time |
| `--until HH:MM` | none | Stop at this time of day (the next time the clock shows it) |

The pipeline keeps running when the app quits. Exit status is 0 when the command did what it says, 1 otherwise; `started`, `stopping` and `ran` say the same.

## Plans

**Quick**

1. List the library folder: new files are added, files that are gone are marked `missing`, files whose size or date changed are analysed again. A file that was moved or renamed inside the library keeps its row, and with it its analysis, marks, verdicts and groups: it is recognised by the same size and modification time, or by the same sample hash (three megabytes from start, middle and end) where the time does not settle it. A name alone never pairs two files.
2. Read in full every file up to the size limit, smallest first, with likely duplicates (same name or size elsewhere) ahead of the rest.
3. Sample the larger files at three points each.
4. Match what has been analysed.
5. Read in full the large files that matched on samples only, or whose names carry the same title code or are much alike.
6. Match again. Steps 5 and 6 repeat while new files turn up, four times at most.

**Complete**

The quick plan, then every remaining file in full, largest last, and a last matching step.

A step with nothing to do is skipped: a scan of a library in which nothing has changed ends after the listing.

## Matching steps

A matching step is: a matching pass, the exact-moment check on the links that pass left undecided, and another pass when the check stored anything. At most three such rounds.

A pass is run only when something the matcher reads has changed since the last finished pass. `db.matcher_inputs` puts that into one line of text: the engine version, the files analysed, sampled and missing, the picture fingerprints, the exact-moment checks, the verdicts and the removals. The matcher stores the text as `match_inputs` when a pass has finished; the pipeline compares. So a pass is never repeated on the same inputs, and a verdict or a removal made while a scan runs is still taken in before the scan ends (a last step, "Match once more", is added for it).

**Light passes.** A full pass keeps what its costly steps found (the sound and picture links, before exact-moment checks, verdicts and grouping) in `match_state.pickle` in the data directory, with the part of `match_inputs` those steps read (`db.matcher_inputs_heavy`: the engine version, the files analysed, sampled and missing, and the picture fingerprints). When only exact-moment checks, verdicts or removals have changed since, the next pass starts from that state and takes seconds. A file that was put back, or any new analysis, needs a full pass. `python -m dupelim.match run --full` forces one. The light and the full pass give the same tables; `tests/engine_light.py` compares them row by row.

During a long read a pass runs beside it every 600 newly analysed files, or after an hour, so that results appear while the read goes on. When the read ends, that pass is ended if files were analysed after it began: its result would be replaced at once.

When the matcher fails twice in a row the pipeline ends with an error instead of reporting `finished`.

## State in `meta`

Written by the pipeline:

| Key | Value |
|---|---|
| `engine_state` | `running`, `stopping` or `idle` |
| `engine_pid` | process id of the pipeline |
| `engine_heartbeat` | Unix seconds; refreshed at least every 15 s while the pipeline is alive |
| `engine_phase` | the `key` of the running step: `inventory`, `scan`, `sample`, `match`, `confirm`, `scan_all`, `finish` |
| `engine_phase_text` | one line for people: the running step's title and note, for example "Read files up to 1 GB in full: 12 of 49 files, 1.2 GB of 4.0 GB" |
| `engine_progress` | the plan as steps, as JSON; see below |
| `engine_rates` | JSON: how fast the steps went in earlier runs, used for the estimates (`inventory_seconds`, `read_bps:<step>`, `sample_spf`, `pass` as `[seconds, files]`, `exact_spp`) |
| `engine_plan`, `engine_max_size`, `engine_workers`, `engine_until` | what `start` was given; `engine_until` is Unix seconds or empty |
| `engine_started_at`, `engine_stopped_at` | Unix seconds |
| `engine_message` | why it stopped: `finished`, `stopped on request`, `reached the stop time`, or an error |

The app treats the engine as running when `engine_state` is not `idle` **and** `engine_heartbeat` is less than 90 seconds old. A pipeline that was killed leaves `running` behind with a stale heartbeat; `start` then takes over.

Written by the matcher: `match_updated_at`, `match_files`, `match_seconds` (how long the pass took), `match_inputs` (what it was based on) and `match_light` (1 when the pass was a light one). Written by the exact-moment check: `exact_state`, `{"total": links waiting, "done": links checked}` for the run in progress.

### `engine_progress`

Refreshed about every 5 seconds while the pipeline runs, and left in place when it ends.

```json
{"plan": "quick", "started_at": 1794350077.5, "updated_at": 1794359695.8, "ended_at": null, "message": null,
 "left": 1496.0, "open": false,
 "steps": [{"key": "scan", "title": "Read files up to 1 GB in full", "state": "running",
            "started_at": 1794350277.1, "ended_at": null, "note": "3 of 12 files, 1.0 GB of 4.0 GB",
            "done": 1000000000, "total": 4000000000, "unit": "bytes", "left": 300.0}]}
```

| Field | Meaning |
|---|---|
| `steps[].state` | `pending`, `running`, `done`, `skipped` (nothing to do) or `stopped` (the pipeline ended while the step ran) |
| `steps[].note` | what the step is doing now, or what it did |
| `steps[].done`, `total`, `unit` | progress in files or bytes, for the steps that have such a measure; a file being read counts as half read |
| `steps[].left` | seconds the step still needs (for a waiting step: in all); `null` when the engine cannot tell yet |
| `left` | the sum of `left` over the running and waiting steps that have one |
| `open` | true when a running or waiting step has no estimate: `left` is then a lower bound |
| `ended_at`, `message` | set when the pipeline has ended; `message` is `engine_message` |

Estimates come from this run where it has gone far enough (bytes read per second, files sampled per second) and otherwise from `engine_rates`. A matching pass is taken to last as long as the last one, scaled to the number of files analysed. The step that reads matched large files has no estimate until the matching step before it has finished, so `open` is true until then.

The `scan_*` keys described in the data contract are still written by the reading step. A scan started by `python -m dupelim.scan run` directly writes only those: `scan_state = running` then also means work is in progress.

## Stopping

`dupelim stop` creates the file `STOP` in the data directory. Every step finishes the file it is on and exits; the pipeline sets `engine_state` to `stopping` at once and to `idle` when the last step has ended. Starting again resumes where it stopped.
