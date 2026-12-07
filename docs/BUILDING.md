# Building and installing

Twinframe has two parts, installed separately:

- the **engine** (`lab/`, Python), which reads the videos and writes a SQLite database;
- the **app** (`App/`, SwiftUI), which shows what the engine found, starts and stops scans, and moves the files you choose to remove.

## Requirements

- macOS 15 or later. Apple silicon is what it was built and tested on; Intel Macs should work but have not been tried.
- 16 GB of memory is comfortable. The matcher's full pass on a library of many thousands of videos used up to 10 GB.
- Xcode 16 or later, and [Homebrew](https://brew.sh) with:

```bash
brew install ffmpeg chromaprint uv xcodegen
```

## Engine

```bash
lab/install.sh
```

This copies the engine to `~/Library/Application Support/Twinframe/engine` with its own Python environment, downloads the picture model (SSCD, 99 MB) from Meta's own address and checks it against its known checksum, and runs the engine's self-check (`dupelim doctor`). Run it again after changing the engine, while no scan runs.

## App

```bash
App/install.sh
```

This generates the Xcode project with XcodeGen, builds the Release configuration and copies `Twinframe.app` to `/Applications`. Quit the app first. The app is signed ad hoc for your own Mac; it is not notarized.

### When `xcodebuild` refuses to run

On a Mac where Xcode's first-launch step was never completed, `xcodebuild -checkFirstLaunchStatus` returns 69 and builds fail. The fix needs an administrator password once:

```bash
sudo xcodebuild -runFirstLaunch
```

Until then, a copy of `xcodebuild` that loads Xcode's private frameworks from a folder of your own works. Both install scripts and `tests/build.sh` use the program named by `XCODEBUILD` when it is set:

```bash
W="$HOME/Library/Developer/xcodebuild-wrapper"
mkdir -p "$W/xb"
pkgutil --expand-full /Applications/Xcode.app/Contents/Resources/Packages/XcodeSystemResources.pkg "$W/xsr-full"
mkdir -p "$W/xcode-frameworks" && mv "$W/xsr-full/Payload/Library/Developer/PrivateFrameworks/"* "$W/xcode-frameworks/" && rm -rf "$W/xsr-full"
cp /Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild "$W/xb/xcodebuild"
codesign --remove-signature "$W/xb/xcodebuild" && codesign -s - "$W/xb/xcodebuild"
NESTED=$(find "$W/xcode-frameworks" -type d -name Frameworks -maxdepth 5 | tr '\n' ':')
cat > "$W/xb/xcodebuild.sh" <<EOF
#!/bin/sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
export DYLD_LIBRARY_PATH=/Applications/Xcode.app/Contents/Frameworks
export DYLD_FRAMEWORK_PATH="$W/xcode-frameworks:${NESTED}/Applications/Xcode.app/Contents/SharedFrameworks:/Applications/Xcode.app/Contents/Frameworks"
exec "$W/xb/xcodebuild" "\$@"
EOF
chmod +x "$W/xb/xcodebuild.sh"
```

```bash
XCODEBUILD="$HOME/Library/Developer/xcodebuild-wrapper/xb/xcodebuild.sh" App/install.sh
```

The build prints "Logging connection interrupted" a few times and still succeeds. Make the wrapper again after an Xcode update.

## Where things are

| | |
|---|---|
| App | `/Applications/Twinframe.app` |
| Engine | `~/Library/Application Support/Twinframe/engine` |
| Database, thumbnails, logs, model | `~/Library/Application Support/Twinframe` |
| Preview clips for the player | `~/Library/Caches/Twinframe/previews` |
| Quarantine | `.twinframe-quarantine` inside the library folder |

On a Mac that ran the app under its earlier name, DupEliminator, and has only that folder in Application Support, the app and the engine keep using `~/Library/Application Support/DupEliminator`. Nothing is moved.

To remove Twinframe: delete the app, `~/Library/Application Support/Twinframe` (its thumbnails can take tens of gigabytes) and `~/Library/Caches/Twinframe`. Empty or delete the quarantine folder in your library first if anything is still in it.
