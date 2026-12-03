#!/usr/bin/env python3
"""A/B of two ShaderBench builds, case by case, alternating, so other GPU load and clocks hit both alike.

    Benchmarks/ShaderBench/ab.py BASE_BIN NEW_BIN [--filter REGEX] [--rounds N] [--out DIR]

Per case and round: BASE then NEW (NEW then BASE on odd rounds). Reports the lowest median and lowest min of each over
the rounds, NEW against BASE, and how far NEW's output moved from BASE's (NEW --reference BASE's output).
"""
import argparse
import json
import pathlib
import re
import subprocess
import sys
import tempfile


def run(binary, case, out, reference=None, samples=25):
    args = [binary, "--filter", f"^{re.escape(case)}$", "--samples", str(samples), "--out", str(out)]
    if reference:
        args += ["--reference", str(reference)]
    proc = subprocess.run(args, capture_output=True, text=True, timeout=300)
    if proc.returncode != 0:
        raise SystemExit(f"{binary} {case} failed:\n{proc.stdout}{proc.stderr}")
    result = json.loads((out / "report.json").read_text())[0]
    line = proc.stdout.strip().splitlines()[-1]
    return result, line


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("base")
    parser.add_argument("new")
    parser.add_argument("--filter", default=".")
    parser.add_argument("--rounds", type=int, default=3)
    parser.add_argument("--samples", type=int, default=25)
    parser.add_argument("--out", default=None, help="writes ab.md and ab.json here")
    args = parser.parse_args()

    cases = subprocess.run([args.base, "--list", "--filter", args.filter], capture_output=True, text=True, check=True).stdout.split()
    work = pathlib.Path(tempfile.mkdtemp(prefix="shaderbench-ab-"))
    rows = []
    for case in cases:
        base_runs, new_runs, drift = [], [], ""
        for round in range(args.rounds):
            order = [("base", args.base), ("new", args.new)]
            if round % 2:
                order.reverse()
            for name, binary in order:
                out = work / name
                out.mkdir(exist_ok=True)
                if name == "new":
                    result, line = run(binary, case, out, reference=work / "base" if (work / "base" / f"{case}.bin").exists() else None, samples=args.samples)
                    fields = line.split()
                    if len(fields) >= 10:
                        drift = " ".join(fields[6:])
                    new_runs.append(result)
                else:
                    result, _ = run(binary, case, out, samples=args.samples)
                    base_runs.append(result)
        base_median = min(r["median"] for r in base_runs)
        new_median = min(r["median"] for r in new_runs)
        base_min = min(r["min"] for r in base_runs)
        new_min = min(r["min"] for r in new_runs)
        row = {
            "case": case,
            "passes": f'{base_runs[0]["passes"]}→{new_runs[0]["passes"]}',
            "base_median": base_median,
            "new_median": new_median,
            "delta_median": (new_median / base_median - 1) * 100,
            "base_min": base_min,
            "new_min": new_min,
            "delta_min": (new_min / base_min - 1) * 100,
            "drift": drift,
        }
        rows.append(row)
        print(f'{case:38} {row["passes"]:5} {base_median:9.1f} → {new_median:9.1f} µs {row["delta_median"]:+6.1f}%  (min {row["delta_min"]:+6.1f}%)  drift(maxΔ meanΔ PSNR px): {drift}', flush=True)

    if args.out:
        out = pathlib.Path(args.out)
        out.mkdir(parents=True, exist_ok=True)
        (out / "ab.json").write_text(json.dumps(rows, indent=2))
        lines = [
            "| case | passes | base µs | new µs | Δ median | Δ min | drift: maxΔcode meanΔcode PSNR differing-px |",
            "|---|---|---:|---:|---:|---:|---|",
        ]
        for r in rows:
            lines.append(
                f'| {r["case"]} | {r["passes"]} | {r["base_median"]:.1f} | {r["new_median"]:.1f} | {r["delta_median"]:+.1f}% | {r["delta_min"]:+.1f}% | {r["drift"]} |'
            )
        (out / "ab.md").write_text("\n".join(lines) + "\n")


if __name__ == "__main__":
    sys.exit(main())
