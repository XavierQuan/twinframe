#!/bin/bash
# Generates the Xcode project and builds the app (Debug) into App/build, where the tests look for it.
# Set XCODEBUILD to another xcodebuild if the system one cannot run (see docs/BUILDING.md).
set -euo pipefail
REPO="$(cd "$(dirname "$0")/.." && pwd)"
XB="${XCODEBUILD:-xcodebuild}"
cd "$REPO"
xcodegen generate --spec App/project.yml > /dev/null
"$XB" -project App/Twinframe.xcodeproj -scheme Twinframe -configuration Debug -derivedDataPath App/build build 2>&1 \
  | grep -E "error:|BUILD (SUCCEEDED|FAILED)" | grep -v "Logging connection" || true
test -x App/build/Build/Products/Debug/Twinframe.app/Contents/MacOS/Twinframe
