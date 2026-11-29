#!/usr/bin/env python3
"""Throwaway dev server for the roc-signals profile report.

Stands in for the server the target runs (`TARGET profile --serve`): it
serves report/dist/ and answers the profile part of the report's API from a
fixture. It needs no access token. A bench fixture loads too, without the
live bench API (`POST /api/bench/runs`); test that against a real target
(`TARGET bench --serve`).

    python3 report/dev/serve.py [--fixture realistic] [--port 8765] [--latency-ms 0]

API (src/perf/profile_serve.zig is the real one):
    GET  /api/info                    {live, kind, target, reprofile_seconds}
    GET  /api/profile                 the document (roc-star-profile/0 or roc-star-bench/0)
    GET  /api/input?name=NAME         {name, size, show, hex, metrics:{..}, note}
    POST /api/profile {inputs:[..]}   a fresh profile of just those inputs
"""
import argparse, hashlib, json, os, random, sys, time, urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

HERE = os.path.dirname(os.path.abspath(__file__))
DIST = os.path.join(HERE, "..", "dist")
MIME = {".html": "text/html; charset=utf-8", ".mjs": "text/javascript", ".js": "text/javascript",
        ".wasm": "application/wasm", ".json": "application/json", ".css": "text/css", ".svg": "image/svg+xml"}

STATE = {"doc": None, "raw": b"", "latency": 0.0}


def fake_bytes(name, size):
    out = b""
    seed = name.encode()
    while len(out) < min(size, 4096):
        seed = hashlib.sha256(seed).digest()
        out += seed
    return out[: min(size, 4096)]


def fake_show(name, data):
    # What a target's `show` would print for the decoded value.
    rng = random.Random(name)
    def value(depth):
        k = rng.random()
        if depth > 2 or k < 0.3:
            return rng.choice(["null", "true", str(rng.randint(-999, 99999)), json.dumps("".join(rng.choice("abcxyzé ") for _ in range(rng.randint(0, 12))))])
        if k < 0.65:
            return "[" + ", ".join(value(depth + 1) for _ in range(rng.randint(0, 4))) + "]"
        return "{" + ", ".join(json.dumps("k%d" % i) + ": " + value(depth + 1) for i in range(rng.randint(0, 3))) + "}"
    return value(0)


def input_answer(name):
    doc = STATE["doc"]
    found = next((x for x in doc.get("inputs", []) if x["name"] == name), None)
    if found is None:
        return 404, {"error": "no input named " + name}
    data = fake_bytes(name, found.get("size", 0))
    metrics = {k: v for k, v in found.items() if isinstance(v, (int, float)) and not isinstance(v, bool) and k != "size"}
    note = "" if len(data) == found.get("size", 0) else "first %d of %d bytes" % (len(data), found["size"])
    return 200, {"name": name, "size": found.get("size", 0), "show": fake_show(name, data), "hex": data.hex(),
                 "metrics": metrics, "note": note}


def reprofile(names):
    doc = STATE["doc"]
    rng = random.Random(",".join(names))
    out = dict(doc)
    out["inputs"] = [x for x in doc.get("inputs", []) if x["name"] in names]
    share = max(0.02, len(out["inputs"]) / max(1, len(doc.get("inputs", [])) or 1))
    profiles = {}
    for k, p in doc["profiles"].items():
        ws = [[s, max(1, int(w * share * rng.uniform(0.3, 3)))] for s, w in p["weights"] if rng.random() < 0.6]
        q = dict(p)
        q["weights"] = ws
        q["total"] = sum(w for _, w in ws)
        profiles[k] = q
    out["profiles"] = profiles
    out["workload"] = dict(doc.get("workload", {}), inputs=len(out["inputs"]), source="re-profile of " + ", ".join(names))
    out["notes"] = ["Re-profiled %d input(s) on request: %s" % (len(names), ", ".join(names))] + doc.get("notes", [])
    out.pop("scaling", None)
    return out


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        sys.stderr.write("%s %s\n" % (self.command, self.path))

    def send(self, code, body, ctype="application/json"):
        if STATE["latency"]:
            time.sleep(STATE["latency"])
        if not isinstance(body, bytes):
            body = json.dumps(body, separators=(",", ":")).encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        url = urllib.parse.urlparse(self.path)
        q = urllib.parse.parse_qs(url.query)
        if url.path == "/api/profile":
            return self.send(200, STATE["raw"])
        if url.path == "/api/info":
            kind = "bench" if str(STATE["doc"].get("schema", "")).startswith("roc-star-bench/") else "profile"
            return self.send(200, {"live": True, "kind": kind, "target": STATE["doc"].get("target", ""), "reprofile_seconds": 1.5})
        if url.path == "/api/input":
            code, body = input_answer(q.get("name", [""])[0])
            return self.send(code, body)
        if url.path == "/api/bench/runs":
            return self.send(200, {"runs": []})
        path = "index.html" if url.path in ("/", "") else url.path.lstrip("/")
        full = os.path.normpath(os.path.join(DIST, path))
        if not full.startswith(os.path.normpath(DIST)) or not os.path.isfile(full):
            return self.send(404, b"not found", "text/plain")
        with open(full, "rb") as fh:
            self.send(200, fh.read(), MIME.get(os.path.splitext(full)[1], "application/octet-stream"))

    def do_POST(self):
        url = urllib.parse.urlparse(self.path)
        n = int(self.headers.get("Content-Length") or 0)
        try:
            req = json.loads(self.rfile.read(n) or b"{}")
        except ValueError:
            return self.send(400, {"error": "body is not JSON"})
        if url.path == "/api/profile":
            names = req.get("inputs") or []
            return self.send(200, reprofile(names))
        if url.path.startswith("/api/bench/"):
            return self.send(501, {"error": "serve.py has no live bench; use TARGET bench --serve"})
        return self.send(404, {"error": "unknown endpoint"})


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--fixture", default="realistic", help="name in report/dev/fixtures, or a path to a profile.json")
    ap.add_argument("--port", type=int, default=8765)
    ap.add_argument("--latency-ms", type=int, default=0)
    a = ap.parse_args()
    path = a.fixture if os.path.isfile(a.fixture) else os.path.join(HERE, "fixtures", a.fixture + ".json")
    with open(path, "rb") as fh:
        STATE["raw"] = fh.read()
    STATE["doc"] = json.loads(STATE["raw"])
    STATE["latency"] = a.latency_ms / 1000
    srv = ThreadingHTTPServer(("127.0.0.1", a.port), Handler)
    print("serving %s on http://127.0.0.1:%d/" % (path, a.port), flush=True)
    srv.serve_forever()


if __name__ == "__main__":
    main()
