#!/usr/bin/env python3
"""Fabricate roc-star-profile/0 JSON documents for exercising the report.

usage: gen_profiles.py OUTDIR
Writes tiny, realistic, stress, nodebug and minimal profiles.
(Adapted from the vanilla-JS report agent's generator, so both viewers see
the same shapes; inputs here also carry instructions and cycles.)
"""
import json, math, os, random, sys

APP = "jsonRoundTrip"
APP_FUNCS = [
    ("test!", 12, 9), ("decode", 24, 14), ("parseValue", 40, 22), ("parseObject", 64, 18),
    ("parseArray", 84, 16), ("parseString", 102, 20), ("parseNumber", 124, 15),
    ("skipWhitespace", 141, 8), ("encode", 152, 10), ("encodeValue", 164, 20),
    ("encodeString", 186, 16), ("escapeChar", 204, 12), ("unusedPrettyPrint", 220, 14),
    ("unusedValidate", 236, 10),
]
UNREACHED = {"unusedPrettyPrint", "unusedValidate"}
PLATFORM = [("main.main!", "main", 3, 6), ("Fuzz.run!", "Fuzz", 120, 30), ("Star.measure!", "Star", 141, 12),
            ("Target.call!", "Target", 30, 8)]
BUILTINS = ["Builtin.List.append", "Builtin.List.concat", "Builtin.Str.concat", "Builtin.Str.from_utf8",
            "Builtin.Num.to_str", "Builtin.List.walk", "Builtin.Dict.insert", "Builtin.List.get"]
RUNTIME = ["_list.RocList.reallocate", "_str.RocStr.concat", "_roc_llvm_rc_decref_41", "_utils.allocateWithRefcount"]
HOST = ["_roc_alloc", "_roc_realloc", "_roc_dealloc", "_memcpy"]
DRIVER = ["fuzzer::Fuzzer::ExecuteCallback", "LLVMFuzzerTestOneInput"]


class Builder:
    def __init__(self, rng, debug, n_extra_app, slowdown):
        self.rng = rng
        self.debug = debug
        self.frames = []
        self.frame_ix = {}
        self.slowdown = slowdown  # name -> multiplier
        app = list(APP_FUNCS)
        for i in range(n_extra_app):
            app.append((f"helper{i:04d}", 260 + i * 12, 11))
        self.app = app
        self.reach = [f for f in app if f[0] not in UNREACHED]
        # call graph: each app fn calls later fns (DAG) plus builtins
        self.callees = {}
        names = [f[0] for f in self.reach]
        for i, f in enumerate(self.reach):
            later = self.reach[i + 1:]
            k = min(len(later), rng.randint(1, 4))
            self.callees[f[0]] = rng.sample(later, k) if k else []
        self.byname = {f[0]: f for f in app}

    def frame(self, name, module, line, kind, inlined=False):
        if not self.debug and kind in ("roc", "platform", "builtin"):
            name = "0x%09x" % (0x100004000 + (hash((name, line)) & 0xffffff))
            module, line, kind = "", 0, "unknown"
        key = (name, module, line, kind, inlined)
        ix = self.frame_ix.get(key)
        if ix is None:
            ix = len(self.frames)
            self.frame_ix[key] = ix
            self.frames.append({"name": name, "module": module, "line": line, "kind": kind, "inlined": inlined})
        return ix

    def app_frame(self, f):
        name, decl, n = f
        return self.frame(name, APP, decl + self.rng.randint(1, n - 1), "roc")

    def stack(self):
        r = self.rng
        s = [self.frame(DRIVER[0], "", 0, "host"), self.frame(DRIVER[1], "", 0, "host")]
        for name, mod, decl, n in PLATFORM:
            s.append(self.frame(name, mod, decl + r.randint(1, n - 1), "platform"))
        if r.random() < 0.06:  # harness-only stack
            return s, "harness"
        cur = self.reach[0]
        s.append(self.app_frame(cur))
        cost_names = [cur[0]]
        depth = r.randint(1, 12)
        for _ in range(depth):
            nxt = self.callees.get(cur[0]) or []
            if not nxt or r.random() < 0.18:
                break
            cur = r.choice(nxt)
            s.append(self.app_frame(cur))
            cost_names.append(cur[0])
        tail = r.random()
        leaf = "app"
        if tail < 0.55:
            b = r.choice(BUILTINS)
            s.append(self.frame(b, "Builtin", r.randint(10, 900), "builtin", inlined=r.random() < 0.4))
            leaf = "builtin"
            if r.random() < 0.6:
                s.append(self.frame(r.choice(RUNTIME), "", 0, "runtime"))
                leaf = "runtime"
                if r.random() < 0.5:
                    s.append(self.frame(r.choice(HOST), "", 0, "host"))
                    leaf = self.frames[s[-1]]["name"]
        elif tail < 0.6:
            s.append(self.frame("0x1000%05x" % r.randint(0, 0xfffff), "", 0, "unknown"))
            leaf = "unknown"
        mult = 1.0
        for n in cost_names:
            mult *= self.slowdown.get(n, 1.0)
        return s, (leaf, mult)


