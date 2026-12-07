# Data contract between the engine and the app

The engine (the Python workbench in `lab/`) writes one SQLite database. The app reads it. The schema is defined in [`lab/dupelim/db.py`](../lab/dupelim/db.py); this page fixes the meaning of the values.

## Location

- Database: `~/Library/Application Support/Twinframe/library.sqlite` (or the `DupEliminator` folder of the app's earlier name, when only that one exists) (WAL mode; the engine may be writing while the app reads).
- Thumbnail packs: `frames/NNNN/<file_id>.jpgs` in the same folder.
- The app opens the database read-only, except for the `decisions` table, which only the app writes.

## `files`

One row per video file. `status` is `pending`, `running`, `done` or `failed`. For `failed`, `error` holds the reason. For `done`, `error` may hold a warning. Probe columns (`duration` in seconds, `vcodec`, `width`, `height`, `fps`, `bitrate` in bit/s, `acodec`, …) are filled when the file is done. `sha256` is the hash of the whole file. `priority` orders the scan (100 identical name elsewhere, 90 identical size elsewhere).

## `frames`

One row per analysed file: `n` keyframe thumbnails, at least 4 seconds apart.

| Column | Format |
|---|---|
| `pts` | `n` little-endian float32 timestamps in seconds |
| `pdq` | `n` × 32 bytes, one 256-bit perceptual hash per thumbnail |
| `quality` | `n` bytes, 0 to 100; low values are featureless frames |
| `offsets` | `n + 1` little-endian uint64 byte offsets into the pack |
| `pack_path` | absolute path of the pack: `n` JPEG files concatenated |
| `width`, `height` | thumbnail size in pixels (long side 288, aspect preserved) |

Thumbnail `k` is bytes `offsets[k] ..< offsets[k+1]` of the pack.

## `audio_fp`

Chromaprint raw fingerprints as little-endian uint32 arrays, one item per 1365/11025 seconds (about 0.1238 s). `fp` is the normal fingerprint; `fp_fast` and `fp_slow` are the same audio fingerprinted as if sped up or slowed down by 25/24.

## `pairs`

One row per related pair, with `a < b` (file ids).

| Column | Meaning |
|---|---|
| `relation` | `identical`, `same_video`, `a_in_b`, `b_in_a`, `overlap` or `boilerplate` |
| `confidence` | 0 to 1 |
| `exact` | 1 when the SHA-256 hashes are equal |
| `audio_matched` | seconds of audio that match |
| `audio_cov_a`, `audio_cov_b` | share of each file's duration covered by the match, 0 to 1 |
| `audio_ber` | share of fingerprint bits that differ along the match, 0 to 1 (random is 0.5) |
| `audio_offset` | seconds; a moment at time `t` in `a` is at `t + audio_offset` in `b` (main segment) |
| `audio_speed` | 1.0 unless a speed variant matched |
| `visual_checked` | number of keyframes compared at aligned times |
| `visual_agree` | share of those whose pictures agree, 0 to 1 |
| `evidence_json` | `{"segments": [{"a0": s, "a1": s, "b0": s, "b1": s, "ber": x}], "notes": [...]}` plus the keys below |

Further keys in `evidence_json`:

| Key | Meaning |
|---|---|
| `sampled` | true when the pair was compared at sample points only; the stretches between segments were not compared |
| `visual_only` | true when the pair was found by picture alone (the sound differs or is missing) |
| `mirrored` | true when one picture is the mirror image of the other |
| `visual_close` | share of compared keyframes that are nearly identical, 0 to 1 |
| `picture` | what the pictures say about a sound match: `agree`, `differ`, `partial` or `unknown`; absent for hash-identical and picture-only pairs |
| `exact_check` | `{"n": moments compared, "agree": moments whose frames look alike, "median": median similarity}` when both files were decoded at the same moments; otherwise null |
| `name` | `{"score": 0 to 1, "same_numbers": bool, "same_code": bool}`: how alike the words of the two file names are, whether the numbers in them are the same, and whether both carry the same title code. A hint only |
| `verdict` | `same` or `different` when the user answered this pair in the review queue; otherwise null |

## `groups` and `group_members`

A group is a set of files to review together.

| `groups` column | Meaning |
|---|---|
| `kind` | `identical` (same bytes), `same_video` (whole length matches, different encode), `contained` (one file is a trimmed or extended version of another), `overlap` (partial overlap) |
| `n_files`, `total_size` | members and their combined bytes |
| `reclaimable` | bytes freed if only the keeper stays (0 for `overlap`) |
| `keeper` | file id recommended to keep |
| `confidence` | 0 to 1, the weakest link in the group |
| `signals` | comma-separated: `hash`, `audio`, `picture`, `name` |
| `summary_json` | `{"reason": "...", "potential_reclaimable": bytes}`; the second is what would be freed if a review-level group turned out to be right |

| `group_members` column | Meaning |
|---|---|
| `role` | `keep`, `duplicate`, `contained` or `related`. In a `contained` group, `related` marks a shorter file that is not suggested for removal: the link is review-level, or the shorter file has the sharper picture |
| `rank` | 0 for the keeper, then by quality |
| `quality_score` | higher is better |
| `note` | short explanation, for example "lower resolution" |

## Engine-side tables the app does not need

| Table | Content |
|---|---|
| `embeddings` | per file, `n` × 512 float16 SSCD embeddings, row `k` for thumbnail `k` |
| `samples` | for files that are only sampled: sample index `k`, time `t` and the audio fingerprint of that 20-second sample |
| `exact_checks` | per pair, the result of decoding both files at the same moments: `n`, `times` and `sims` (float32 arrays), and `sig`, the alignment the check was made for |

`files.sampled_at` is set when a file has been sampled. `files.priority` orders the scan: 200 for files queued for a full read (they matched on samples, or share a title code with another file), 100 for files whose name occurs elsewhere, 90 for files whose size occurs elsewhere.

`files.path` is normally the library folder plus `rel_path`. Two forms mark a row whose file is no longer at that place: `<path>#removed-<id>` for a removed file whose place a new file has taken, and `<path>#gone-<id>` for a file that vanished and whose place a put-back file took. `rel_path` and `name` keep their values.

## Tables the app writes

The app opens the database read-only for everything else. The engine never deletes or moves files.

### `decisions`

`decision` is `keep` or `remove`, per file. A decision is an intention; nothing happens to the file until the user removes the marked files.

### `removals`

One row per file the app has moved out of the library.

| Column | Meaning |
|---|---|
| `file_id` | the file (primary key) |
| `original_path` | absolute path it had in the library |
| `quarantine_path` | absolute path it has now: `<library folder>/.twinframe-quarantine/<path relative to the library folder>` (`.dupeliminator-quarantine` for files removed by versions before 0.3.0) |
| `size` | bytes |
| `kept_file_id` | the copy that stays in the library |
| `removed_at` | Unix seconds |
| `restored_at` | set when the file was moved back to `original_path` |
| `purged_at` | set when the quarantined file was deleted for good |

A file is **in quarantine** while `restored_at` is empty and `purged_at` is empty, and **gone** once `purged_at` is set. In both cases the engine leaves it out: it is not read, not matched, and not reported missing. A restored file takes part again. Removing a file again replaces its row.

The engine skips every folder whose name starts with a dot when it lists the library, so the quarantine folder is never scanned.

### `verdicts`

The user's answer to an uncertain link, with `a < b` as in `pairs`.

| Column | Meaning |
|---|---|
| `verdict` | `same` or `different` |
| `decided_at` | Unix seconds |

On its next run the matcher gives a `same` pair confidence 1.0 with the note "confirmed by you", which lets it join a group. A `different` pair gets confidence 0 with the note "marked as different by you" and is left out of every group. The review queue is every pair with confidence from 0.5 up to but not including 0.7 that is not hash-identical.

### `run_log`

The app may append events of its own: `removed`, `restored`, `purged`, `verdict`.

## Engine state

`files.status` can also be `missing`: the file was in the library at an earlier listing and is no longer at its path, and no file elsewhere in the library was recognised as it. A file that was moved or renamed inside the library keeps its `id`; its `path`, `rel_path`, `name`, `ext` and `mtime` change, and the engine logs a `moved` event. The `engine_*` keys in `meta` are described in [`ENGINE_CONTROL.md`](ENGINE_CONTROL.md).

## `meta` and `run_log`

`meta` holds key/value state: `root`, `scan_state` (`running` or `stopped`), `scan_started_at`, `scan_deadline`, `scan_workers`, `scan_max_size`, `match_updated_at`, `match_inputs`, `match_seconds`, and the `engine_*` keys. `run_log` is an append-only event list (`ts` in Unix seconds, `event`, `detail`).
