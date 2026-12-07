#!/bin/bash
# Installs the engine outside the repository, so that the app does not depend on this folder:
#   ~/Library/Application Support/Twinframe/engine/  bin/dupelim, dupelim/, .venv/, VERSION
# (or the DupEliminator folder of the app's earlier name, when that is the only one there)
# Run it again after changing the engine. It needs uv (brew install uv), and ffmpeg and chromaprint from Homebrew.
set -euo pipefail
cd "$(dirname "$0")"
SUPPORT="$HOME/Library/Application Support"
APPDIR="$SUPPORT/Twinframe"
if [ ! -e "$APPDIR" ] && [ -e "$SUPPORT/DupEliminator" ]; then APPDIR="$SUPPORT/DupEliminator"; fi
ENGINE="${DUPELIM_ENGINE_DIR:-$APPDIR/engine}"
UV="$(command -v uv || true)"
if [ ! -x "$UV" ]; then echo "uv is needed to install the engine: brew install uv" >&2; exit 1; fi
mkdir -p "$ENGINE/bin"
rsync -a --delete --exclude "__pycache__" dupelim "$ENGINE/"
cp pyproject.toml uv.lock "$ENGINE/"
(cd "$ENGINE" && "$UV" sync --frozen --extra ml --python 3.12 --quiet)
cat > "$ENGINE/bin/dupelim" <<'LAUNCH'
#!/bin/sh
# The engine's entry point. See docs/ENGINE_CONTROL.md in the repository.
HERE="$(cd "$(dirname "$0")/.." && pwd)"
export PYTHONPATH="$HERE"
exec "$HERE/.venv/bin/python" -W ignore -m dupelim.cli "$@"
LAUNCH
chmod +x "$ENGINE/bin/dupelim"
PYTHONPATH="$ENGINE" "$ENGINE/.venv/bin/python" -c "from dupelim.cli import VERSION; print(VERSION)" > "$ENGINE/VERSION"

# The picture model, once: from Meta's own address, checked against its known checksum.
MODELS="${DUPELIM_MODELS:-$APPDIR/models}"
MODEL="$MODELS/sscd_disc_mixup.torchscript.pt"
URL="$(PYTHONPATH="$ENGINE" "$ENGINE/.venv/bin/python" -c "from dupelim import config; print(config.MODEL_URL)")"
SUM="$(PYTHONPATH="$ENGINE" "$ENGINE/.venv/bin/python" -c "from dupelim import config; print(config.MODEL_SHA256)")"
if [ ! -s "$MODEL" ]; then
  mkdir -p "$MODELS"
  echo "downloading the picture model (99 MB) from $URL"
  curl -fL --progress-bar -o "$MODEL.part" "$URL"
  if [ "$(shasum -a 256 "$MODEL.part" | cut -d' ' -f1)" != "$SUM" ]; then
    rm -f "$MODEL.part"; echo "the downloaded model does not have the expected checksum; nothing installed" >&2; exit 1
  fi
  mv "$MODEL.part" "$MODEL"
fi
echo "engine $(cat "$ENGINE/VERSION") installed in $ENGINE"
"$ENGINE/bin/dupelim" doctor
