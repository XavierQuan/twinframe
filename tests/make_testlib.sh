#!/bin/bash
# Builds a small LOCAL test library and its engine database from rendered videos (no one's footage).
#
#   tests/make_testlib.sh        -> $TWINFRAME_TEST_DIR/library (49 videos in three folders)
#                                   and $TWINFRAME_TEST_DIR/data (scanned, embedded, matched)
#
# The rendered sources and their transformed copies are kept in $TWINFRAME_TEST_DIR/videos and reused,
# so only the first run renders (a few minutes); later runs take about a minute.
# The test folder must be a temporary one. Nothing here touches /Volumes or the live data folder.
set -euo pipefail
REPO="$(cd "$(dirname "$0")/.." && pwd)"
LAB="$REPO/lab"
HERE="${TWINFRAME_TEST_DIR:-${TMPDIR:-/tmp}/twinframe-tests}"
HERE="${HERE%/}"
case "$(cd "$(dirname "$HERE")" 2>/dev/null && pwd -P)/" in
  /private/tmp/*|/private/var/folders/*|/tmp/*) ;;
  *) echo "refusing: the test folder must be under a temporary folder ($HERE)" >&2; exit 1 ;;
esac
for LIVE in "$HOME/Library/Application Support/Twinframe" "$HOME/Library/Application Support/DupEliminator"; do
  [ "$HERE/data" != "$LIVE" ] || { echo "refusing: that is the live data folder" >&2; exit 1; }
done
mkdir -p "$HERE"
VIDEOS="$HERE/videos"

cd "$LAB"
# Sources s00 to s05 at 180 s, each with 15 transformed copies; the library uses s01, s03 and s05.
.venv/bin/python -m dupelim.bench make --out "$HERE" --synthetic --sources 6 > /dev/null

rm -rf "$HERE/library" "$HERE/data"
mkdir -p "$HERE/library/Alpha" "$HERE/library/Beta" "$HERE/library/Gamma/Sub" "$HERE/data"
cp -c "$VIDEOS"/s01_* "$HERE/library/Alpha/"
cp -c "$VIDEOS"/s03_* "$HERE/library/Beta/"
cp -c "$VIDEOS"/s05_* "$HERE/library/Gamma/Sub/"
cp -c "$VIDEOS"/s01_base.mp4 "$HERE/library/Gamma/copy of s01_base.mp4"       # a byte-identical copy

export DUPELIM_DATA="$HERE/data"
.venv/bin/python -m dupelim.scan inventory --root "$HERE/library" > /dev/null
.venv/bin/python -m dupelim.scan run --workers 3 --max-size-mb 100000 --hours 1 > /dev/null 2>&1
.venv/bin/python -W ignore -m dupelim.embed run --hours 1 > /dev/null 2>&1
.venv/bin/python -W ignore -m dupelim.match run > /dev/null 2>&1
.venv/bin/python -W ignore -m dupelim.exact run --once > /dev/null 2>&1
.venv/bin/python -W ignore -m dupelim.match run 2>&1 | grep -E "groups|scanned" || true
echo "library: $(find "$HERE/library" -type f | wc -l | tr -d ' ') files; database: $HERE/data/library.sqlite"
