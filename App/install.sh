#!/bin/bash
# Builds the app in Release and installs it in /Applications (or the folder named by TWINFRAME_APP_DIR).
# Needs XcodeGen (brew install xcodegen). When the system's xcodebuild cannot run, set XCODEBUILD to one that can.
set -euo pipefail
cd "$(dirname "$0")"
XB="${XCODEBUILD:-xcodebuild}"
DEST="${TWINFRAME_APP_DIR:-${DUPELIM_APP_DIR:-/Applications}}"
XCODEGEN="$(command -v xcodegen || true)"
[ -x "$XCODEGEN" ] || { echo "xcodegen is needed to build the app: brew install xcodegen" >&2; exit 1; }
"$XCODEGEN" generate --spec project.yml > /dev/null
mkdir -p build
if ! "$XB" -project Twinframe.xcodeproj -scheme Twinframe -configuration Release -derivedDataPath build build > build/install.log 2>&1; then
  grep -E "error:|BUILD FAILED" build/install.log | head -n 20
  exit 1
fi
APP="build/Build/Products/Release/Twinframe.app"
if [ ! -d "$APP" ]; then echo "the build produced no app"; exit 1; fi
for running in Twinframe DupEliminator; do
  if pgrep -x "$running" > /dev/null; then echo "$running is running: quit it first, then run this again"; exit 1; fi
done
rm -rf "$DEST/Twinframe.app"
ditto "$APP" "$DEST/Twinframe.app"
echo "installed $DEST/Twinframe.app"
if [ -d "$DEST/DupEliminator.app" ]; then
  echo "the app's earlier version, $DEST/DupEliminator.app, is still there: remove it when you no longer need it"
fi
