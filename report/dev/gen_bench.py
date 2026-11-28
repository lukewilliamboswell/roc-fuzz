#!/usr/bin/env python3
"""Fabricate roc-fuzz-bench/0 documents for exercising the report.

usage: gen_bench.py OUTDIR
Writes bench.json (a sized workload with a planted quadratic, a linear sized
workload with an n log n helper, a scenario) and bench-degenerate.json
(missing keys, one case, zero samples).
"""
import json, math, os, random, sys

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.join(HERE, "..", "..")


def ln_fit(xs, ys):
    pts = [(math.log(x), math.log(y)) for x, y in zip(xs, ys) if x > 0 and y > 0]
    if len(pts) < 2:
        return None
    n = len(pts)
    sx = sum(p[0] for p in pts); sy = sum(p[1] for p in pts)
    sxx = sum(p[0] ** 2 for p in pts); sxy = sum(p[0] * p[1] for p in pts); syy = sum(p[1] ** 2 for p in pts)
    vx = sxx - sx * sx / n; vy = syy - sy * sy / n; cxy = sxy - sx * sy / n
    if vx <= 0:
        return None
    k = cxy / vx
    r2 = 1.0 if vy <= 0 else cxy * cxy / (vx * vy)
    return round(k, 3), round(r2, 4)


def klass(k):
    if k < 0.15: return "constant"
    if k < 0.85: return "sub-linear"
    if k < 1.08: return "linear"
    if k < 1.3: return "n log n"
    if k < 1.7: return "super-linear"
    if k < 2.4: return "quadratic"
    if k < 3.4: return "cubic"
    return "exponential"