def fit(xs, ys):
    pts = [(math.log(x), math.log(y)) for x, y in zip(xs, ys) if x > 0 and y > 0]
    n = len(pts)
    if n < 3:
        return None
    sx = sum(p[0] for p in pts); sy = sum(p[1] for p in pts)
    sxx = sum(p[0] ** 2 for p in pts); sxy = sum(p[0] * p[1] for p in pts); syy = sum(p[1] ** 2 for p in pts)
    vx = sxx - sx * sx / n; vy = syy - sy * sy / n; cxy = sxy - sx * sy / n
    if vx <= 0 or vy <= 0:
        return None
    k = cxy / vx
    return {"exponent": round(k, 3), "r2": round(cxy * cxy / (vx * vy), 3)}


def source_text(app):
    lines = ["module [test!]", "", "import Fuzz", "", "## JSON round trip fuzz target", ""]
    for name, decl, n in sorted(app, key=lambda f: f[1]):
        while len(lines) < decl - 1:
            lines.append("")
        params = "bytes" if name != "test!" else "input"
        lines.append(f"{name} = |{params}, state|")
        body = [
            f"    when List.get({params}, state.index) is",
            "        Ok(b) if b == '\"' ->",
            "            parseString(bytes, { state & index: state.index + 1 })",
            "        Ok(b) if b >= '0' and b <= '9' ->",
            "            acc = List.append(state.acc, b)",
            "            { state & acc, index: state.index + 1 }",
            "        Ok(_) -> Err(Unexpected)",
            "        Err(_) -> Err(Eof)",
            "    |> Result.map_ok(|s| Str.concat(s.out, \"\"))",
            "    # keep going",
        ]
        for i in range(1, n):
            lines.append(body[(i - 1) % len(body)])
        lines.append("")
    return "\n".join(lines) + "\n"


