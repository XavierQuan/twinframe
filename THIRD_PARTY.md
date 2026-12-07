# Third-party software

Twinframe's own code is under the MIT licence (see `LICENSE`). It uses the following, none of which is included in this repository: each is installed on your Mac by Homebrew, by `uv` from the Python Package Index, by Swift Package Manager, or downloaded by `lab/install.sh` from its publisher.

| What | Used for | Licence | Comes from |
|---|---|---|---|
| [FFmpeg](https://ffmpeg.org) (`ffmpeg`, `ffprobe`) | Reading and decoding videos, making preview clips | LGPL 2.1 or later; GPL for builds with GPL parts, such as Homebrew's | Homebrew |
| [Chromaprint](https://acoustid.org/chromaprint) (`libchromaprint`) | Sound fingerprints | LGPL 2.1 or later | Homebrew |
| [PyTorch](https://pytorch.org), torchvision | Running the picture model | BSD-3-Clause | PyPI |
| [NumPy](https://numpy.org) | Everything numeric in the engine | BSD-3-Clause | PyPI |
| [Pillow](https://python-pillow.org) | Thumbnails, test videos | MIT-CMU (HPND) | PyPI |
| [GRDB.swift](https://github.com/groue/GRDB.swift) | The app's SQLite access | MIT | Swift Package Manager |
| [SSCD](https://github.com/facebookresearch/sscd-copy-detection) model `sscd_disc_mixup` (Meta AI Research) | Picture embeddings for copy detection | The code is MIT. The repository states no licence for the trained weights | Downloaded by `lab/install.sh` from Meta's address, checked against its SHA-256 |

The perceptual picture hash follows the published PDQ algorithm (Meta, BSD licence) but is written anew in NumPy in `lab/dupelim/pdq.py`; no PDQ code is included.

Because the SSCD weights carry no stated licence, they are not redistributed here: each user downloads them from their publisher.
