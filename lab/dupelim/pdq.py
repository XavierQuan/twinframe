"""PDQ-style perceptual hash in numpy: 256 bits per image plus a quality score.

Follows the published algorithm (64x64 luminance, 16x16 DCT without the DC term, median threshold,
gradient-based quality). Hashes are only compared with other hashes made here, so exact agreement
with the reference implementation is not required.
"""
import numpy as np

_DCT = None


def _dct_matrix():
    global _DCT
    if _DCT is None:
        n = 64
        i = np.arange(1, 17, dtype=np.float64)[:, None]
        j = np.arange(n, dtype=np.float64)[None, :]
        _DCT = (np.sqrt(2.0 / n) * np.cos((np.pi / (2 * n)) * i * (2 * j + 1))).astype(np.float32)
    return _DCT


def pdq_batch(gray64: np.ndarray):
    """gray64: (N, 64, 64) uint8. Returns (hashes (N, 32) uint8, quality (N,) uint8)."""
    if len(gray64) == 0:
        return np.zeros((0, 32), dtype=np.uint8), np.zeros(0, dtype=np.uint8)
    g = gray64.astype(np.float32)
    d = _dct_matrix()
    coef = np.einsum("ij,njk,lk->nil", d, g, d).reshape(len(g), 256)
    med = np.median(coef, axis=1, keepdims=True)
    hashes = np.packbits(coef > med, axis=1)
    grad = np.abs(np.diff(g, axis=2)).sum(axis=(1, 2)) + np.abs(np.diff(g, axis=1)).sum(axis=(1, 2))
    quality = np.clip(grad * (100.0 / 255.0) / 90.0, 0, 100).astype(np.uint8)
    return hashes, quality


_POP8 = np.array([bin(i).count("1") for i in range(256)], dtype=np.uint8)


def hamming(a: np.ndarray, b: np.ndarray) -> np.ndarray:
    """Pairwise Hamming distance between (N, 32) and (M, 32) uint8 hash arrays, as an (N, M) uint16 array."""
    x = np.bitwise_xor(a[:, None, :], b[None, :, :])
    return _POP8[x].sum(axis=2, dtype=np.uint16)