def make(seed, n_stacks, n_inputs, n_extra_app=0, debug=True, minimal=False, slowdown=None, name="json-round-trip",
         extra_profile=False, sources=True):
    rng = random.Random(seed)
    b = Builder(rng, debug, n_extra_app, slowdown or {})
    stacks, meta = [], []
    seen = {}
    while len(stacks) < n_stacks:
        s, m = b.stack()
        t = tuple(s)
        if t in seen:
            if len(seen) > n_stacks * 3:
                pass
            else:
                continue
        seen[t] = len(stacks)
        stacks.append(s)
        meta.append(m)
    profiles = {k: {"unit": u, "total": 0, "weights": []} for k, u in [
        ("cpu", "samples"), ("allocs", "allocations"), ("alloc_bytes", "bytes"),
        ("realloc_moved_bytes", "bytes"), ("peak_live_bytes", "bytes"), ("short_lived_allocs", "allocations")]}
    profiles["cpu"]["interval_ns"] = 250000
    for i, m in enumerate(meta):
        mult = 1.0 if m == "harness" else m[1]
        w = max(1, int(rng.paretovariate(1.3) * 3 * mult))
        profiles["cpu"]["weights"].append([i, w])
        if m != "harness" and m[0] in ("_roc_alloc", "_roc_realloc"):
            a = max(1, int(rng.paretovariate(1.5) * 20 * mult))
            sz = rng.choice([16, 24, 32, 64, 256, 4096])
            profiles["allocs"]["weights"].append([i, a])
            profiles["alloc_bytes"]["weights"].append([i, a * sz])
            if rng.random() < 0.5:
                profiles["short_lived_allocs"]["weights"].append([i, max(1, a // 2)])
            if m[0] == "_roc_realloc":
                profiles["realloc_moved_bytes"]["weights"].append([i, a * sz // 2])
            if rng.random() < 0.3:
                profiles["peak_live_bytes"]["weights"].append([i, sz * rng.randint(1, 8)])
    if extra_profile:
        profiles["page_faults"] = {"unit": "faults", "weights": [[i, rng.randint(1, 5)] for i in range(0, len(stacks), 7)]}
    for p in profiles.values():
        p["total"] = sum(w for _, w in p["weights"])

    doc = {"schema": "roc-star-profile/0", "frames": b.frames, "stacks": stacks, "profiles": profiles}
    if minimal:
        doc["profiles"] = {"cpu": profiles["cpu"]}
        return doc
    doc["target"] = name
    doc["executable"] = "/Users/dev/project/.roc-star/" + name
    doc["debug_info"] = debug
    runs = n_inputs * 40
    doc["workload"] = {"inputs": n_inputs, "iterations": 40, "runs": runs,
                       "wall_ns": profiles["cpu"]["total"] * 250000, "source": ".roc-star/corpus"}
    inputs = []
    slow = 1.3 if slowdown else 1.0
    for i in range(n_inputs):
        size = max(1, int(math.exp(rng.uniform(0, 9))))
        noise = math.exp(rng.gauss(0, 0.25))
        ns = int(60 * size ** 1.05 * noise * slow) + 200
        allocs = int(0.004 * size ** 2 * math.exp(rng.gauss(0, 0.1)) * slow) + 1
        accepted = rng.random() < 0.85
        inputs.append({
            "name": "corpus/%016x" % rng.getrandbits(64), "size": size, "accepted": accepted, "ns": ns,
            "instructions": int(ns * 3.2 * rng.uniform(0.97, 1.03)), "cycles": int(ns * 3.9),
            "allocs": allocs, "alloc_bytes": allocs * 24, "peak_live_bytes": int(size * 3.1) + 32,
            "realloc_moved_bytes": int(size * math.log2(size + 1) * 4), "stack_bytes": 512 + int(math.log2(size + 1) * 96),
            "edges": min(1078, 40 + int(math.log2(size + 1) * 60 * rng.uniform(0.6, 1.1))),
            "max_depth": int(math.log2(size + 1) * 2),
        })
    doc["inputs"] = inputs
    scaling = []
    xs = [r["size"] for r in inputs]
    for metric in ("ns", "instructions", "allocs", "alloc_bytes", "peak_live_bytes", "realloc_moved_bytes"):
        f = fit(xs, [r[metric] for r in inputs])
        if f:
            scaling.append({"metric": metric, **f})
    doc["scaling"] = scaling
    lines, funcs = [], []
    for fname, decl, n in b.app:
        reached = fname not in UNREACHED
        for ln in range(decl, decl + n):
            hits = 0 if not reached or rng.random() < 0.12 else int(runs * rng.uniform(0.05, 1.0))
            lines.append({"module": APP, "line": ln, "hits": hits})
        edges = n + rng.randint(0, 6)
        funcs.append({"name": fname, "module": APP, "line": decl, "edges": edges,
                      "edges_hit": 0 if not reached else rng.randint(edges // 2, edges)})
    for fname, mod, decl, n in PLATFORM:
        for ln in range(decl, decl + n):
            lines.append({"module": mod, "line": ln, "hits": runs if rng.random() < 0.8 else 0})
        funcs.append({"name": fname, "module": mod, "line": decl, "edges": n, "edges_hit": n - 1})
    funcs.append({"name": "Fuzz.shrink!", "module": "Fuzz", "line": 300, "edges": 22, "edges_hit": 0})
    total_edges = sum(f["edges"] for f in funcs) + 300
    hit_edges = sum(f["edges_hit"] for f in funcs) + 120
    doc["coverage"] = {"edges_total": total_edges, "edges_hit": hit_edges, "lines": lines, "functions": funcs}
    doc["notes"] = ["Sampling interval 250 µs; stacks walked with frame pointers.",
                    "Allocation counts are exact; sizes include refcount headers."]
    if not debug:
        doc["notes"].append("Executable has no DWARF: Roc frames shown as addresses.")
    if sources and debug:
        doc["sources"] = {APP: source_text(b.app)}
    return doc


def main():
    out = sys.argv[1]
    os.makedirs(out, exist_ok=True)
    docs = {
        "tiny": make(1, 8, 3),
        "realistic": make(2, 500, 300, extra_profile=True),
        "stress": make(3, 50000, 10000, n_extra_app=420, sources=True),
        "nodebug": make(4, 400, 150, debug=False),
        "minimal": make(5, 200, 0, minimal=True),
    }
    for k, d in docs.items():
        p = os.path.join(out, k + ".json")
        with open(p, "w") as fh:
            json.dump(d, fh, separators=(",", ":"))
        print(k, len(d["frames"]), "frames", len(d["stacks"]), "stacks", len(d.get("inputs", [])), "inputs",
              os.path.getsize(p), "bytes")


if __name__ == "__main__":
    main()