def stats(values):
    v = sorted(values)
    n = len(v)
    if n == 0:
        return {"min": 0, "median": 0, "mean": 0, "max": 0, "stddev": 0, "mad": 0, "outliers": 0, "values": []}
    med = v[n // 2] if n % 2 else (v[n // 2 - 1] + v[n // 2]) / 2
    mean = sum(v) / n
    sd = math.sqrt(sum((x - mean) ** 2 for x in v) / (n - 1)) if n > 1 else 0
    dev = sorted(abs(x - med) for x in v)
    mad = dev[n // 2]
    out = sum(1 for x in v if mad > 0 and abs(x - med) > 3 * 1.4826 * mad)
    thin = values if n <= 2000 else [values[int(i * n / 2000)] for i in range(2000)]
    r = lambda x: round(x, 1) if isinstance(x, float) else x
    return {"min": r(v[0]), "median": r(med), "mean": r(mean), "max": r(v[-1]), "stddev": r(sd), "mad": r(mad),
            "outliers": out, "values": [r(x) for x in thin]}


class Doc:
    def __init__(self):
        self.frames, self.fix, self.stacks, self.six = [], {}, [], {}

    def frame(self, name, module, line, kind, inlined=False):
        key = (name, module, line, kind)
        if key not in self.fix:
            self.fix[key] = len(self.frames)
            self.frames.append({"name": name, "module": module, "line": line, "kind": kind, "inlined": inlined})
        return self.fix[key]

    def stack(self, frames):
        key = tuple(frames)
        if key not in self.six:
            self.six[key] = len(self.stacks)
            self.stacks.append(list(frames))
        return self.six[key]


def case_of(rng, label, size, instr, allocs, alloc_bytes, peak, cpu_parts, alloc_parts, budget_ns=1.5e9):
    """cpu_parts / alloc_parts: [(stack_index, share)]."""
    cycles = instr / 2.6
    ns = cycles / 3.2
    runs = int(max(10, min(5000, budget_ns / max(ns, 1))))
    noise = lambda base, rel: [max(1.0, base * (1 + rng.gauss(0, rel)) + (base * rng.uniform(0.2, 1.2) if rng.random() < 0.015 else 0)) for _ in range(runs)]
    m = {
        "ns": stats([round(x) for x in noise(ns, 0.025)]),
        "instructions": stats([round(instr + rng.randint(-40, 40)) for _ in range(runs)]),
        "cycles": stats([round(x) for x in noise(cycles, 0.02)]),
        "allocs": stats([allocs] * runs),
        "alloc_bytes": stats([alloc_bytes] * runs),
        "peak_live_bytes": stats([peak] * runs),
        "realloc_moved_bytes": stats([int(alloc_bytes * 0.3)] * runs),
    }
    samples = int(min(4000, max(400, runs * ns / 250000)))
    cpu = [[s, max(1, round(samples * w))] for s, w in cpu_parts if round(samples * w) > 0]
    al = [[s, max(1, round(allocs * w))] for s, w in alloc_parts if allocs and round(allocs * w) > 0]
    ab = [[s, max(1, round(alloc_bytes * w))] for s, w in alloc_parts if alloc_bytes and round(alloc_bytes * w) > 0]
    return {"label": label, "size": size, "runs": runs, "warmup_runs": 3, "wall_ns": int(runs * ns * 1.15),
            "metrics": m,
            "profiles": {"cpu": {"unit": "samples", "interval_ns": 250000, "total": sum(w for _, w in cpu), "weights": cpu},
                         "allocs": {"unit": "allocations", "total": sum(w for _, w in al), "weights": al},
                         "alloc_bytes": {"unit": "bytes", "total": sum(w for _, w in ab), "weights": ab}}}


def functions_of(doc, cases, limit=40):
    """Inclusive share per function (by frame), fitted against size."""
    fn_frames = {}
    for i, f in enumerate(doc.frames):
        if f["kind"] in ("roc", "platform", "builtin"):
            fn_frames.setdefault((f["name"], f["module"]), i)
    rows = []
    for (name, mod), fi in fn_frames.items():
        per = []
        for c in cases:
            cpu = c["profiles"]["cpu"]
            tot = cpu["total"] or 1
            inc = sum(w for s, w in cpu["weights"] if any(doc.frames[x]["name"] == name and doc.frames[x]["module"] == mod for x in doc.stacks[s]))
            per.append(round(inc / tot, 4))
        if max(per) < 0.002:
            continue
        row = {"frame": fi, "share_largest": per[-1], "per_case": per}
        sizes = [c["size"] for c in cases]
        if all(s is not None for s in sizes):
            cost = [p * c["metrics"]["instructions"]["median"] for p, c in zip(per, cases)]
            f = ln_fit(sizes, cost)
            if f:
                row.update({"exponent": f[0], "r2": f[1], "class": klass(f[0])})
        rows.append(row)
    rows.sort(key=lambda r: -r["share_largest"])
    return rows[:limit]


def growth_of(cases):
    out = []
    sizes = [c["size"] for c in cases]
    for metric in ("instructions", "ns", "cycles", "allocs", "alloc_bytes", "peak_live_bytes"):
        f = ln_fit(sizes, [c["metrics"][metric]["median"] for c in cases])
        if f:
            out.append({"metric": metric, "exponent": f[0], "r2": f[1], "class": klass(f[0])})
    return out


def main():
    outdir = sys.argv[1] if len(sys.argv) > 1 else os.path.join(HERE, "fixtures")
    rng = random.Random(7)
    d = Doc()
    main_ = d.frame("main.main!", "main", 5, "platform")
    run = d.frame("Bench.run!", "Bench", 88, "platform")
    call = d.frame("Target.call!", "Target", 33, "platform")
    scan = d.frame("scan", "escapeWorkload", 23, "roc")
    cb = d.frame("comments_before", "escapeWorkload", 21, "roc")
    cb_fold = d.frame("comments_before", "escapeWorkload", 21, "roc", True)
    take = d.frame("List.take_first", "Builtin", 0, "builtin")
    fold = d.frame("List.fold", "Builtin", 0, "builtin")
    get = d.frame("List.get", "Builtin", 0, "builtin")
    alloc = d.frame("roc_alloc", "", 0, "host")
    memcpy = d.frame("_platform_memmove", "", 0, "host")
    dealloc = d.frame("roc_dealloc", "", 0, "host")
    base = [main_, run, call, scan]
    s_cb = d.stack(base + [cb, fold])
    s_cb2 = d.stack(base + [cb, take, memcpy])
    s_cb3 = d.stack(base + [cb, take, alloc])
    s_cb4 = d.stack(base + [cb])
    s_get = d.stack(base + [get])
    s_scan = d.stack(base)
    s_free = d.stack(base + [cb, dealloc])

    sizes = [64, 256, 1024, 4096, 16384]
    w1 = []
    for n in sizes:
        quad = 1.1 * n * n          # comments_before: n^2 byte reads
        lin = 38.0 * n + 900        # the scan loop itself
        instr = quad + lin
        q = quad / instr
        cpu = [(s_cb, q * 0.72), (s_cb2, q * 0.19), (s_cb3, q * 0.04), (s_cb4, q * 0.03), (s_free, q * 0.02),
               (s_get, (1 - q) * 0.55), (s_scan, (1 - q) * 0.45)]
        allocs = n  # one take_first copy per escape
        bytes_ = n * n  # each copy is up to 2n bytes
        w1.append(case_of(rng, "size %d" % n, n, instr, allocs, bytes_, 2 * n + 64,
                          cpu, [(s_cb3, 1.0)]))

    # Linear workload with an n log n sort inside.
    lines = d.frame("parse_lines", "lineWorkload", 12, "roc")
    split = d.frame("Str.split_on", "Builtin", 0, "builtin")
    pline = d.frame("parse_line", "lineWorkload", 30, "roc")
    sort = d.frame("sort_keys", "lineWorkload", 48, "roc")
    sortw = d.frame("List.sort_with", "Builtin", 0, "builtin")
    append = d.frame("List.append", "Builtin", 0, "builtin")
    realloc = d.frame("roc_realloc", "", 0, "host")
    base2 = [main_, run, call, lines]
    t_split = d.stack(base2 + [split])
    t_split_a = d.stack(base2 + [split, alloc])
    t_parse = d.stack(base2 + [pline])
    t_parse_app = d.stack(base2 + [pline, append])
    t_parse_re = d.stack(base2 + [pline, append, realloc])
    t_sort = d.stack(base2 + [sort, sortw])
    t_self = d.stack(base2)
    w2 = []
    sizes2 = [1000, 4000, 16000, 64000, 256000]
    for n in sizes2:
        a = 55.0 * n; b = 120.0 * n; c = 2.2 * n * math.log2(n); e = 9.0 * n
        tot = a + b + c + e
        cpu = [(t_split, a / tot * 0.8), (t_split_a, a / tot * 0.2), (t_parse, b / tot * 0.6), (t_parse_app, b / tot * 0.3),
               (t_parse_re, b / tot * 0.1), (t_sort, c / tot), (t_self, e / tot)]
        allocs = int(n / 7 + 30)
        w2.append(case_of(rng, "%d lines" % n, n, tot, allocs, int(n * 46), int(n * 30), cpu,
                          [(t_split_a, 0.6), (t_parse_re, 0.4)]))

    # A scenario: one fixed document.
    pdoc = d.frame("parse_doc", "configScenario", 9, "roc")
    rkey = d.frame("read_key", "configScenario", 27, "roc")
    rval = d.frame("read_value", "configScenario", 41, "roc")
    dins = d.frame("Dict.insert", "Builtin", 0, "builtin")
    hsh = d.frame("Hash.hash", "Builtin", 0, "builtin")
    base3 = [main_, run, call, pdoc]
    sc = [(d.stack(base3 + [rkey]), 0.22), (d.stack(base3 + [rval]), 0.31), (d.stack(base3 + [dins, hsh]), 0.27),
          (d.stack(base3 + [dins, alloc]), 0.08), (d.stack(base3), 0.12)]
    scen = case_of(rng, "config.toml", None, 182000, 212, 18400, 9100, sc, [(d.stack(base3 + [dins, alloc]), 1.0)])

    def workload(name, kind, cases, findings=None):
        w = {"name": name, "kind": kind, "cases": cases}
        if kind == "workload":
            w["growth"] = growth_of(cases)
        w["functions"] = functions_of(d, cases)
        if findings:
            w["findings"] = findings
        return w

    W1 = workload("scan escapes", "workload", w1, [
        "comments_before (escapeWorkload:21) grows as n^2.0 and is 99.8% of the largest case; everything else grows as n^1.0",
        "instructions grow as n^2.0 (quadratic, R² 1.00) from size 64 to size 16384",
    ])
    W2 = workload("parse lines", "workload", w2)
    W3 = workload("parse config", "scenario", [scen])
    with open(os.path.join(REPO, "examples", "perf", "escapeWorkload.roc")) as fh:
        src = fh.read()
    doc = {
        "schema": "roc-fuzz-bench/0",
        "target": "escape-workload",
        "executable": "/Users/example/roc-fuzz/escape-workload",
        "debug_info": True,
        "instrumented": False,
        "frames": d.frames,
        "stacks": d.stacks,
        "sources": {"escapeWorkload": src},
        "workloads": [W1, W2, W3],
        "notes": ["fixture generated by report/dev/gen_bench.py", "CPU samples every 250 µs; allocation pass exact"],
    }
    os.makedirs(outdir, exist_ok=True)
    with open(os.path.join(outdir, "bench.json"), "w") as fh:
        json.dump(doc, fh, separators=(",", ":"))

    # Degenerate: missing keys, one case, zero samples, a workload with nothing.
    one = case_of(rng, "size 10", 10, 1200, 0, 0, 0, [(s_scan, 1.0)], [])
    one["profiles"]["cpu"] = {"unit": "samples", "total": 0, "weights": []}
    del one["metrics"]["cycles"]
    bare = {"label": "only", "size": None}
    degen = {
        "schema": "roc-fuzz-bench/0",
        "frames": d.frames[:4],
        "stacks": [[0, 1, 2, 3]],
        "workloads": [
            {"name": "one case", "kind": "workload", "cases": [one]},
            {"name": "no data", "kind": "scenario", "cases": [bare]},
            {"name": "nothing at all"},
        ],
    }
    with open(os.path.join(outdir, "bench-degenerate.json"), "w") as fh:
        json.dump(degen, fh, separators=(",", ":"))
    print("wrote bench.json and bench-degenerate.json to", outdir)


if __name__ == "__main__":
    main()
