#!/usr/bin/env python3
"""Turn openvx-mark's `scripts/cross_verify_outputs.py --json` output into
coverage/report/functional-coverage.md, in the markdown shape the shared
coverage-scripts/gen_dashboard.py dashboard expects (## Title, intro,
### Section table(s), a trailing note). Local-only tool - not committed,
not pushed.

Real JSON shape (confirmed from a live run against this repo):
  {
    "left_label": "OpenCV", "right_label": "MIVisionX",
    "left_dir": "...", "right_dir": "...", "all_pass": bool,
    "results": [
      {"name": str, "tolerance": number, "passed": bool, "ok": bool,
       "reason": str, "max_abs_diff": number, "mean_abs_diff": float,
       "psnr_db": float|Infinity, "frac_exact": float, "border_crop": int},
      ...
    ]
  }

Unlike rocCV/rocPyDecode's fidelity metric (one CPU-vs-GPU alternate code
path inside the same repo, where "exact match" is the natural pass bar),
MIVisionX is cross-checked against a THIRD-PARTY reference (OpenCV), and a
few kernels (Box3x3, Gaussian3x3) are *designed* to tolerate a small
disagreement (fixed-point rounding direction, border handling) - "passed"
(within the per-kernel tolerance) is the meaningful pass/fail bar here, not
raw exact-match. Both are reported; the headline is "within tolerance".

Usage:
  generate_functional_report.py --json cross-verify.json --log cross_verify.log \
      --out functional-coverage.md
"""
import argparse
import json
import math
import os
import sys


TITLE = "MIVisionX vs OpenCV Cross-Impl Fidelity Report"


def fmt_num(x):
    if isinstance(x, float):
        if math.isinf(x):
            return "\u221e"  # infinity symbol, matches cross_verify_outputs.py's own stdout
        if x == int(x):
            return str(int(x))
        return f"{x:.3f}"
    return str(x)


def write_fallback(out_path: str, reason: str, log_path: str) -> None:
    lines = [f"## {TITLE}", "", f"_{reason}_", ""]
    if log_path and os.path.exists(log_path):
        with open(log_path, errors="replace") as f:
            log_text = f.read()
        lines.append("<details><summary>Raw cross_verify_outputs.py output</summary>")
        lines.append("")
        lines.append("```")
        lines.append(log_text.rstrip("\n"))
        lines.append("```")
        lines.append("")
        lines.append("</details>")
        lines.append("")
    with open(out_path, "w") as f:
        f.write("\n".join(lines) + "\n")


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--json", required=True, help="cross_verify_outputs.py --json output file")
    ap.add_argument("--log", required=True, help="Captured stdout of the cross_verify_outputs.py run")
    ap.add_argument("--out", required=True, help="Output markdown file")
    args = ap.parse_args()

    if not os.path.exists(args.json):
        write_fallback(
            args.out,
            "No structured JSON output found (cross_verify_outputs.py may not "
            "have run) - showing the raw run output below instead.",
            args.log,
        )
        print(f"WARNING: {args.json} not found; wrote fallback report to {args.out}", file=sys.stderr)
        return 0

    with open(args.json) as f:
        try:
            data = json.load(f)
        except json.JSONDecodeError as e:
            write_fallback(args.out, f"JSON output was not valid JSON ({e}) - showing raw run output below instead.", args.log)
            print(f"WARNING: {args.json} did not parse as JSON; wrote fallback report to {args.out}", file=sys.stderr)
            return 0

    results = data.get("results", [])
    if not results:
        write_fallback(args.out, "cross_verify_outputs.py produced no per-kernel results.", args.log)
        print(f"WARNING: no results in {args.json}; wrote fallback report to {args.out}", file=sys.stderr)
        return 0

    left = data.get("left_label", "left")
    right = data.get("right_label", "right")
    n = len(results)
    n_passed = sum(1 for r in results if r.get("passed"))
    n_exact = sum(1 for r in results if r.get("frac_exact") == 1.0)
    mean_frac_exact = sum(r.get("frac_exact", 0.0) for r in results) / n
    diffs = [r.get("max_abs_diff", 0) for r in results]
    worst_diff = max(diffs) if diffs else 0
    pass_pct = round(100.0 * n_passed / n, 1)
    exact_pct = round(100.0 * n_exact / n, 1)
    mean_exact_pct = round(100.0 * mean_frac_exact, 1)

    lines = []
    lines.append(f"## {TITLE}")
    lines.append("")
    lines.append(
        f"Unlike the code-coverage report (`coverage.md`), this measures whether "
        f"MIVisionX's CPU-backend output for each shared vision kernel actually "
        f"*matches* OpenCV's reference output - computed by openvx-mark's own "
        f"`scripts/cross_verify_outputs.py` from `--dump-outputs` sentinel-kernel "
        f"dumps of `openvx-mark` (backed by this repo's `libopenvx.so`, left label "
        f"here is `{right}`) and `opencv-mark` (backed by system OpenCV, `{left}`). "
        f"This is the one library in this effort where the reference implementation "
        f"being compared against is a third-party library rather than an alternate "
        f"code path inside the repo itself - see [`coverage/run_coverage.sh`](../coverage/run_coverage.sh) "
        f"Part 2 for how the two dumps are produced."
    )
    lines.append("")
    lines.append("### Overall Summary")
    lines.append("")
    lines.append("| Metric | Value |")
    lines.append("|:-------|------:|")
    lines.append(f"| Kernels compared ({left} vs {right}) | {n} |")
    lines.append(f"| Kernels within tolerance (PASS) | {n_passed}/{n} (**{pass_pct}%**) |")
    lines.append(f"| Kernels with a 100% exact-match result | {n_exact}/{n} (**{exact_pct}%**) |")
    lines.append(f"| Mean exact-matched fraction across kernels | **{mean_exact_pct}%** |")
    lines.append(f"| Worst max-abs-diff seen across all kernels | {fmt_num(worst_diff)} |")
    lines.append("")
    lines.append("### Per-Kernel Detail")
    lines.append("")
    lines.append("| Kernel | Tolerance | Max-Abs-Diff | Mean-Abs-Diff | PSNR (dB) | Exact % | Border-Crop | Status |")
    lines.append("|:-------|----------:|-------------:|---------------:|----------:|--------:|------------:|:------:|")
    for r in sorted(results, key=lambda r: r.get("name", "")):
        status = "PASS" if r.get("passed") else "FAIL"
        exact_pct_row = round(100.0 * r.get("frac_exact", 0.0), 1)
        lines.append(
            f"| `{r.get('name')}` | {fmt_num(r.get('tolerance', 0))} | {fmt_num(r.get('max_abs_diff', 0))} | "
            f"{fmt_num(r.get('mean_abs_diff', 0.0))} | {fmt_num(r.get('psnr_db', 0.0))} | {exact_pct_row}% | "
            f"{r.get('border_crop', 0)} | {status} |"
        )
    lines.append("")
    lines.append(
        "_Tolerance philosophy: `max-abs-diff` is the largest raw-unit disagreement "
        "between corresponding pixels after cropping the border-ring (where OpenVX "
        "`BORDER_UNDEFINED` produces unspecified output by spec). Tolerances are tuned "
        "per kernel to absorb known-acceptable spec differences (border modes, "
        "fixed-point rounding direction) - see `RULES` in openvx-mark's "
        "`scripts/cross_verify_outputs.py` for the per-kernel rationale._"
    )
    lines.append("")

    with open(args.out, "w") as f:
        f.write("\n".join(lines) + "\n")
    print(f"Wrote {args.out}: {n} kernels, {n_passed}/{n} within tolerance.", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
