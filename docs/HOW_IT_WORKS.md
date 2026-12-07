# How it works

The engine (`lab/dupelim`, Python) reads the library and writes everything it learns to one SQLite database. The app (`App/Twinframe`, SwiftUI) reads that database every three seconds, starts and stops the engine through one command (`dupelim`), and is the only part that ever moves a file. [DATA_CONTRACT.md](DATA_CONTRACT.md) describes the database, [ENGINE_CONTROL.md](ENGINE_CONTROL.md) the command.

## A scan, step by step

1. **List the library folder.** New files get a row; files whose size changed are analysed again; files that are gone are marked `missing`. Files that were moved or renamed inside the library are recognised by their size and modification time, or by the bytes at three sample points, and keep their row. Folders whose names start with a dot are skipped, which keeps the quarantine folder out.
2. **Read files up to 1 GB in full.**
3. **Sample larger files** at three points.
4. **Match** what has been analysed.
5. **Read in full the large files that matched** on samples, that share a title code, or whose names are much alike.
6. **Match again.**

A step with nothing to do is skipped, and a matching pass runs only when something it reads has changed since the last one. The Complete plan adds a last step that reads every remaining file in full.

## How a file is read

One reader goes through the file once, in 8 MB blocks. It computes the SHA-256 and keeps a sliding window of about 300 MB in memory. Two ffmpeg processes fetch the bytes from that window through a local HTTP server: one decodes the sound, the other the picture. A network share sees a single sequential read per file.

That read produces:

- the SHA-256 of the whole file, and a sample hash of three megabytes from its start, middle and end;
- Chromaprint sound fingerprints at normal speed and at two speed variants (25/24 and 24/25);
- one keyframe thumbnail every 4 seconds or more (JPEG, long side 288 pixels), each with a 256-bit PDQ-style perceptual hash.

A separate process (`dupelim.embed`) turns every stored thumbnail into a 512-number SSCD copy-detection embedding on the GPU.

Why the reader works this way: letting ffmpeg read the file itself relied on the system's file cache, which is dropped when memory runs short, and then ffmpeg's small reads went to the share. Files that store a moment's sound far from its picture also made a single ffmpeg process jump back and forth. One 2.9 GB file took 30 minutes that way and takes 38 seconds now. The earlier method remains as the fallback for a file's second attempt, and MP4 files cut into thousands of small data boxes, which make ffprobe time out, are read as a stream.

## Large files

Files the full read has not reached are sampled (`dupelim.sample`): at 20%, 50% and 80% of the running time, 20 seconds of sound are fingerprinted and one frame is stored. Files that match on those samples get six more sample points. A sample-based match is capped in confidence and marked "a full scan will confirm"; the next step then reads those files in full, which replaces the sample-based link with a full comparison. A file that cannot be sampled at all is read in full as well.

Samples only compare files of nearly equal length, and versions of one title often differ by an intro or an ending. So large files whose names carry the same title code (two to six letters, a hyphen and three to five digits, as in `ABCD-123-C` and `ABCD-123-X`) or whose names have mostly the same words and the same numbers are read in full too. Names that number the parts of one title (`ABCD-123 part 1`, `ABCD-123 part 2`) are left alone.

## What names are used for

A name never links two files. Measured on a real library, names that look alike were mostly parts or episodes of one series, and most real duplicates had been renamed. So names serve two purposes only: they decide which large files are read in full instead of only sampled, and they are shown as evidence (the "name" signal on a group, and a "Names" row with a score for each pair: the overlap of the two names' words, each word weighted by how rare it is in the library, `lab/dupelim/names.py`).

## Matching

1. Files with equal SHA-256 are identical.
2. Sound: identical fingerprint items vote for a file pair and a time offset. Each candidate offset is verified by bit-error rate along the overlap, which gives matched segments with start and end times in both files.
3. Passages shared with several otherwise-unrelated files (intros, jingles) are discounted, and pairs that share only a short passage are dropped.
4. A second sound pass matches each file's sped-up fingerprint against the others.
5. Sampled files are compared with files of similar length, sample against sample. Files of equal size whose three sampled megabytes are equal are linked as almost certainly identical.
6. Pictures: at the aligned times, keyframes are compared by embedding to confirm or contradict a sound match. A picture-only search over hashes (including mirrored ones) and embeddings links files that have no common sound. Files of equal length are also compared picture against picture from a common start, which catches still or slow-moving videos. Above 150,000 keyframes the search sorts them into cells around k-means centres and compares each with the 16 nearest cells; on 1.44 million keyframes that took the search from 630 s to 80 s and the memory from most of 16 GB to 3 GB, with 99.97% of look-alike keyframe pairs still found.
7. Exact-moment check (`dupelim.exact`): for links the keyframes cannot settle, both files are decoded at the same six moments and those frames are compared. Stored keyframes of two encodes rarely fall on the same instant, so short or fast-cut videos need this.
8. Relation and confidence. A sound match counts as confident only when the pictures agree. Similar names add the "name" signal and a little confidence, never a link. If the pictures differ the link is capped at 0.5 ("the sound matches but the pictures differ"), and at 0.4 once frames at the same moments confirm the difference, which takes it out of the review queue. If no picture has confirmed it, the cap is 0.65. Your answers in the review queue override the score.
9. Groups. Links at 0.7 or more are merged into groups; two files you marked as different never end up in one group. Weaker links are listed for review and count no reclaimable space. A shorter file contained in a longer one counts as removable only when the link is confident and the longer file is not clearly lower in resolution.

A full pass recomputes all of this. When afterwards only exact-moment checks, your answers or removals change, the next pass starts from what the last full pass found in steps 1 to 6 and takes seconds (a light pass; [ENGINE_CONTROL.md](ENGINE_CONTROL.md)).

## Removing

The app moves a removed file by a rename on the same volume to `.twinframe-quarantine/<its path in the library>`, never copying it and never over another file, after checking on disk at that moment that the file is the one that was analysed and that another complete copy is there. Every move, put back and deletion is a row in the `removals` table. Deleting for good is a separate act, refused while the kept copy cannot be found. If a later scan finds that a kept copy has left the library, the app lists the removed files concerned.

## Benchmark

`dupelim.bench` makes fifteen transformed copies of each of several source videos with ffmpeg, so every expected answer is known, and scores the matcher's output ([TESTING.md](TESTING.md)).

Results:

| Sources | Copies found and labelled correctly | Confident links between different sources |
|---|---|---|
| 7 excerpts of real videos, 3 minutes each (engine 0.3.0) | 104 of 105 (one 45-second excerpt missed) | 0 |
| 7 rendered videos (`--synthetic`), 3 minutes each (engine 0.3.0) | 105 of 105 | 36, every one a copy with another video's sound linked to the video that sound came from |

The rendered videos are abstract scenes of shapes on gradients, and to the picture model any two of them look half alike (cosine about 0.5 between unrelated scenes, where the matcher counts 0.45 and above as agreeing). So a copy that carries another video's sound is wrongly confirmed by its pictures. Unrelated real footage does not look alike that way, which is why the real-video benchmark has no such links. The rendered benchmark shows that every transformation is found; the real-video one is the measure of false links. Its limits: three-minute excerpts, one transformation at a time, seven sources, and nothing about look-alikes such as episodes of one series.
