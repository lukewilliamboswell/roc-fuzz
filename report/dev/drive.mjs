// Drive the report in headless Chrome over the DevTools protocol: load a
// URL, run a list of steps (click, hover, wait, eval, shot), print console
// messages, timings and step results as JSON lines.
//
//   node report/dev/drive.mjs URL OUTDIR steps.json
//
// A step is one of
//   {"wait": "css selector"} | {"sleep": ms} | {"click": "css"} |
//   {"clickAt": "css", "fx": 0.3, "fy": 0.1} | {"hover": "css", "fx":.., "fy":..} |
//   {"eval": "js expression"} | {"shot": "name.png"} | {"text": "css"} |
//   {"viewport": [width, height]} | {"dark": true|false}
// The headless Chrome's temporary profile is removed on exit.
import { spawn } from "node:child_process";
import { mkdirSync, writeFileSync, mkdtempSync, rmSync } from "node:fs";
import { join } from "node:path";
import { tmpdir } from "node:os";
import { readFileSync } from "node:fs";

const [url, outdir, stepsFile] = process.argv.slice(2);
const steps = stepsFile ? JSON.parse(readFileSync(stepsFile, "utf8")) : [{ sleep: 3000 }, { shot: "page.png" }];
mkdirSync(outdir, { recursive: true });
const chrome = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome";
const port = 9300 + Math.floor(Math.random() * 500);
const profile = mkdtempSync(join(tmpdir(), "drive-"));
const proc = spawn(chrome, ["--headless=new", "--disable-gpu", `--remote-debugging-port=${port}`, `--user-data-dir=${profile}`, "--window-size=1400,1000", "about:blank"], { stdio: "ignore" });

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
let target;
for (let i = 0; i < 50 && !target; i++) {
  await sleep(200);
  try { target = (await (await fetch(`http://127.0.0.1:${port}/json`)).json()).find((t) => t.type === "page"); } catch {}
}
const ws = new WebSocket(target.webSocketDebuggerUrl);
await new Promise((r) => ws.addEventListener("open", r));
let id = 0; const pending = new Map();
ws.addEventListener("message", (e) => {
  const m = JSON.parse(e.data);
  if (m.id && pending.has(m.id)) { pending.get(m.id)(m); pending.delete(m.id); }
  else if (m.method === "Runtime.consoleAPICalled") console.log(JSON.stringify({ console: m.params.type, text: m.params.args.map((a) => a.value ?? a.description).join(" ") }));
  else if (m.method === "Runtime.exceptionThrown") console.log(JSON.stringify({ exception: m.params.exceptionDetails.exception?.description ?? m.params.exceptionDetails.text }));
});
const send = (method, params = {}) => new Promise((r) => { const i = ++id; pending.set(i, r); ws.send(JSON.stringify({ id: i, method, params })); });
const evaluate = async (expr) => (await send("Runtime.evaluate", { expression: expr, awaitPromise: true, returnByValue: true })).result?.result?.value;
await send("Runtime.enable");
await send("Page.enable");
await send("Emulation.setDeviceMetricsOverride", { width: 1400, height: 1000, deviceScaleFactor: 1, mobile: false });
const t0 = Date.now();
await send("Page.navigate", { url });

const center = async (sel, fx = 0.5, fy = 0.5) => evaluate(`(() => { const e = document.querySelector(${JSON.stringify(sel)}); if (!e) return null; e.scrollIntoView({block: "center"}); const b = e.getBoundingClientRect(); return { x: b.x + b.width * ${fx}, y: b.y + b.height * ${fy} }; })()`);
const mouse = async (type, p) => send("Input.dispatchMouseEvent", { type, x: p.x, y: p.y, button: "left", buttons: type === "mouseMoved" ? 0 : 1, clickCount: 1, pointerType: "mouse" });

