#!/usr/bin/env python3
"""Copy the built report (report/dist) into the host as embedded assets.

    python3 report/dev/embed_assets.py            # from report/dist
    python3 report/dev/embed_assets.py --placeholder

Writes src/perf/assets/:
  *.gz          each served file, gzip -9 with no name or mtime, which the
                host serves as-is with `Content-Encoding: gzip`;
  STAMP         what was embedded ("placeholder" when nothing was).

`--placeholder` writes the tiny stand-ins the host builds with when the
report app has not been built (the Roc nightly it needs is not part of the
platform build): the server then answers the API and a page saying so.
"""
import argparse, gzip, hashlib, os, sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.normpath(os.path.join(HERE, "..", ".."))
DIST = os.path.join(ROOT, "report", "dist")
OUT = os.path.join(ROOT, "src", "perf", "assets")
FILES = ["index.html", "app.wasm", "runtime.mjs", "startup.mjs", "environment.mjs", "worker.mjs", "file-service.mjs", "handoffs.mjs"]

PLACEHOLDER_PAGE = b"""<!doctype html>
<html lang="en"><head><meta charset="utf-8"><title>roc-star report</title>
<style>body{font:15px/1.5 system-ui,sans-serif;max-width:46rem;margin:3rem auto;padding:0 1rem}code{font:13px ui-monospace,monospace}</style></head>
<body><h1>roc-star report</h1>
<p>The report app is not embedded in this platform build. The target is
still answering its local report API.</p>
<p>To embed the app, build it with <code>report/build.sh --embed</code> and rebuild the host.</p>
</body></html>
"""

def gz(data):
    return gzip.compress(data, 9, mtime=0)


def write(name, data):
    path = os.path.join(OUT, name)
    with open(path, "wb") as fh:
        fh.write(data)
    return len(data)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--placeholder", action="store_true")
    ap.add_argument("--dist", default=DIST)
    a = ap.parse_args()
    os.makedirs(OUT, exist_ok=True)
    if a.placeholder:
        write("index.html.gz", gz(PLACEHOLDER_PAGE))
        for f in FILES[1:]:
            write(f + ".gz", gz(b""))
        write("STAMP", b"placeholder: the report app is not embedded (report/build.sh --embed)\n")
        print("wrote placeholders to", OUT)
        return
    total = 0
    digest = hashlib.sha256()
    for f in FILES:
        with open(os.path.join(a.dist, f), "rb") as fh:
            data = fh.read()
        digest.update(data)
        n = write(f + ".gz", gz(data))
        total += n
        print("%-16s %9d -> %8d bytes gzipped" % (f, len(data), n))
    write("STAMP", ("report app %s\n" % digest.hexdigest()[:16]).encode())
    print("total %d bytes gzipped" % total)


if __name__ == "__main__":
    sys.exit(main())
