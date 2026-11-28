#!/usr/bin/env python3
"""Copy the built report (report/dist) into the host as embedded assets.

    python3 report/dev/embed_assets.py            # from report/dist
    python3 report/dev/embed_assets.py --placeholder

Writes src/perf/assets/:
  *.gz          each served file, gzip -9 with no name or mtime, which the
                host serves as-is with `Content-Encoding: gzip`;
  offline.html  the shell of the saved single-file report: index.html with
                the module script replaced by a bootstrap that inflates the
                app from base64 script elements. The host fills the
                `<!--roc-star:FILE-->` markers with the base64 of its own
                embedded .gz assets and `<!--roc-star:profile-->` with the
                profile JSON, so the binary carries the app once;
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
FILES = ["index.html", "app.wasm", "runtime.mjs", "startup.mjs", "environment.mjs", "worker.mjs"]
MODULES = ["runtime", "startup", "environment", "worker"]

PLACEHOLDER_PAGE = b"""<!doctype html>
<html lang="en"><head><meta charset="utf-8"><title>roc-star profile</title>
<style>body{font:15px/1.5 system-ui,sans-serif;max-width:46rem;margin:3rem auto;padding:0 1rem}code{font:13px ui-monospace,monospace}</style></head>
<body><h1>roc-star profile</h1>
<p>The report app is not embedded in this platform build. The target is
still answering: the profile is at <a href="/api/profile"><code>/api/profile</code></a>.</p>
<p>To embed the app, build it with <code>report/build.sh --embed</code> and rebuild the host.</p>
</body></html>
"""

BOOT = """
<script type="application/octet-stream" id="gz-runtime"><!--roc-star:runtime.mjs--></script>
<script type="application/octet-stream" id="gz-startup"><!--roc-star:startup.mjs--></script>
<script type="application/octet-stream" id="gz-environment"><!--roc-star:environment.mjs--></script>
<script type="application/octet-stream" id="gz-worker"><!--roc-star:worker.mjs--></script>
<script type="application/octet-stream" id="gz-wasm"><!--roc-star:app.wasm--></script>
<script type="application/json" id="report-profile"><!--roc-star:profile--></script>
<script type="module">
  const t0 = performance.now();
  window.__reportTimings = { start: t0 };
  const text = (id) => document.getElementById(id).textContent;
  const unb64 = (s) => { const bin = atob(s.trim()); const out = new Uint8Array(bin.length); for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i); return out; };
  const inflate = async (id) => new Uint8Array(await new Response(new Blob([unb64(text(id))]).stream().pipeThrough(new DecompressionStream("gzip"))).arrayBuffer());
  const utf8 = async (id) => new TextDecoder().decode(await inflate(id));
  const [runtimeSrc, startupSrc, environmentSrc, workerSrc, wasm] = await Promise.all([utf8("gz-runtime"), utf8("gz-startup"), utf8("gz-environment"), utf8("gz-worker"), inflate("gz-wasm")]);
  const blob = (code, type = "text/javascript") => URL.createObjectURL(new Blob([code], { type }));
  const startup = blob(startupSrc), environment = blob(environmentSrc);
  const link = (src) => src.replaceAll('"./startup.mjs"', JSON.stringify(startup)).replaceAll('"./environment.mjs"', JSON.stringify(environment));
  const runtime = blob(link(runtimeSrc)), workerUrl = blob(link(workerSrc));
  const wasmUrl = blob(wasm, "application/wasm");
  const profile = text("report-profile");
  // A saved report: GET /api/profile answers from the page; everything that
  // needs the running target answers 503, which the app shows as offline.
  const offline = async (input, init = {}) => {
    const url = new URL(typeof input === "string" ? input : input.url, location.href);
    if (url.pathname.endsWith("/api/profile") && (init.method ?? "GET") === "GET")
      return new Response(profile, { status: 200, headers: { "content-type": "application/json" } });
    return new Response(JSON.stringify({ error: "This is a saved report: the target is not running.", offline: true }), { status: 503, headers: { "content-type": "application/json" } });
  };
  window.__reportTimings.unpacked = performance.now() - t0;
  const { mountRocEngineApp } = await import(runtime);
  await mountRocEngineApp({
    wasmUrl, workerUrl, fetch: offline, workers: "inline",
    root: document.getElementById("app"),
    onFault: (fault) => { console.error(`${fault.class}: ${fault.message}`); window.__reportFault = fault; },
  });
  window.__reportTimings.mounted = performance.now() - t0;
</script>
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
        write("offline.html", b"")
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
    with open(os.path.join(a.dist, "index.html")) as fh:
        page = fh.read()
    start = page.index('<script type="module">')
    end = page.index("</script>", start) + len("</script>")
    shell = page[:start] + BOOT + page[end:]
    write("offline.html", shell.encode())
    write("STAMP", ("report app %s\n" % digest.hexdigest()[:16]).encode())
    print("total %d bytes gzipped; offline shell %d bytes" % (total, len(shell.encode())))


if __name__ == "__main__":
    sys.exit(main())
