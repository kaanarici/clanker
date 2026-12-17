"""Slow local pages for the load-wait probe. Page A is one full-window link to page B. Page B answers after
150 ms, and its image arrives 700 ms after that, so the page paints in two steps.

Usage: python3 server.py [port]
"""
import struct, sys, time, zlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlparse

PAGE_DELAY, IMAGE_DELAY = 0.15, 0.7


def png(w, h, rgb):
    raw = b"".join(b"\0" + bytes(rgb) * w for _ in range(h))
    chunk = lambda t, d: struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d))
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b"")


IMAGE = png(480, 240, (230, 30, 140))
PAGE_A = """<!doctype html><title>loadwait A {n}</title><body style="margin:0;background:#dde">
<a href="/b?n={n}" style="position:fixed;inset:0;display:block;font:bold 64px system-ui;color:#225;text-decoration:none;padding:40px">A {n}</a>"""
PAGE_B = """<!doctype html><title>loadwait B {n}</title><body style="margin:0;background:#fff;font:bold 64px system-ui;color:#063;padding:40px">
B {n}<br><img src="/img?n={n}" width=480 height=240></body>"""


class H(BaseHTTPRequestHandler):
    def do_GET(self):
        u = urlparse(self.path)
        n = int(parse_qs(u.query).get("n", ["0"])[0])
        if u.path == "/a":
            body, kind = PAGE_A.format(n=n).encode(), "text/html"
        elif u.path == "/b":
            time.sleep(PAGE_DELAY)
            body, kind = PAGE_B.format(n=n).encode(), "text/html"
        elif u.path == "/img":
            time.sleep(IMAGE_DELAY)
            body, kind = IMAGE, "image/png"
        else:
            return self.send_error(404)
        self.send_response(200)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *a):
        pass


ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1]) if len(sys.argv) > 1 else 8765), H).serve_forever()
