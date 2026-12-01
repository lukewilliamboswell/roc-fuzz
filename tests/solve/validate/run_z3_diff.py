#!/usr/bin/env python3
"""Differential validation harness: roc-star (Blast/Circuit/Engine/Rocsat) vs Z3 (QF_BV) across 8/16/32/64 bits."""

import argparse
import json
import os
import re
import subprocess
import sys
import tempfile
from collections import defaultdict


DEFAULT_ROC = "/Users/luke/roc-macos_apple_silicon-0.1.0/roc"
DEFAULT_Z3 = "/opt/homebrew/bin/z3"


def parse_smt_scalar(val_str: str) -> int:
    s = val_str.strip()
    if s == "true":
        return 1
    if s == "false":
        return 0
    if s.startswith("#b"):
        return int(s[2:], 2)
    if s.startswith("#x"):
        return int(s[2:], 16)
    m = re.fullmatch(r"\(_\s+bv(\d+)\s+\d+\)", s)
    if m:
        return int(m.group(1))
    raise ValueError(f"Unrecognized SMT value: {val_str!r}")


def parse_z3_get_value(output: str, var_count: int) -> list[int]:
    # Expected Z3 get-value output like: ((v0 #x0a) (v1 (_ bv3 8)) ...)
    # Grab all pairs of (v<idx> <expr>)
    vals = [0] * var_count
    found = set()
    pattern = re.compile(r"\(v(\d+)\s+((?:\(_\s+bv\d+\s+\d+\)|#[bx][0-9a-fA-F]+|true|false))\)")
    for m in pattern.finditer(output):
        idx = int(m.group(1))
        if idx < var_count:
            vals[idx] = parse_smt_scalar(m.group(2))
            found.add(idx)
    if len(found) != var_count:
        raise ValueError(f"Expected {var_count} variable values in Z3 output, got {len(found)}: {output!r}")
    return vals


def run_z3(z3_bin: str, smt_script: str, var_count: int, want_model: bool, timeout_sec: int = 15) -> tuple[str, list[int] | None]:
    script = smt_script
    if want_model and var_count > 0:
        vars_list = " ".join(f"v{i}" for i in range(var_count))
        script = smt_script + f"\n(get-value ({vars_list}))\n"
    try:
        proc = subprocess.run(
            [z3_bin, "-in", "-smt2"],
            input=script,
            text=True,
            capture_output=True,
            timeout=timeout_sec,
        )
    except subprocess.TimeoutExpired:
        return "unknown", None
    lines = [ln.strip() for ln in proc.stdout.splitlines() if ln.strip()]
    if not lines:
        raise RuntimeError(f"Z3 produced empty output (rc={proc.returncode}, stderr={proc.stderr!r})")
    status = lines[0]
    if status not in ("sat", "unsat", "unknown"):
        raise RuntimeError(f"Unexpected Z3 status {status!r}: stdout={proc.stdout!r} stderr={proc.stderr!r}")
    model = None
    if status == "sat" and want_model and var_count > 0:
        rest = "\n".join(lines[1:])
        model = parse_z3_get_value(rest, var_count)
    return status, model


def verify_roc_model_in_z3(z3_bin: str, smt_script: str, decls: list[dict], values: list[int]) -> str:
    if len(decls) != len(values):
        return f"length mismatch: {len(decls)} decls vs {len(values)} values"
    assertions = []
    for i, (decl, val) in enumerate(zip(decls, values)):
        if decl["sort"] == "flag":
            b = "true" if val != 0 else "false"
            assertions.append(f"(assert (= v{i} {b}))")
        else:
            w = decl["width"]
            assertions.append(f"(assert (= v{i} (_ bv{val} {w})))")
    # Insert pin assertions right before (check-sat)
    pinned_script = smt_script.replace("(check-sat)", "\n".join(assertions) + "\n(check-sat)")
    status, _ = run_z3(z3_bin, pinned_script, len(decls), want_model=False)
    return status


