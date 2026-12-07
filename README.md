# Twinframe

Finds duplicate videos in a large library on a Mac, including copies that are not byte-identical: another resolution, bitrate, frame rate or container, cropped or letterboxed, watermarked, mirrored, trimmed, with an intro or ending added, sped up, without sound or with other sound. It was built for a library of many thousands of videos and tens of terabytes on a network share, and runs entirely on your Mac.

It only reads your library until you choose files to remove. Removing moves them to a quarantine folder inside the library, from where you can put them back; deleting for good is a separate step.

Twinframe is free. If it saved you some disk space and you'd like to say thanks, you can [buy me a coffee](https://buymeacoffee.com/riskxq).

## How it decides

The engine reads each file once and keeps a SHA-256, sound fingerprints (Chromaprint, at normal speed and at a 4% speed difference), and a keyframe every few seconds with a perceptual hash and a copy-detection embedding (SSCD). Two files are linked when:

- their bytes are equal, or
- their sound matches along a stretch of time **and** their pictures agree at the aligned moments, or
- their pictures match frame by frame where the sound cannot help.

Where the stored keyframes leave doubt, both files are decoded at the same six moments and compared again. A link counts as confident only when sound and picture agree or the bytes are equal, and only confident groups can be removed. Uncertain pairs go to a review queue where you answer "same" or "different". A file name never links two files; names only decide which large files are worth reading in full, and they are shown as evidence.

Large files (1 GB and more, by default) are first compared at three sample points and read in full only when the samples match something, which keeps the first scan of a big library to hours instead of days.

## What it looks like in use

1. **Scan**: Overview, **Start scan**. The scan runs in the background and survives closing the app; Overview shows each step with the time left.
2. **Duplicates**: groups sorted by the space they would free. Each shows the files, the same moment from each side by side, and the evidence. The suggested copy to keep has the most pixels, then the highest bitrate.
3. **Review**: uncertain pairs one at a time, with a side-by-side player.
4. **Remove marked files**: shows what will move and asks first. Each file is checked on disk again just before it moves, and moves only if another complete copy is there.
5. **Removed**: put files back, or delete them for good to free the space.

You can move and rename files and folders in your library whenever you like: the next scan recognises them, keeps your decisions, and does not read them again. If the copy you kept of something you deleted later leaves the library, the app tells you.

[docs/GUIDE.md](docs/GUIDE.md) has the details.

## Install

macOS 15 or later, Xcode 16 or later, and Homebrew:

```bash
brew install ffmpeg chromaprint uv xcodegen
```

```bash
git clone https://github.com/XavierQuan/twinframe.git && cd twinframe
```

```bash
lab/install.sh
```

```bash
App/install.sh
```

The first installs the engine and downloads the picture model from Meta (99 MB); the second builds the app and puts it in `/Applications`. Open Twinframe, choose your library folder and start a scan. If `xcodebuild` refuses to run, see [docs/BUILDING.md](docs/BUILDING.md).

## Privacy

Everything stays on your Mac: the database, the thumbnails and the logs are in `~/Library/Application Support/Twinframe`. Nothing is uploaded and there is no telemetry. The only download is the picture model, once, at install.

## Safety

- The engine never writes to your library. It opens videos for reading only.
- The app moves a file only after you confirm, only within the same volume (a rename, never a copy), never over another file, and only when a confident group says another complete copy exists and that copy is on disk at that moment.
- Every move, put back and deletion is recorded. Deleting for good is refused while the kept copy cannot be found.
- Test it first on a copy of a few folders if you like. **Use at your own risk**: see the licence.

## Tests

[docs/TESTING.md](docs/TESTING.md). `tests/run_all.sh` builds the app and runs every check on a test library of rendered videos in a temporary folder: the app's self-test, the engine's handling of moved files, and end-to-end runs of scanning, review, removal, put back, deletion and reorganising, with the disk and the database inspected independently of the app.

## Limits

- Files of 1 GB and more that match nothing at their three sample points are not read in full in the default plan, so a duplicate among them that differs in length or start can be missed. The Complete plan reads everything.
- A full matching pass recomputes everything; on a library of many thousands of files it takes about ten minutes and up to 10 GB of memory. Passes after a removal or after your answers in Review reuse the last full pass and take seconds.
- One library folder per database.
- RealVideo files have no usable keyframes and are matched by sound only.
- Built and tested on Apple silicon; not tried on Intel Macs.

## Documents

| | |
|---|---|
| [docs/GUIDE.md](docs/GUIDE.md) | Using the app |
| [docs/BUILDING.md](docs/BUILDING.md) | Requirements, installing, building, where things are, removing Twinframe |
| [docs/TESTING.md](docs/TESTING.md) | The tests and the benchmark |
| [docs/HOW_IT_WORKS.md](docs/HOW_IT_WORKS.md) | Reading, fingerprinting and matching in detail |
| [docs/ENGINE_CONTROL.md](docs/ENGINE_CONTROL.md) | The `dupelim` command and the state the app reads |
| [docs/DATA_CONTRACT.md](docs/DATA_CONTRACT.md) | The database shared by engine and app |
| [THIRD_PARTY.md](THIRD_PARTY.md) | What it uses and under which licences |

## Licence

MIT, see [LICENSE](LICENSE). Third-party software keeps its own licence.
