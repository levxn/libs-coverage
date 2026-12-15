#!/usr/bin/env python3
"""Turn the per-frame CPU(PyAV)-vs-GPU(rocDecode) hash-match tally that
pyav_regression_test.py's check_gpu_decode() writes (see
_record_functional_coverage() there) into a markdown "functional coverage"
summary - i.e. did the GPU-decoded frames actually *match* the CPU reference
decode, not just "did this line run" (that is code coverage, a different
pillar - see coverage/coverage-gaps.md). Modeled on MIVisionX's
cross_verify_outputs.py per-kernel fidelity table and on rocCV's
generate_functional_report.py. Local-only tool - not committed, not pushed.

Each JSONL line looks like:
  {"path":"/.../AMD_driving_virtual_20-H264.mp4","timestamp":null,
   "frames_expected":30,"frames_actual":30,"frames_matched":30}

Usage:
  generate_functional_report.py --file coverage/work/<ts>/functional_coverage/pyav.jsonl \
      --out coverage/report/functional-coverage.md
"""
import argparse
import json
import os
import sys


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--file", required=True, help="JSONL file written by pyav_regression_test.py")
    ap.add_argument("--out", required=True, help="Output markdown file")
    args = ap.parse_args()

    if not os.path.exists(args.file):
        with open(args.out, "w") as f:
            f.write(
                "## rocPyDecode Functional Coverage Report (CPU-vs-GPU frame fidelity)\n\n"
                f"No functional-coverage JSONL file found at `{args.file}` - either "
                "pyav_regression_test.py did not run, or ROCPYDECODE_FUNCTIONAL_COVERAGE_FILE "
                "was not set before it ran (check run_coverage.sh).\n"
            )
        print(f"WARNING: {args.file} not found; wrote failure placeholder to {args.out}", file=sys.stderr)
        return 0

    records = []
    malformed_lines = 0
    with open(args.file, "r", errors="replace") as fh:
        for raw in fh:
            raw = raw.strip()
            if not raw:
                continue
            try:
                records.append(json.loads(raw))
            except json.JSONDecodeError:
                malformed_lines += 1

    out = []
    out.append("## rocPyDecode Functional Coverage Report (CPU-vs-GPU frame fidelity)")
    out.append("")
    out.append(
        "Unlike the code-coverage reports (`coverage-cpp.md` / `coverage-python.md`), this measures "
        "whether each GPU(rocDecode)-decoded frame actually *matched* its CPU(PyAV) reference decode "
        "(same pts + identical SHA-256 pixel digest) - computed from the same comparison "
        "`pyav_regression_test.py`'s `check_gpu_decode()` already performs; see "
        "[`pyav_regression_test.py`](../videoDecode/tests/pyav_regression_test.py) for how this is "
        "recorded without changing that test's existing pass/fail behavior."
    )
    out.append("")

    if not records:
        out.append("No records found in the JSONL file (file exists but is empty).")
        out.append("")
        with open(args.out, "w") as f:
            f.write("\n".join(out) + "\n")
        print(f"WARNING: no records in {args.file}; wrote placeholder to {args.out}", file=sys.stderr)
        return 0

    total_calls = len(records)
    total_frames_expected = sum(r.get("frames_expected", 0) for r in records)
    total_frames_matched = sum(r.get("frames_matched", 0) for r in records)
    calls_fully_matched = sum(
        1 for r in records
        if r.get("frames_expected", 0) > 0 and r.get("frames_matched", 0) == r.get("frames_expected", 0)
    )

    out.append("### Overall Summary")
    out.append("")
    out.append("| Metric | Value |")
    out.append("|:-------|------:|")
    out.append(f"| check_gpu_decode() calls recorded | {total_calls:,} |")
    pct_calls = (100.0 * calls_fully_matched / total_calls) if total_calls else 0.0
    out.append(f"| Calls with every frame matched | {calls_fully_matched:,}/{total_calls:,} (**{pct_calls:.1f}%**) |")
    pct_frames = (100.0 * total_frames_matched / total_frames_expected) if total_frames_expected else 0.0
    out.append(f"| Frames matched (all calls combined) | {total_frames_matched:,}/{total_frames_expected:,} (**{pct_frames:.1f}%**) |")
    if malformed_lines:
        out.append(f"| Malformed JSONL lines skipped | {malformed_lines:,} |")
    out.append("")

    out.append("### Per-Call Detail")
    out.append("")
    out.append("| Media | Seek Timestamp | Frames Expected | Frames Actual | Frames Matched | Match % |")
    out.append("|:------|:---------------|-----------------:|---------------:|-----------------:|--------:|")
    for r in records:
        path = os.path.basename(str(r.get("path", "")))
        ts = r.get("timestamp")
        ts_str = "start" if ts is None else str(ts)
        expected = r.get("frames_expected", 0)
        actual = r.get("frames_actual", 0)
        matched = r.get("frames_matched", 0)
        pct = (100.0 * matched / expected) if expected else 0.0
        out.append(f"| {path} | {ts_str} | {expected:,} | {actual:,} | {matched:,} | {pct:.1f}% |")
    out.append("")

    with open(args.out, "w") as f:
        f.write("\n".join(out) + "\n")

    print(f"Wrote {args.out} ({total_calls} calls, {pct_frames:.1f}% frames matched)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