def main() -> int:
    parser = argparse.ArgumentParser(description="Run 8-64 bit Z3 differential checks against roc-star.")
    parser.add_argument("--roc", default=DEFAULT_ROC, help="Path to roc compiler")
    parser.add_argument("--z3", default=DEFAULT_Z3, help="Path to z3 binary")
    parser.add_argument("--per-width", type=int, default=15, help="Random cases per width (8, 16, 32, 64)")
    args = parser.parse_args()

    script_dir = os.path.dirname(os.path.abspath(__file__))
    runner_roc = os.path.join(script_dir, "z3_diff_runner.roc")

    with tempfile.TemporaryDirectory(prefix="roc_z3_diff_") as tmpdir:
        runner_bin = os.path.join(tmpdir, "z3_diff_runner")
        print(f"Building {runner_roc} (--opt=speed)...")
        build_proc = subprocess.run(
            [args.roc, "build", "--opt=speed", runner_roc, f"--output={runner_bin}"],
            text=True,
            capture_output=True,
        )
        if build_proc.returncode != 0:
            print(build_proc.stdout)
            print(build_proc.stderr, file=sys.stderr)
            return 1

        print(f"Running roc-star solver corpus (per_width={args.per_width})...")
        dump_proc = subprocess.run(
            [runner_bin, "--per-width", str(args.per_width)],
            text=True,
            capture_output=True,
        )
        if dump_proc.returncode != 0:
            print(dump_proc.stderr, file=sys.stderr)
            return 1

        cases = [json.loads(line) for line in dump_proc.stdout.splitlines() if line.strip()]
        print(f"Loaded {len(cases)} cases across 8/16/32/64 bits ({len(cases) * 2} queries). Running Z3 differential checks...")

        discrepancies = []
        z3_models_to_eval = []
        stats_by_width = defaultdict(lambda: defaultdict(int))

        for c in cases:
            cid = c["id"]
            w = c["width"]
            name = c["name"]
            decls = c["decls"]
            allow_gave_up = c["allow_gave_up"]
            stats_by_width[w]["cases"] += 1

            # 1. Check Failing query (`Proved` vs Z3 `unsat`, `Refuted`/`Crashes` vs Z3 `sat`)
            rf = c["roc_failing"]
            zf_status, zf_model = run_z3(args.z3, c["smt_failing"], len(decls), want_model=True)
            stats_by_width[w][f"z3_failing_{zf_status}"] += 1
            if zf_status == "unknown":
                stats_by_width[w]["z3_unknown"] += 1
                if not allow_gave_up:
                    discrepancies.append(f"[{w}b] {name} (Failing): Z3 returned unknown/timeout on targeted case")
            if rf["status"] == "Proved":
                stats_by_width[w]["roc_proved"] += 1
                if zf_status not in ("unsat", "unknown"):
                    discrepancies.append(f"[{w}b] {name} (Failing): roc=Proved, z3={zf_status}")
            elif rf["status"] in ("Refuted", "Crashes"):
                stats_by_width[w][f"roc_{rf['status'].lower()}"] += 1
                if zf_status not in ("sat", "unknown"):
                    discrepancies.append(f"[{w}b] {name} (Failing): roc={rf['status']}, z3={zf_status}")
                elif zf_status == "sat":
                    pin_status = verify_roc_model_in_z3(args.z3, c["smt_failing"], decls, rf["values"])
                    if pin_status != "sat":
                        discrepancies.append(f"[{w}b] {name} (Failing model): roc={rf['values']} rejected by z3 ({pin_status})")
                    else:
                        stats_by_width[w]["roc_models_verified_by_z3"] += 1
            elif rf["status"] == "GaveUp":
                stats_by_width[w]["roc_gave_up"] += 1
                if not allow_gave_up:
                    discrepancies.append(f"[{w}b] {name} (Failing): unexpected GaveUp on targeted case")
            if zf_status == "sat" and zf_model is not None:
                z3_models_to_eval.append((cid, w, name, "F", zf_model))

            # 2. Check Holding query (`None` vs Z3 `unsat`, `Found` vs Z3 `sat`)
            rh = c["roc_holding"]
            zh_status, zh_model = run_z3(args.z3, c["smt_holding"], len(decls), want_model=True)
            stats_by_width[w][f"z3_holding_{zh_status}"] += 1
            if zh_status == "unknown":
                stats_by_width[w]["z3_unknown"] += 1
                if not allow_gave_up:
                    discrepancies.append(f"[{w}b] {name} (Holding): Z3 returned unknown/timeout on targeted case")
            if rh["status"] == "None":
                stats_by_width[w]["roc_none"] += 1
                if zh_status not in ("unsat", "unknown"):
                    discrepancies.append(f"[{w}b] {name} (Holding): roc=None, z3={zh_status}")
            elif rh["status"] == "Found":
                stats_by_width[w]["roc_found"] += 1
                if zh_status not in ("sat", "unknown"):
                    discrepancies.append(f"[{w}b] {name} (Holding): roc=Found, z3={zh_status}")
                elif zh_status == "sat":
                    pin_status = verify_roc_model_in_z3(args.z3, c["smt_holding"], decls, rh["values"])
                    if pin_status != "sat":
                        discrepancies.append(f"[{w}b] {name} (Holding model): roc={rh['values']} rejected by z3 ({pin_status})")
                    else:
                        stats_by_width[w]["roc_models_verified_by_z3"] += 1
            elif rh["status"] == "GaveUp":
                stats_by_width[w]["roc_gave_up"] += 1
                if not allow_gave_up:
                    discrepancies.append(f"[{w}b] {name} (Holding): unexpected GaveUp on targeted case")
            if zh_status == "sat" and zh_model is not None:
                z3_models_to_eval.append((cid, w, name, "H", zh_model))

        # 3. Cross-check every Z3 SAT model through `Term.holds` inside roc-star!
        models_file = os.path.join(tmpdir, "z3_models.txt")
        with open(models_file, "w") as f:
            for cid, _w, _name, mode, vals in z3_models_to_eval:
                f.write(f"{cid}|{mode}|{','.join(str(v) for v in vals)}\n")

        eval_proc = subprocess.run(
            [runner_bin, "--eval", models_file, "--per-width", str(args.per_width)],
            text=True,
            capture_output=True,
        )
        if eval_proc.returncode != 0:
            print(eval_proc.stderr, file=sys.stderr)
            return 1

        eval_lines = [ln.strip() for ln in eval_proc.stdout.splitlines() if ln.strip()]
        if len(eval_lines) != len(z3_models_to_eval):
            discrepancies.append(f"Expected {len(z3_models_to_eval)} evaluated Z3 models, got {len(eval_lines)}")
        else:
            for (cid, w, name, mode, vals), res_line in zip(z3_models_to_eval, eval_lines):
                parts = res_line.split("|", 2)
                if len(parts) != 3 or parts[2] != "OK":
                    discrepancies.append(f"[{w}b] {name} ({mode}): Z3 model {vals} disagreed with Term.holds -> {res_line}")
                else:
                    stats_by_width[w]["z3_models_verified_by_term"] += 1

        print("\n=== Z3 Differential Validation Summary ===")
        for w in sorted(stats_by_width.keys()):
            st = stats_by_width[w]
            print(
                f"  {w:2d}-bit: {st['cases']} cases | "
                f"Proved={st['roc_proved']} Refuted={st['roc_refuted']} Crashes={st['roc_crashes']} "
                f"Found={st['roc_found']} None={st['roc_none']} RocGaveUp={st['roc_gave_up']} Z3Unk={st['z3_unknown']} | "
                f"roc_models->Z3={st['roc_models_verified_by_z3']} z3_models->Term={st['z3_models_verified_by_term']}"
            )

        if discrepancies:
            print(f"\nFAILED: {len(discrepancies)} discrepancies detected:", file=sys.stderr)
            for d in discrepancies:
                print(f"  - {d}", file=sys.stderr)
            return 1

        print(f"\nPASS: 0 discrepancies across {len(cases)} cases ({len(cases) * 2} queries) at 8, 16, 32, and 64 bits!")
        return 0


if __name__ == "__main__":
    sys.exit(main())
