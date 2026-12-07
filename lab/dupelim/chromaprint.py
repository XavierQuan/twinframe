"""Minimal ctypes binding for libchromaprint: feed 16-bit mono PCM, get the raw 32-bit fingerprint."""
import ctypes

import numpy as np

from . import config

_lib = None
ALGORITHM_DEFAULT = 1  # CHROMAPRINT_ALGORITHM_TEST2


def _load():
    global _lib
    if _lib is None:
        lib = ctypes.CDLL(config.CHROMAPRINT_LIB)
        lib.chromaprint_new.restype = ctypes.c_void_p
        lib.chromaprint_new.argtypes = [ctypes.c_int]
        lib.chromaprint_free.argtypes = [ctypes.c_void_p]
        lib.chromaprint_start.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.c_int]
        lib.chromaprint_start.restype = ctypes.c_int
        lib.chromaprint_feed.argtypes = [ctypes.c_void_p, ctypes.c_void_p, ctypes.c_int]
        lib.chromaprint_feed.restype = ctypes.c_int
        lib.chromaprint_finish.argtypes = [ctypes.c_void_p]
        lib.chromaprint_finish.restype = ctypes.c_int
        lib.chromaprint_get_raw_fingerprint.argtypes = [
            ctypes.c_void_p, ctypes.POINTER(ctypes.POINTER(ctypes.c_uint32)), ctypes.POINTER(ctypes.c_int)]
        lib.chromaprint_get_raw_fingerprint.restype = ctypes.c_int
        lib.chromaprint_dealloc.argtypes = [ctypes.c_void_p]
        _lib = lib
    return _lib


class Fingerprinter:
    """One Chromaprint context. `declared_rate` may differ from the true rate to emulate a speed change."""

    def __init__(self, declared_rate):
        self.lib = _load()
        self.ctx = self.lib.chromaprint_new(ALGORITHM_DEFAULT)
        if not self.ctx or not self.lib.chromaprint_start(self.ctx, int(declared_rate), 1):
            raise RuntimeError("chromaprint_start failed")
        self.samples = 0

    def feed(self, pcm: bytes):
        n = len(pcm) // 2
        if n:
            if not self.lib.chromaprint_feed(self.ctx, pcm, n):
                raise RuntimeError("chromaprint_feed failed")
            self.samples += n

    def finish(self) -> np.ndarray:
        out = np.zeros(0, dtype=np.uint32)
        try:
            if self.samples and self.lib.chromaprint_finish(self.ctx):
                ptr = ctypes.POINTER(ctypes.c_uint32)()
                size = ctypes.c_int(0)
                if self.lib.chromaprint_get_raw_fingerprint(self.ctx, ctypes.byref(ptr), ctypes.byref(size)) and size.value > 0:
                    out = np.ctypeslib.as_array(ptr, shape=(size.value,)).astype(np.uint32, copy=True)
                    self.lib.chromaprint_dealloc(ptr)
        finally:
            self.lib.chromaprint_free(self.ctx)
            self.ctx = None
        return out
