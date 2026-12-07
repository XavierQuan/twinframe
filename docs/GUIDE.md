# How to use Twinframe

A short guide to version 0.3.0, installed in `/Applications`.

## The idea

The engine reads the library and finds groups of files that are the same video. The app shows those groups with the evidence, suggests which copy to keep, and records your choices. Nothing in the library is touched until you remove files yourself, and removing only moves them to a quarantine folder that you can empty later.

## The routine

1. **Scan.** On Overview press **Start scan…**, keep the Quick plan, and press **Start scan**. It runs in the background and goes on when the app is closed. **Stop** ends it after the files in progress; starting again resumes.
2. **Duplicates.** Work through the tabs in the order of the table below and mark what to keep and remove.
3. **Review.** Answer the uncertain pairs, as many as you care to.
4. **Remove marked files…** on the Duplicates screen moves the marked files to quarantine. Their groups leave the list, and the matcher brings its groups up to date in a few seconds.
5. **Removed.** Spot-check a few kept copies, then **Empty quarantine…** to free the space for good.

You can review while a scan runs; new groups appear by themselves.

## While a scan runs

Overview shows the scan as a list of steps under **Scan steps**:

- a green check on every step that is done, with what it did and how long it took;
- the step it is at, with a bar, what it is doing ("52 of 242 files, 53.3 GB of 602.6 GB") and the time that step still needs;
- the steps still to come, each with the time it is expected to take;
- at the top right, the time left for the whole scan and when it will be done.

The same line ("Step 5 of 6", "About 1 h 18 min left") is under the title on Overview and at the bottom of the sidebar, on every screen.

"At least 18 min left" means one of the later steps cannot be estimated yet. That is the step that reads matched large files in full: how many there are is only known when the matching step before it has finished. From then on the figure is complete.

The estimates come from how fast the scan is going and from how long the same steps took last time. The first scan after an update has less to go by.

A step with nothing to do is marked "not needed". A matching pass is only run when something has changed since the last one, so a scan of a library in which nothing is new ends after the listing, in about three minutes.

After a scan the same list is at the bottom of Overview under **Last scan**, with how long each step took.

## Working through the list over several days

The Duplicates list only holds groups that still have something to decide.

- **Accept suggestions** (or **Keep** and **Remove** by hand) marks the files. Nothing moves yet. The group gets a green check in the Decisions column.
- **Remove marked files…** shows what will move and asks. When it is done, every group with only one file left is gone from the list, and the next group is selected. The count of groups and the reclaimable total go down with it; "dealt with" under the title counts what you have done.
- A group with two or more files left stays, and shows how many of its files were removed.
- **Put back** on the Removed screen brings the file's groups back into the list.

So the top of the list is always where you left off. Marks and removals are saved at once; quitting the app loses nothing, and no scan has to be run again.

You can mark a batch of groups and remove them in one go, or remove after every group.

## Duplicates

The list is sorted by Reclaimable, so the biggest wins come first.

| Kind | What it means | What to do |
|---|---|---|
| Identical | The files have the same bytes | Safe. Press **Accept suggestions** without checking further |
| Same video | The whole length matches; resolution, bitrate or container differ | Check that the suggested keeper is the copy you want, then **Accept suggestions** |
| Contained | One file is a shorter cut of another | Removing the shorter one loses nothing, unless it has the better picture. Read the quality note first |
| Overlap | Two files share a part, and each has material the other lacks | Nothing is suggested. Look only if you are curious |

For one group:

- **Member table.** One row per file. The green **Keep** tag marks the suggested keeper: the copy with the most pixels, then the highest bitrate, then the largest size.
- **Aligned frames.** The same moment from every file, side by side. For a true duplicate every column shows the same picture. This is the quickest check.
- **Evidence.** How many seconds of sound match, how much of each file that covers, and how many keyframes agree. "Exact check: 6 of 6 moments agree" means both files were decoded at the same six moments and the frames matched.
- **Notes.** Read them when present, for example "has 12 s more at the start".

To choose a different keeper, press **Keep** on that file and **Remove** on the others. **Clear decisions** undoes your choices for the group. The two small buttons at the end of a row show the file in Finder and open it in your player.

## How much to trust a group

- **Confidence 70% or more:** sound and picture both agree, or the bytes are equal. Only these count towards "Reclaimable", and only files in such groups can be removed.
- **Below 70%:** something is uncertain. These pairs are on the Review screen.
- **Large files** are first compared at a few sample points and then read in full when they match..

## Review

