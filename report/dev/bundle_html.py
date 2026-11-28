#!/usr/bin/env python3
"""Collapse the built report and one profile into a single self-contained HTML
file, for CI artifacts and sharing where no target is running.

    python3 report/dev/bundle_html.py PROFILE.json OUT.html [--dist report/dist]

The wasm is inlined as base64 and the runtime modules as text; a bootstrap
turns them into blob: URLs (rewriting the runtime's relative imports) and
mounts the app with a `fetch` that answers GET /api/profile from the embedded
JSON. Every other API call answers 503, which the report shows as "the
target is not running".
"""
import argparse, base64, gzip, json, os

ap = argparse.ArgumentParser()
ap.add_argument("profile")
ap.add_argument("out")
ap.add_argument("--gzip", action="store_true", help="inline gzip'd wasm and modules, inflated in the page by DecompressionStream")
ap.add_argument("--dist", default=os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "dist"))
a = ap.parse_args()

def read(name, mode="r"):
    with open(os.path.join(a.dist, name), mode) as fh:
        return fh.read()

page = read("index.html")
mods = {k: read(k + ".mjs") for k in ("runtime", "startup", "environment", "worker")}
raw_wasm = read("app.wasm", "rb")
if a.gzip:
    wasm = base64.b64encode(gzip.compress(raw_wasm, 9, mtime=0)).decode()
    mods_text = base64.b64encode(gzip.compress(json.dumps(mods).encode(), 9, mtime=0)).decode()
else:
    wasm = base64.b64encode(raw_wasm).decode()
    mods_text = json.dumps(mods)
with open(a.profile) as fh:
    profile = fh.read()

def script_safe(text):
    # JSON or JS text inside <script>: only "</" can end the element early.
    return text.replace("</", "<\\/")

boot = """
<script type="application/octet-stream" id="report-modules" data-gzip="%s">%s</script>
<script type="application/octet-stream" id="report-wasm">%s</script>
<script type="application/json" id="report-profile">%s</script>
<script type="module">
  const t0 = performance.now();
  window.__reportTimings = { start: t0 };
  const text = (id) => document.getElementById(id).textContent;
  const gz = document.getElementById("report-modules").dataset.gzip === "1";
  const unb64 = (s) => { const bin = atob(s.trim()); const out = new Uint8Array(bin.length); for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i); return out; };
  const inflate = async (bytes) => new Uint8Array(await new Response(new Blob([bytes]).stream().pipeThrough(new DecompressionStream("gzip"))).arrayBuffer());
  const mods = JSON.parse(gz ? new TextDecoder().decode(await inflate(unb64(text("report-modules")))) : text("report-modules"));
  const blob = (code, type = "text/javascript") => URL.createObjectURL(new Blob([code], { type }));
  const startup = blob(mods.startup), environment = blob(mods.environment);
  const link = (src) => src.replaceAll('"./startup.mjs"', JSON.stringify(startup)).replaceAll('"./environment.mjs"', JSON.stringify(environment));
  const runtime = blob(link(mods.runtime)), workerUrl = blob(link(mods.worker));
  const bytes = gz ? await inflate(unb64(text("report-wasm"))) : unb64(text("report-wasm"));
  const wasmUrl = blob(bytes, "application/wasm");
  const profile = text("report-profile");
  const offline = async (input, init = {}) => {
    const url = new URL(typeof input === "string" ? input : input.url, location.href);
    if (url.pathname.endsWith("/api/profile") && (init.method ?? "GET") === "GET")
      return new Response(profile, { status: 200, headers: { "content-type": "application/json" } });
    return new Response(JSON.stringify({ error: "This is a saved report: the target is not running." }), { status: 503, headers: { "content-type": "application/json" } });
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
""" % ("1" if a.gzip else "0", script_safe(mods_text), wasm, script_safe(profile))

start = page.index('<script type="module">')
end = page.index("</script>", start) + len("</script>")
out = page[:start] + boot + page[end:]
with open(a.out, "w") as fh:
    fh.write(out)
print("%s: %d bytes (wasm %d as base64, profile %d)" % (a.out, len(out.encode()), len(wasm), len(profile)))
