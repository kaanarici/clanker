"""A scripted model on this machine: it does what a plan says, one step an answer, and notes what it was told."""
import json, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


class Script:
    """`plans` maps words of a request to steps. A step is (tool, arguments), or a function that finds them out when it
    is due, and may give None to end there."""

    def __init__(self, plans):
        self.plans, self.log = plans, []   # (time, what the model was asked or told)
        script = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *a): pass
            def do_GET(self): self.send_response(200); self.end_headers(); self.wfile.write(b"{}")
            def do_POST(self):
                delta = script.answer(json.loads(self.rfile.read(int(self.headers["Content-Length"])))["messages"])
                try:
                    self.send_response(200); self.send_header("Content-Type", "text/event-stream"); self.end_headers()
                    for part in ({"choices": [{"delta": delta}]}, {"choices": [{"delta": {}, "finish_reason": "stop"}]}, None):
                        self.wfile.write(b"data: " + (json.dumps(part).encode() if part else b"[DONE]") + b"\n\n")
                except OSError: pass   # stopped by Esc, it no longer listens

        threading.Thread(target=ThreadingHTTPServer(("127.0.0.1", 8977), Handler).serve_forever, daemon=True).start()

    def note(self, what): self.log.append((time.time(), what))
    def seen(self, at, what): return any(what in w for _, w in self.log[at:])

    def answer(self, messages):
        def words(m): return m["content"] if isinstance(m.get("content"), str) else " ".join(p.get("text", "") for p in m.get("content") or [])
        start = max((i for i, m in enumerate(messages) if m["role"] == "user" and any(k in words(m).lower() for k in self.plans)), default=None)
        if start is None:
            self.note("unmatched")
            return {"content": "OK"}
        steps = next(s for k, s in self.plans.items() if k in words(messages[start]).lower())
        answers = [words(m) for m in messages[start:] if m["role"] == "tool"]
        self.note(f"answer {answers[-1]}" if answers else "request")
        step = steps[len(answers)] if len(answers) < len(steps) else None
        if callable(step): step = step()
        if not step: self.note("end"); return {"content": "OK"}
        tool, args = step
        self.note(f"asks {tool} {args.get('review', '')}")
        return {"tool_calls": [{"index": 0, "id": f"c{time.time_ns()}", "type": "function", "function": {"name": tool, "arguments": json.dumps(args)}}]}