One uncertain pair at a time, with the reason in plain words at the top.

| Key | Action |
|---|---|
| S | Same video |
| D | Different |
| → | Skip |
| ← | Back |

**Compare…** plays both files side by side. Your answers are listed on the right and can be undone. They take effect at the next matching pass: press **Run matcher now** when you have answered a batch. When nothing new has been analysed since the last scan, that pass takes seconds. Answers given while a scan runs are taken in before the scan ends.

## Compare

Two players kept in step, the left one setting the time. Space plays and pauses, ← and → step 5 seconds, ↑ and ↓ jump between the sampled frames. Formats that macOS cannot play (MKV, WMV, AVI) are shown as a short preview made by ffmpeg, marked "preview".

## Removing files

- **Remove marked files…** first shows what will happen: which files move, which copy stays for each, and which files will not be moved and why.
- A file moves only when it is in a confident group and another complete copy is found on disk at that moment. A file is never moved if every copy is marked, if it changed since it was analysed, or if only an uncertain match links it.
- Files go to `.twinframe-quarantine` inside the library folder, keeping their folder structure. It is a move on the same volume: nothing is copied or deleted.
- "Held back" files are ones where what would stay is clearly shorter or only overlaps. Leave them unless you are sure, since part of them would then exist in quarantine only.

On the **Removed** screen:

- **Put back** returns the selected files to where they were.
- **Delete permanently…** and **Empty quarantine…** free the space and cannot be undone. A file is not deleted while its kept copy cannot be found.

Space is only freed by **Delete permanently…** and **Empty quarantine…**; removing alone moves files.

**When a kept copy disappears later.** If a scan finds that the copy kept for a removed file has left the library, and no moved copy of it is recognised, Overview and the Removed screen say so and list the files. If you deleted or moved that copy out of the library on purpose, press **Dismiss**. Otherwise the video may now exist only in quarantine, where **Put back** still works, or nowhere at all.

## Reorganising the library

You can move and rename files and folders inside the library folder whenever you like. At the next scan each moved file is recognised (same size and date, or the same bytes at three sample points), keeps everything that is known about it, and is not read again: your marks, your answers in Review and its groups stay. Only the listing step runs, which takes a few minutes on a network share. A file moved out of the library counts as gone.

## New files and names

- **New videos:** start a Quick scan. New files are read, and matched against everything already analysed, so a new copy of something you have shows up as a group.
- **Removing first, adding later:** that works. Removed files are left out, kept copies stay analysed, and a new file is matched against what you kept. A new file that reuses the name and folder of a removed one is treated as a new file and judged by its content.
- **Title codes:** names such as `ABCD-123-C` and `ABCD-123-LTX` carry the same code. Such files are always read in full, however large, and linked when their content agrees. The name alone never links two files: `ABCD-123 part 1` and `ABCD-123 part 2` are parts, not copies.
- **Similar names:** large files whose names have mostly the same words and the same numbers are read in full too. Each pair's evidence has a "Names" row with how alike the names are. In this library similar names are a weak hint (about one such pair in five is a real duplicate, and three out of four real duplicates have unrelated names), so the content always decides.
- **Which version is kept:** the suggestion goes by picture quality (most pixels, then bitrate, then size), not by the tag in the name. Press **Keep** on the version you prefer.

## Good habits

- Do **Identical** first: it is the largest safe win.
- After adding videos to the library, start a scan again. Files already analysed are not read twice, and nothing is matched again unless something changed.
- The library's disk or network share must be mounted for scanning, playing, removing and putting back. Looking through groups works without it.
- A banner on Overview means the engine found something missing (for example ffmpeg after a Homebrew update). **Check again** re-runs the check; Settings (⌘,) shows the details.

## Keys

| Key | Action |
|---|---|
| ⌘1 to ⌘6 | Overview, Duplicates, Review, Removed, Files, Activity |
| ⌘R | Refresh now |
| ⇧⌘M | Run matcher now |
| ⇧⌘B | Blur thumbnails |
| ⌘, | Settings |

## Where things are

| | |
|---|---|
| App | `/Applications/Twinframe.app` |
| Results database and thumbnails | `~/Library/Application Support/Twinframe` |
| Engine | `~/Library/Application Support/Twinframe/engine` |
| Logs | `~/Library/Application Support/Twinframe/logs` |
| Quarantine | `.twinframe-quarantine` inside the library folder |

After changing the code, reinstall with `lab/install.sh` (engine) and `App/install.sh` (app), both from the repository.
