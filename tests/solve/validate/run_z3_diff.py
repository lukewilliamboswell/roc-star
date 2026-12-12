#!/usr/bin/env python3
"""Differential validation harness: roc-star (Blast/Circuit/Engine/Rocsat) vs Z3 (QF_BV) across 8/16/32/64 bits."""

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from collections import defaultdict


def resolve_binary(cli_value: str | None, env_var: str, name: str) -> str:
    candidate = cli_value or os.environ.get(env_var) or shutil.which(name)
    if not candidate:
        raise SystemExit(
            f"error: could not find '{name}' on PATH; pass --{name} or set {env_var}"
        )
    return candidate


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


WIDTHS = (1, 3, 8, 16, 32, 64)
OPERATIONS = (
    "add sub mul add_wrap sub_wrap mul_wrap and or xor not div rem "
    "sadd ssub smul sdiv srem left right rol ror clz ctz pop guarded"
).split()


def reference(op, w, x, y):
    """Independent integer semantics. None means the operation should fault."""
    top = 1 << w
    mask = top - 1
    signed = op.startswith("s") and op[1:] in {"add", "sub", "mul", "div", "rem"}
    if signed:
        op = op[1:]
        x = x - top if x >= top // 2 else x
        y = y - top if y >= top // 2 else y
    if op in {"div", "rem", "guarded"}:
        if not y:
            return x if op == "guarded" else None
        q = abs(x) // abs(y)
        if (x < 0) != (y < 0):
            q = -q
        # Remainder stays representable even when the quotient overflows.
        result = (x - q*y) if op == "rem" else q
    elif op in {"add", "sub", "mul"}:
        result = {"add": x + y, "sub": x - y, "mul": x * y}[op]
    else:
        n = y % w
        return {
            "add_wrap": x + y, "sub_wrap": x - y, "mul_wrap": x * y,
            "and": x & y, "or": x | y, "xor": x ^ y, "not": ~x,
            "left": x << n, "right": x >> n,
            "rol": (x << n) | (x >> (w-n)), "ror": (x >> n) | (x << (w-n)),
            "clz": w - x.bit_length(), "ctz": (x & -x).bit_length() - 1 if x else w,
            "pop": x.bit_count(),
        }[op] & mask
    lo = -(top // 2) if signed else 0
    return result & mask if lo <= result < lo + top else None


def check_circuit(z3_bin, line):
    """Check existence and exclude incorrect models of out(x,y)==z for selected x,y."""
    op, width, wires, domain, holds, clauses = line.split("|")
    w, inputs, flat = int(width), json.loads(wires), json.loads(clauses)
    if len(inputs) != 3 or any(len(bits) != w for bits in inputs) or not flat or flat[-1]:
        raise ValueError(f"invalid circuit for {op}/{w}")

    def lit(i):
        return f"v{i}" if i > 0 else f"(not v{-i})"

    def pins(bits, value):
        return "(and " + " ".join(lit(b if value & (1 << i) else -b)
                                  for i, b in enumerate(bits)) + ")"

    ids = {abs(i) for i in flat + sum(inputs, []) + [int(domain), int(holds)] if i}
    script = ["(set-logic QF_BV)"] + [f"(declare-const v{i} Bool)" for i in sorted(ids)]
    clause = []
    for i in flat:
        if i:
            clause.append(lit(i))
        else:
            script.append("(assert (or " + " ".join(clause) + "))" if clause else "(assert false)")
            clause = []
    script.append(f"(assert {lit(int(domain))})")
    top = 1 << w
    points = range(top) if w <= 3 else sorted({
        0, 1, 2, 3, w - 1, w, top // 2 - 1, top // 2, top // 2 + 1, top - 2, top - 1,
    })
    cases = []
    for x in points:
        for y in points:
            expected = reference(op, w, x, y)
            result = "false" if expected is None else pins(inputs[2], expected)
            script.append(f"(push) (assert {pins(inputs[0], x)}) (assert {pins(inputs[1], y)})")
            # Both output polarities must be possible for a defined word. An
            # XOR check alone would miss a circuit with no models for an input.
            script.append(f"(check-sat-assuming ({lit(int(holds))}))")
            script.append(f"(check-sat-assuming ({lit(-int(holds))}))")
            script.append(f"(assert (xor {lit(int(holds))} {result})) (check-sat) (pop)")
            cases.append((x, y, expected))
    proc = subprocess.run([z3_bin, "-in", "-smt2"], input="\n".join(script),
                          text=True, capture_output=True, timeout=90, check=True)
    answers = proc.stdout.splitlines()
    if len(answers) != len(cases) * 3:
        raise RuntimeError(f"missing Z3 answers on {op}/{w}: {proc.stderr}")
    for i, (x, y, value) in enumerate(cases):
        actual = answers[i*3:i*3+3]
        expected = ["unsat" if value is None else "sat", "sat", "unsat"]
        if actual != expected:
            raise RuntimeError(f"{op}/{w}({x}, {y}) expected {value}, Z3 {actual} vs {expected}")
    return (op, w), len(answers)


def check_circuits(z3_bin, runner_bin):
    todo = {(op, w) for op in OPERATIONS for w in WIDTHS}
    count = 0
    data = subprocess.check_output([runner_bin, "--circuits"], text=True, timeout=180)
    for line in data.splitlines():
        key, size = check_circuit(z3_bin, line)
        todo.remove(key)
        count += size
    if todo:
        raise RuntimeError(f"missing circuits: {sorted(todo)}")
    print(f"Validated {len(OPERATIONS)} operators at {WIDTHS} bits with {count} Z3 queries.")


def main() -> int:
    parser = argparse.ArgumentParser(description="Run 8-64 bit Z3 differential checks against roc-star.")
    parser.add_argument("--roc", default=None, help="Path to roc compiler (default: $ROC or 'roc' on PATH)")
    parser.add_argument("--z3", default=None, help="Path to z3 binary (default: $Z3 or 'z3' on PATH)")
    parser.add_argument("--per-width", type=int, default=15, help="Random cases per width (8, 16, 32, 64)")
    parser.add_argument("--strict", action="store_true", help="Check raw circuits and reject every unknown or budget exit")
    args = parser.parse_args()

    roc_bin = resolve_binary(args.roc, "ROC", "roc")
    z3_bin = resolve_binary(args.z3, "Z3", "z3")

    script_dir = os.path.dirname(os.path.abspath(__file__))
    runner_roc = os.path.join(script_dir, "z3_diff_runner.roc")

    with tempfile.TemporaryDirectory(prefix="roc_z3_diff_") as tmpdir:
        runner_bin = os.path.join(tmpdir, "z3_diff_runner")
        print(f"Building {runner_roc} (--opt=speed)...")
        build_proc = subprocess.run(
            [roc_bin, "build", "--opt=speed", runner_roc, f"--output={runner_bin}"],
            text=True,
            capture_output=True,
        )
        if build_proc.returncode != 0:
            print(build_proc.stdout)
            print(build_proc.stderr, file=sys.stderr)
            return 1

        if args.strict:
            # Run this in its own process. A backend trap must fail the gate.
            observed = json.loads(subprocess.check_output(
                [runner_bin, "--native-remainder", "--divisor", "-1"], text=True, timeout=15))
            if observed != [0, 0, 0, 0]:
                raise RuntimeError(f"native signed minimum remainder by -1: {observed}")
            check_circuits(z3_bin, runner_bin)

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

        if not cases or {c["width"] for c in cases} != {8, 16, 32, 64}:
            raise RuntimeError("Incomplete SMT corpus")
        discrepancies = []
        z3_models_to_eval = []
        stats_by_width = defaultdict(lambda: defaultdict(int))

        for c in cases:
            cid = c["id"]
            w = c["width"]
            name = c["name"]
            decls = c["decls"]
            allow_gave_up = c["allow_gave_up"] and not args.strict
            if c["roc_failing"]["status"] not in {"Proved", "Refuted", "Crashes", "GaveUp"} or c["roc_holding"]["status"] not in {"None", "Found", "GaveUp"}:
                raise RuntimeError(f"unexpected status: {name}")
            stats_by_width[w]["cases"] += 1

            # 1. Check Failing query (`Proved` vs Z3 `unsat`, `Refuted`/`Crashes` vs Z3 `sat`)
            rf = c["roc_failing"]
            zf_status, zf_model = run_z3(z3_bin, c["smt_failing"], len(decls), want_model=True)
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
                    pin_status = verify_roc_model_in_z3(z3_bin, c["smt_failing"], decls, rf["values"])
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
            zh_status, zh_model = run_z3(z3_bin, c["smt_holding"], len(decls), want_model=True)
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
                    pin_status = verify_roc_model_in_z3(z3_bin, c["smt_holding"], decls, rh["values"])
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

        discrepancies.extend(check_open_equality(roc_bin))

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


def check_open_equality(roc_bin: str) -> list[str]:
    """Each fixture must fail only at the symbolic host comparison."""
    errors = []
    fixtures = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "open-equality")
    for kind in ("uint", "claim"):
        fixture = os.path.normpath(os.path.join(fixtures, kind, "main.roc"))
        proc = subprocess.run([roc_bin, "test", fixture], text=True, capture_output=True)
        output = proc.stdout + proc.stderr
        if not (
            proc.returncode == 1
            and "Solve: == and != require closed terms." in output
            and re.search(r"OpenEquality\.roc:\d+:\d+", output)
            and re.search(r"(?m)^\s*1 failed\s*$", output)
            and re.search(r"(?m)^\s*0 compiler errors\s*$", output)
        ):
            errors.append(f"Expected only an open {kind} comparison rejection in {fixture}, got exit {proc.returncode}: {output}")
    return errors


if __name__ == "__main__":
    sys.exit(main())
