#!/bin/bash
# Builds the app and runs every check, in order, on a LOCAL test library made of rendered videos.
#
#   tests/run_all.sh [directory for the snapshot images]        (about 25 minutes)
#
# Everything that moves files, writes verdicts or runs the engine works on the test library in
# $TWINFRAME_TEST_DIR (default $TMPDIR/twinframe-tests), rebuilt between steps. The app sets
# DUPELIM_DATA to the test data folder itself. Nothing under /Volumes and nothing in the live data
# folder is read or written.
T="$(cd "$(dirname "$0")" && pwd)"
REPO="$(dirname "$T")"
export TWINFRAME_TEST_DIR="${TWINFRAME_TEST_DIR:-${TMPDIR:-/tmp}/twinframe-tests}"
TWINFRAME_TEST_DIR="${TWINFRAME_TEST_DIR%/}"
BIN="${TWINFRAME_APP:-$REPO/App/build/Build/Products/Debug/Twinframe.app/Contents/MacOS/Twinframe}"
ENGINE="$REPO/lab/bin/dupelim"
SHOTS="${1:-$TWINFRAME_TEST_DIR/shots}"
DB="$TWINFRAME_TEST_DIR/data/library.sqlite"
PY="$REPO/lab/.venv/bin/python"
unset DUPELIM_DATA
failed=0
step() { printf '\n=== %s\n' "$1"; }
result() { if [ "$1" -eq 0 ]; then echo "PASS: $2"; else echo "FAIL: $2 (status $1)"; failed=$((failed + 1)); fi; }
fresh() { "$T/make_testlib.sh" > /dev/null 2>&1; result $? "test library"; }

step "1. build"
if [ -z "${TWINFRAME_APP:-}" ]; then "$T/build.sh"; result $? "build"; fi

step "2. self-test of the app's logic"
"$BIN" --selftest | tail -1; result ${PIPESTATUS[0]} "self-test"

step "3. engine unit checks"
"$PY" "$T/engine_units.py" | grep -v "^ok "; result ${PIPESTATUS[0]} "engine units"

step "4. review queue and verdicts, with the real matcher"
fresh
"$PY" "$T/e2e_review.py" "$SHOTS/review" | grep -v "^ok "; result ${PIPESTATUS[0]} "review end to end"

step "5. engine control: doctor, start, running, stop, idle, start again to the end"
"$PY" "$T/e2e_engine.py" "$SHOTS/engine" | grep -v "^ok "; result ${PIPESTATUS[0]} "engine control end to end"

step "6. the engine alone: a pass only when its inputs changed, and the plan published as steps"
fresh
"$PY" "$T/engine_passes.py" | grep -v "^ok "; result ${PIPESTATUS[0]} "engine passes and progress"
fresh
"$PY" "$T/engine_light.py" | grep -v "^ok "; result ${PIPESTATUS[0]} "light matcher pass"

step "7. the first scan, with no database to begin with"
"$PY" "$T/e2e_firstrun.py" "$SHOTS/firstrun" | grep -v "^ok "; result ${PIPESTATUS[0]} "first scan end to end"

step "8. player without a window: mp4 in step, mkv through an ffmpeg preview"
fresh
"$PY" "$T/e2e_player.py" | grep -v "^ok "; result ${PIPESTATUS[0]} "player"

step "9. removal, reconcile, put back, delete for good, empty quarantine"
"$PY" "$T/e2e_removal.py" "$SHOTS/removal" | grep -v "^ok "; result ${PIPESTATUS[0]} "removal end to end"

step "10. files moved or renamed in the library, and kept copies that go missing"
fresh
"$PY" "$T/e2e_moves.py" "$SHOTS/moves" | grep -v "^ok "; result ${PIPESTATUS[0]} "moves end to end"

step "11. every screen and sheet from the test library, light and dark"
fresh
"$BIN" --db "$DB" --engine "$ENGINE" --blur-thumbnails --snapshot "$SHOTS/testlib" | grep -E "^(warning|error)"; result ${PIPESTATUS[0]} "test library snapshots"

step "summary"
left=$(pgrep -f "App/build/Build/Products/Debug/Twinframe.app" | wc -l | tr -d ' ')
echo "app processes of this build still running: $left"
if [ "$failed" -eq 0 ]; then echo "ALL PASSED"; else echo "$failed STEP(S) FAILED"; fi
exit "$failed"
