"""Paths and tunables shared by the workbench."""
import ctypes.util
import os
import pathlib
import shutil

VERSION = "0.3.0"

def _app_folder():
    """~/Library/Application Support/Twinframe, or the folder of the app's earlier name when only that one exists
    (the app makes the same choice, see App/Twinframe/App/AppFolder.swift)."""
    base = os.path.expanduser("~/Library/Application Support")
    current, legacy = os.path.join(base, "Twinframe"), os.path.join(base, "DupEliminator")
    return legacy if not os.path.exists(current) and os.path.exists(legacy) else current


APP_FOLDER = _app_folder()
DATA_DIR = pathlib.Path(os.environ.get("DUPELIM_DATA", APP_FOLDER))
DB_PATH = DATA_DIR / "library.sqlite"
FRAMES_DIR = DATA_DIR / "frames"
LOG_DIR = DATA_DIR / "logs"
STOP_FILE = DATA_DIR / "STOP"
MODELS_DIR = pathlib.Path(os.environ.get("DUPELIM_MODELS", os.path.join(APP_FOLDER, "models")))

# Homebrew puts its programs in /opt/homebrew on Apple silicon and in /usr/local on Intel Macs.
BREW_PREFIXES = ("/opt/homebrew", "/usr/local")


def _program(name, variable):
    if os.environ.get(variable):
        return os.environ[variable]
    found = shutil.which(name)
    if found:
        return found
    for prefix in BREW_PREFIXES:
        if os.access(f"{prefix}/bin/{name}", os.X_OK):
            return f"{prefix}/bin/{name}"
    return f"{BREW_PREFIXES[0]}/bin/{name}"       # reported as missing by `dupelim doctor`


def _library(name, variable):
    if os.environ.get(variable):
        return os.environ[variable]
    for prefix in BREW_PREFIXES:
        if os.path.exists(f"{prefix}/lib/lib{name}.dylib"):
            return f"{prefix}/lib/lib{name}.dylib"
    return ctypes.util.find_library(name) or f"{BREW_PREFIXES[0]}/lib/lib{name}.dylib"


FFMPEG = _program("ffmpeg", "DUPELIM_FFMPEG")
FFPROBE = _program("ffprobe", "DUPELIM_FFPROBE")
CHROMAPRINT_LIB = _library("chromaprint", "DUPELIM_CHROMAPRINT")

# The picture model (SSCD, by Meta AI Research): downloaded by lab/install.sh from Meta's own address, never shipped here.
MODEL_URL = "https://dl.fbaipublicfiles.com/sscd-copy-detection/sscd_disc_mixup.torchscript.pt"
MODEL_SHA256 = "9f26bd4c848cc19b73d2ae92eea6e04886f61a7b764ceb7a13aeee62e6a6db56"

VIDEO_EXTS = {
    ".mp4", ".mkv", ".avi", ".wmv", ".mov", ".m4v", ".ts", ".flv", ".webm", ".rmvb", ".rm", ".mpg", ".mpeg",
    ".m2ts", ".vob", ".3gp", ".asf", ".f4v", ".divx", ".ogv", ".mts",
}

# Quick pass
FRAME_LONG_SIDE = 288        # stored keyframe thumbnails: long side in pixels, aspect preserved
FRAME_MIN_SPACING = 4.0      # seconds between stored keyframes
JPEG_QUALITY = 80
AUDIO_RATE = 11025           # Chromaprint's native rate
SPEED_FAST = 25 / 24         # variant fingerprints: content sped up or slowed down by the PAL ratio
SPEED_SLOW = 24 / 25
PREFETCH_BLOCK = 8 * 1024 * 1024
STALL_SECONDS = 300
MIN_FREE_BYTES = 20 * 1024 ** 3

# Chromaprint: one 32-bit item per 1365 samples at 11025 Hz
AUDIO_ITEM_SECONDS = 1365 / 11025