for (const s of steps) {
  const started = Date.now();
  let result = null;
  if (s.wait) {
    for (let i = 0; i < 300; i++) { if (await evaluate(`!!document.querySelector(${JSON.stringify(s.wait)})`)) break; await sleep(50); }
    result = { waited: s.wait, ms: Date.now() - started, sinceLoad: Date.now() - t0 };
  } else if (s.sleep) { await sleep(s.sleep); }
  else if (s.clickText) {
    // The first visible element matching `within` (default: buttons) whose text starts with clickText.
    const sel = s.within ?? "button";
    const p = await evaluate(`(() => { const e = [...document.querySelectorAll(${JSON.stringify(sel)})].find(x => x.textContent.trim().startsWith(${JSON.stringify(s.clickText)}) && x.getClientRects().length); if (!e) return null; e.scrollIntoView({block: "center"}); const b = e.getBoundingClientRect(); return { x: b.x + b.width / 2, y: b.y + b.height / 2 }; })()`);
    if (!p) result = { missingText: s.clickText };
    else { await mouse("mouseMoved", p); await mouse("mousePressed", p); await mouse("mouseReleased", p); result = { clickedText: s.clickText, at: p }; }
  } else if (s.waitText) {
    for (let i = 0; i < 400; i++) { if (await evaluate(`document.body.innerText.includes(${JSON.stringify(s.waitText)})`)) break; await sleep(50); }
    result = { waitedText: s.waitText, ms: Date.now() - started };
  }
  else if (s.click || s.clickAt) {
    const p = await center(s.click ?? s.clickAt, s.fx ?? 0.5, s.fy ?? 0.5);
    if (!p) result = { missing: s.click ?? s.clickAt };
    else { await mouse("mouseMoved", p); await mouse("mousePressed", p); await mouse("mouseReleased", p); result = { clicked: s.click ?? s.clickAt, at: p }; }
  } else if (s.hover) {
    const p = await center(s.hover, s.fx ?? 0.5, s.fy ?? 0.5);
    if (p) await mouse("mouseMoved", p);
    result = { hovered: s.hover, at: p };
  } else if (s.eval) { result = { eval: s.eval, value: await evaluate(s.eval) }; }
  else if (s.text) { result = { text: s.text, value: await evaluate(`[...document.querySelectorAll(${JSON.stringify(s.text)})].map(e => e.textContent).join(" | ")`) }; }
  else if (s.profileStart) { await send("Profiler.enable"); await send("Profiler.setSamplingInterval", { interval: 200 }); await send("Profiler.start"); result = { profiling: true }; }
  else if (s.profileStop) {
    const r = await send("Profiler.stop");
    const nodes = r.result.profile.nodes; const self = new Map(); const byId = new Map(nodes.map((n) => [n.id, n]));
    const dt = r.result.profile.timeDeltas; const samples = r.result.profile.samples;
    samples.forEach((sid, i) => { const n = byId.get(sid); const k = n.callFrame.functionName || "(anon " + n.callFrame.url.split("/").pop() + ")"; self.set(k, (self.get(k) ?? 0) + (dt[i] ?? 0)); });
    result = { selfMs: [...self.entries()].sort((a, b) => b[1] - a[1]).slice(0, s.profileStop).map(([k, v]) => [k, Math.round(v / 1000)]) };
  }
  else if (s.viewport) { await send("Emulation.setDeviceMetricsOverride", { width: s.viewport[0], height: s.viewport[1], deviceScaleFactor: 1, mobile: s.viewport[0] < 600 }); result = { viewport: s.viewport }; }
  else if (s.dark !== undefined) { await send("Emulation.setEmulatedMedia", { features: [{ name: "prefers-color-scheme", value: s.dark ? "dark" : "light" }] }); result = { dark: s.dark }; }
  else if (s.navigate) { await send("Page.navigate", { url: s.navigate }); result = { navigated: s.navigate }; }
  else if (s.shot) {
    const r = await send("Page.captureScreenshot", { format: "png", captureBeyondViewport: !!s.full });
    writeFileSync(join(outdir, s.shot), Buffer.from(r.result.data, "base64"));
    result = { shot: join(outdir, s.shot) };
  }
  if (result) console.log(JSON.stringify(result));
}
ws.close();
proc.kill();
await sleep(300);
try { rmSync(profile, { recursive: true, force: true }); } catch {}
process.exit(0);
