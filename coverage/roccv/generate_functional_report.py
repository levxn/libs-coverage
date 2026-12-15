#!/usr/bin/env python3
"""Turn the per-operator-binary JSONL files written by test_helpers.hpp's
FunctionalCoverageRecorder into a markdown "functional coverage" summary -
i.e. did the GPU result actually *match* the CPU golden-model result,
not just "did this line run" (that is code coverage, a different pillar;
see coverage/coverage-gaps.md item 2/3 for why the two are not the same
thing here). Modeled on MIVisionX's cross_verify_outputs.py per-kernel
fidelity table. Local-only tool - not committed, not pushed.

Each JSONL line looks like:
  {"binary":"test_op_resize","case":"TestCorrectness<...>(...)",
   "compare_fn":"CompareVectorsNear","elements":30000,"exact_match":29998,
   "max_abs_diff":1.0}

Usage:
  generate_functional_report.py --dir coverage/work/<ts>/functional_coverage \
      --out coverage/report/functional-coverage.md
"""
import argparse
import glob
import json
import os
import sys


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--dir", required=True, help="Directory containing <binary>.jsonl files")
    ap.add_argument("--out", required=True, help="Output markdown file")
    args = ap.parse_args()

    jsonl_files = sorted(glob.glob(os.path.join(args.dir, "*.jsonl")))

    if not jsonl_files:
        with open(args.out, "w") as f:
            f.write(
                "## rocCV Functional Coverage Report (CPU-vs-GPU numeric fidelity)\n\n"
                "No functional-coverage JSONL files found under "
                f"`{args.dir}` - either no operator test binaries ran, or "
                "test_helpers.hpp's FunctionalCoverageRecorder did not flush "
                "(check ROCCV_FUNCTIONAL_COVERAGE_DIR was set before ctest ran).\n"
            )
        print(f"WARNING: no JSONL files found under {args.dir}; wrote failure placeholder to {args.out}",
              file=sys.stderr)
        return 0

    per_operator = {}  # binary name -> list of records
    malformed_lines = 0
    for path in jsonl_files:
        binary = os.path.splitext(os.path.basename(path))[0]
        with open(path, "r", errors="replace") as fh:
            for raw in fh:
                raw = raw.strip()
                if not raw:
                    continue
                try:
                    rec = json.loads(raw)
                except json.JSONDecodeError:
                    malformed_lines += 1
                    continue
                per_operator.setdefault(binary, []).append(rec)

    out = []
    out.append("## rocCV Functional Coverage Report (CPU-vs-GPU numeric fidelity)")
    out.append("")
    out.append(
        "Unlike the code-coverage report (`coverage.md`), this measures whether each operator's "
        "GPU result actually *matched* its CPU golden-model reference - exact-match-% and the worst "
        "max-abs-diff seen, per operator test binary. Computed from the same `CompareVectors`/"
        "`CompareVectorsNear` calls the C++ test suite already runs; see "
        "[`test_helpers.hpp`](../tests/roccv/cpp/include/test_helpers.hpp) for how this is recorded "
        "without changing any existing test's pass/fail behavior."
    )
    out.append("")

    total_cases = sum(len(v) for v in per_operator.values())
    total_exact_cases = sum(
        1 for recs in per_operator.values() for r in recs
        if r.get("elements", 0) > 0 and r.get("exact_match", 0) == r.get("elements", 0)
    )
    total_elements = sum(r.get("elements", 0) for recs in per_operator.values() for r in recs)
    total_exact_elements = sum(r.get("exact_match", 0) for recs in per_operator.values() for r in recs)
    overall_max_diff = max(
        (r.get("max_abs_diff", 0.0) for recs in per_operator.values() for r in recs), default=0.0
    )

    out.append("### Overall Summary")
    out.append("")
    out.append("| Metric | Value |")
    out.append("|:-------|------:|")
    out.append(f"| Operator binaries reporting | {len(per_operator):,} |")
    out.append(f"| Comparison calls (TEST_CASE x CompareVectors*) | {total_cases:,} |")
    pct_cases = (100.0 * total_exact_cases / total_cases) if total_cases else 0.0
    out.append(f"| Calls with a 100% exact-match result | {total_exact_cases:,}/{total_cases:,} (**{pct_cases:.1f}%**) |")
    pct_elems = (100.0 * total_exact_elements / total_elements) if total_elements else 0.0
    out.append(f"| Elements exact-matched (all calls combined) | {total_exact_elements:,}/{total_elements:,} (**{pct_elems:.1f}%**) |")
    out.append(f"| Worst max-abs-diff seen across all operators | {overall_max_diff:g} |")
    if malformed_lines:
        out.append(f"| Malformed JSONL lines skipped | {malformed_lines:,} |")
    out.append("")

    out.append("### Per-Operator Detail")
    out.append("")
    out.append("| Operator | Calls | Exact-Match Calls | Exact-Match % | Elements Exact-Matched | Worst Max-Abs-Diff |")
    out.append("|:---------|------:|-------------------:|---------------:|------------------------:|--------------------:|")

    for binary in sorted(per_operator.keys()):
        recs = per_operator[binary]
        n_calls = len(recs)
        n_exact_calls = sum(1 for r in recs if r.get("elements", 0) > 0 and r.get("exact_match", 0) == r.get("elements", 0))
        n_elements = sum(r.get("elements", 0) for r in recs)
        n_exact_elements = sum(r.get("exact_match", 0) for r in recs)
        worst_diff = max((r.get("max_abs_diff", 0.0) for r in recs), default=0.0)
        pct = (100.0 * n_exact_calls / n_calls) if n_calls else 0.0
        elem_str = f"{n_exact_elements:,}/{n_elements:,}"
        out.append(f"| {binary} | {n_calls:,} | {n_exact_calls:,} | {pct:.1f}% | {elem_str} | {worst_diff:g} |")

    out.append("")
    out.append(
        "_A call with Worst-Max-Abs-Diff > 0 but still passing means the operator's tolerance "
        "(`CompareVectorsNear`'s `delta`) absorbed a real, nonzero numeric difference between the "
        "CPU and GPU implementations - not a bug in this report, just a reminder that \"passed\" and "
        "\"bit-identical\" are not the same claim._"
    )
    out.append("")

    with open(args.out, "w") as f:
        f.write("\n".join(out) + "\n")

    print(f"Wrote {args.out} ({len(per_operator)} operators, {total_cases} comparison calls, "
          f"{pct_cases:.1f}% exact-match calls)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
