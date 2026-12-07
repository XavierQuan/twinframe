"""Feeds one file to ffmpeg from memory, so that the NAS sees a single sequential read.

The quick pass first relied on the system's file cache: one thread read the file sequentially while
ffmpeg read the same bytes from the cache. When memory is tight the cache is dropped and ffmpeg's own
reads go to the NAS. They are small, and for files whose sound and picture are stored apart they jump
back and forth, so a 3 GB file can take an hour instead of forty seconds.

Here the bytes stay in this process instead. One reader goes through the file in large blocks, hashes
it, and keeps a sliding window in memory. ffmpeg fetches from that window through a local HTTP server
that understands byte ranges. Requests outside the window (the index at the end of an MP4, for
example) are answered by direct reads of just those bytes.
"""
import bisect
import hashlib
import http.server
import os
import re
import secrets
import threading

BLOCK = 8 * 1024 * 1024
AHEAD = 128 * 1024 * 1024      # the reader stays at most this far ahead of ffmpeg
BEHIND = 160 * 1024 * 1024     # and keeps this much behind it, for files whose sound trails the picture
JUMP = 32 * 1024 * 1024        # a request this little ahead of the reader waits for it instead of reading directly
CHUNK = 1024 * 1024


class _Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):          # noqa: D102  (silence the per-request log)
        pass

    def do_GET(self):                      # noqa: N802
        fd = self.server.feeder
        fd.connections += 1
        parts = self.path.split("/")
        if len(parts) < 4 or parts[1] != fd.token:
            self.send_error(404)
            return
        who = parts[2]                      # which ffmpeg process is asking: "a" for sound, "v" for picture
        size = fd.size
        start, end = 0, size - 1
        m = re.match(r"bytes=(\d*)-(\d*)$", (self.headers.get("Range") or "").strip())
        if m and (m.group(1) or m.group(2)):
            if m.group(1):
                start = int(m.group(1))
                if m.group(2):
                    end = min(int(m.group(2)), size - 1)
            else:
                start = max(0, size - int(m.group(2)))
            if start >= size:
                self.send_response(416)
                self.send_header("Content-Range", f"bytes */{size}")
                self.send_header("Content-Length", "0")
                self.send_header("Connection", "close")
                self.end_headers()
                self.close_connection = True
                return
            self.send_response(206)
            self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
        else:
            self.send_response(200)
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Length", str(end - start + 1))
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True
        pos, chunk = start, 64 * 1024       # small at first: after a seek ffmpeg often wants one packet and seeks again
        try:
            while pos <= end:
                b = fd.read_at(pos, min(chunk, end - pos + 1), who)
                if not b:
                    break
                self.wfile.write(b)
                pos += len(b)
                chunk = min(CHUNK, chunk * 2)
        except OSError:                    # ffmpeg closed the connection to seek elsewhere, or the read failed
            pass


class _Server(http.server.ThreadingHTTPServer):
    daemon_threads = True
    request_queue_size = 64

    def handle_error(self, request, client_address):   # noqa: D102  (a dropped connection is not worth a traceback)
        pass


class Feeder:
    def __init__(self, path, consumers=()):
        self.path = path
        self.fd = os.open(path, os.O_RDONLY)             # for reads outside the window
        self.size = os.fstat(self.fd).st_size
        self.starts, self.datas = [], []                 # the window: consecutive blocks, by starting offset
        self.read_pos = 0                                # bytes read sequentially so far
        self.at = {who: 0 for who in consumers}          # where each ffmpeg process is reading inside the window
        self.low = 0                                     # the lowest of those positions: the window is kept around it
        self.direct_bytes = 0                            # bytes served by direct reads
        self.connections = 0                             # HTTP requests from ffmpeg: one per seek it makes
        self.sha = hashlib.sha256()
        self.digest = None
        self.err = None
        self.done = False                                # the reader has finished or failed
        self.draining = False
        self.stopped = False
        self.cond = threading.Condition()
        self.token = secrets.token_hex(8)
        self.server = _Server(("127.0.0.1", 0), _Handler)
        self.server.feeder = self
        self.reader = threading.Thread(target=self._read_loop, daemon=True)
        self.serving = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.2}, daemon=True)

    def url(self, who):
        ext = os.path.splitext(self.path)[1].lower()
        ext = ext if re.fullmatch(r"\.[a-z0-9]{1,5}", ext) else ""
        return f"http://127.0.0.1:{self.server.server_address[1]}/{self.token}/{who}/input{ext}"

    def _moved(self, who, pos):
        self.at[who] = pos
        self.low = min(self.at.values())
        self.cond.notify_all()

    def finish(self, who):
        """One ffmpeg process has ended: its position no longer holds the window back."""
        with self.cond:
            self.at.pop(who, None)
            if self.at:
                self.low = min(self.at.values())
            self.cond.notify_all()

    def start(self):
        self.reader.start()
        self.serving.start()

    def _read_loop(self):
        try:
            with open(self.path, "rb", buffering=0) as f:
                while True:
                    with self.cond:
                        while not self.stopped and not self.draining and self.read_pos - self.low > AHEAD:
                            self.cond.wait(0.5)
                        if self.stopped:
                            return
                    b = f.read(BLOCK)
                    if not b:
                        break
                    self.sha.update(b)
                    with self.cond:
                        if not self.draining:
                            self.starts.append(self.read_pos)
                            self.datas.append(b)
                            keep_from = self.low - BEHIND
                            n = 0
                            while n < len(self.starts) - 1 and self.starts[n] + len(self.datas[n]) <= keep_from:
                                n += 1
                            if n:
                                del self.starts[:n]
                                del self.datas[:n]
                        self.read_pos += len(b)
                        self.cond.notify_all()
            self.digest = self.sha.hexdigest()
        except OSError as e:
            self.err = f"read: {e}"
        finally:
            with self.cond:
                self.done = True
                self.cond.notify_all()

    def read_at(self, pos, n, who="a"):
        """Up to n bytes at pos for one ffmpeg process; empty at or beyond the end of the file."""
        if pos >= self.size:
            return b""
        with self.cond:
            while True:
                if self.starts and self.starts[0] <= pos < self.read_pos:
                    i = bisect.bisect_right(self.starts, pos) - 1
                    o = pos - self.starts[i]
                    out = self.datas[i][o:o + n]
                    self._moved(who, pos + len(out))
                    return out
                if self.read_pos <= pos <= self.read_pos + JUMP and not (self.done or self.draining or self.stopped):
                    self._moved(who, pos)                # lets the reader go on; it will be here shortly
                    self.cond.wait(1.0)
                    continue
                break
        b = os.pread(self.fd, min(n, self.size - pos), pos)
        self.direct_bytes += len(b)
        return b

    def drain(self):
        """ffmpeg has finished: let the reader hash the rest of the file without keeping it."""
        with self.cond:
            self.draining = True
            self.starts, self.datas = [], []
            self.cond.notify_all()

    def close(self):
        with self.cond:
            if self.stopped:
                return
            self.stopped = True
            self.starts, self.datas = [], []
            self.cond.notify_all()
        try:
            if self.serving.is_alive():
                self.server.shutdown()
            self.server.server_close()
        except Exception:  # noqa: BLE001
            pass
        try:
            os.close(self.fd)
        except OSError:
            pass
