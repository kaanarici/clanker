"""Driver NDJSON client, independent page oracle, and macOS read-back helpers for the real-app bench."""
import ctypes, ctypes.util, json, os, queue, subprocess, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

BUILTIN = (0.0, 0.0, 1800.0, 1169.0)  # display 1, the laptop panel (CGDisplayIsBuiltin), global points


class Driver:
    def __init__(self, binary, *, attended=False):
        env = dict(os.environ, COMPUTAH_SHARED_DAEMON="0")
        env.pop("COMPUTAH_DISCLAIM", None)
        args = [binary, "--no-shared-daemon"]
        if attended:
            args.append("--attended")
        self.p = subprocess.Popen(args, env=env,
                                  stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                  stderr=subprocess.DEVNULL, text=True, bufsize=1)
        self.n = 0

    def call(self, method, params=None, timeout=30):
        self.n += 1
        rid = f"r{self.n}"
        self.p.stdin.write(json.dumps({"request_id": rid, "method": method, "params": params or {}}) + "\n")
        self.p.stdin.flush()
        while True:
            line = self.p.stdout.readline()
            if not line:
                raise RuntimeError("driver exited")
            msg = json.loads(line)
            if msg.get("type") == "result" and msg.get("request_id") == rid:
                if not msg["ok"]:
                    raise RuntimeError(f"{method}: {msg['error']}")
                return msg["result"]
            if msg.get("type") == "protocol_error":
                raise RuntimeError(f"{method}: protocol_error {msg}")

    def close(self):
        try:
            self.call("shutdown", timeout=5)
        except Exception:
            pass
        try:
            self.p.wait(5)
        except Exception:
            self.p.kill()


class Page:
    """Local HTTP oracle: the test page posts DOM events here and answers state requests. Never sees the driver."""

    def __init__(self, port=47311):
        self.events, self.cmds, self.states = [], queue.Queue(), {}
        self.lock, self.cv, self.seq = threading.Lock(), threading.Condition(), 0
        page = self

        class H(BaseHTTPRequestHandler):
            def log_message(self, *a):
                pass

            def _hdr(self, code=200):
                self.send_response(code)
                self.send_header("Access-Control-Allow-Origin", "*")
                self.send_header("Content-Type", "application/json")
                self.end_headers()

            def do_GET(self):
                if self.path == "/cmd":
                    try:
                        cmd = page.cmds.get(timeout=20)
                    except queue.Empty:
                        cmd = {"op": "noop", "seq": -1}
                    self._hdr()
                    self.wfile.write(json.dumps(cmd).encode())
                else:
                    self._hdr(404)

            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])) or b"{}")
                body["t"] = time.monotonic()
                with page.cv:
                    if self.path == "/ev":
                        page.events.append(body)
                    elif self.path == "/state":
                        page.states[body.get("seq")] = body
                    page.cv.notify_all()
                self._hdr()
                self.wfile.write(b"{}")

        self.srv = ThreadingHTTPServer(("127.0.0.1", port), H)
        self.url = f"http://127.0.0.1:{self.srv.server_address[1]}"
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()

    def command(self, op="state", timeout=10, **kw):
        with self.cv:
            self.seq += 1
            seq = self.seq
        self.cmds.put({"op": op, "seq": seq, **kw})
        with self.cv:
            if not self.cv.wait_for(lambda: seq in self.states, timeout):
                raise RuntimeError(f"page did not answer {op}")
            return self.states.pop(seq)

    def mark(self):
        with self.cv:
            return len(self.events)

    def wait_events(self, since, pred, timeout):
        """Wait until pred(events since mark) is truthy; returns (result, events)."""
        deadline = time.monotonic() + timeout
        with self.cv:
            while True:
                evs = self.events[since:]
                r = pred(evs)
                if r or time.monotonic() >= deadline:
                    return r, evs
                self.cv.wait(max(0.0, deadline - time.monotonic()))


def osa(script, timeout=20):
    r = subprocess.run(["osascript", "-e", script], capture_output=True, text=True, timeout=timeout)
    if r.returncode:
        raise RuntimeError(f"osascript: {r.stderr.strip()}")
    return r.stdout.rstrip("\n")


def frontmost():
    """Frontmost app (name, pid) via System Events, independent of the driver."""
    out = osa('tell application "System Events" to set p to first application process whose frontmost is true\n'
              'tell application "System Events" to return (name of p) & "|" & (unix id of p)')
    name, pid = out.rsplit("|", 1)
    return name, int(pid)


_cg = ctypes.CDLL(ctypes.util.find_library("CoreGraphics"))
_cg.CGEventCreate.restype = ctypes.c_void_p
_cg.CGEventCreate.argtypes = [ctypes.c_void_p]


class _Pt(ctypes.Structure):
    _fields_ = [("x", ctypes.c_double), ("y", ctypes.c_double)]


_cg.CGEventGetLocation.restype = _Pt
_cg.CGEventGetLocation.argtypes = [ctypes.c_void_p]
_cg.CGWarpMouseCursorPosition.argtypes = [_Pt]
_cf = ctypes.CDLL(ctypes.util.find_library("CoreFoundation"))
_cf.CFRelease.argtypes = [ctypes.c_void_p]


def cursor():
    ev = _cg.CGEventCreate(None)
    p = _cg.CGEventGetLocation(ev)
    _cf.CFRelease(ev)
    return (p.x, p.y)


def warp(pt):
    _cg.CGWarpMouseCursorPosition(_Pt(*pt))
    _cg.CGAssociateMouseAndMouseCursorPosition(1)


def on_builtin(b):
    x, y, w, h = BUILTIN
    return b["x"] >= x and b["y"] >= y and b["x"] + b["width"] <= x + w and b["y"] + b["height"] <= y + h
