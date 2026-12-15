#!/usr/bin/env python3
"""Turn the per-image MD5-check stdout logs from rocJPEG's own
-md5_check mechanism (RocJpegMd5Checker in samples/rocjpeg_samples_utils.h)
into a markdown "functional coverage" summary - i.e. did the GPU
(VA-API/VCN hardware)-decoded image actually *match* FFmpeg's own
hardware-decode reference digest (data/md5/), not just "did this line run"
(that is code coverage, a different pillar - see coverage/report/coverage.md).
Modeled on rocPyDecode's generate_functional_report.py (CPU-vs-GPU frame
fidelity) / rocCV's generate_functional_report.py (CPU-vs-GPU numeric
fidelity). Local-only tool - not committed, not pushed.

Each input log is the captured stdout of one md5_check-enabled sample run
(jpegDecode, jpegDecodeBatched, jpegDecodeAsync, jpegDecodeBatchedAsync),
which RocJpegMd5Checker::CheckImage()/Finish() print as, per image:

    MD5 message digest: <32-hex-digit digest>  <image file name>
    MD5 digest matches the reference MD5 digest: <digest>
or
    MD5 digest does not match the reference MD5 digest: <digest> in <path>
or
    ERROR: Failed to generate the MD5 digest of the decoded image: <name>

and, once per run:

    MD5 check passed|failed: <N> of <M> decoded images match the reference MD5 digests

Usage:
  generate_functional_report.py --log <tag>=coverage/work/<ts>/md5_<tag>.log [--log ...] \
      --out coverage/report/functional-coverage.md
"""
import argparse
import os
import re
import sys


DIGEST_LINE = re.compile(r"^MD5 message digest: [0-9a-f]{32}  (?P<name>.+)$")
MATCH_LINE = re.compile(r"^MD5 digest matches the reference MD5 digest: ")
MISMATCH_LINE = re.compile(r"^MD5 digest does not match the reference MD5 digest: ")
ERROR_LINE = re.compile(r"^ERROR: Failed to generate the MD5 digest of the decoded image: (?P<name>.+)$")


def parse_log(tag, path):
    """Returns a list of (sample_tag, image_name, matched) tuples for one log."""
    records = []
    if not os.path.exists(path):
        print(f"WARNING: log not found for '{tag}': {path}", file=sys.stderr)
        return records
    with open(path, "r", errors="replace") as fh:
        lines = [l.rstrip("\n") for l in fh]
    pending_name = None
    for line in lines:
        m = DIGEST_LINE.match(line)
        if m:
            pending_name = m.group("name")
            continue
        if pending_name is not None and MATCH_LINE.match(line):
            records.append((tag, pending_name, True))
            pending_name = None
            continue
        if pending_name is not None and MISMATCH_LINE.match(line):
            records.append((tag, pending_name, False))
            pending_name = None
            continue
        m = ERROR_LINE.match(line)
        if m:
            records.append((tag, m.group("name"), False))
            pending_name = None
            continue
    return records


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--log", action="append", default=[], metavar="TAG=PATH",
                     help="A sample tag and its captured stdout log, repeatable")
    ap.add_argument("--out", required=True, help="Output markdown file")
    args = ap.parse_args()

    out = []
    out.append("## rocJPEG Functional Coverage Report (GPU decode vs FFmpeg hardware-decode MD5 fidelity)")
    out.append("")
    out.append(
        "Unlike the code-coverage report (`coverage.md`), this measures whether each "
        "VA-API/VCN hardware-decoded image actually produced an *exact-match* result against "
        "FFmpeg's own hardware-accelerated decode reference digest (`data/md5/`), using rocJPEG's "
        "own `-md5_check` mechanism (`RocJpegMd5Checker` in "
        "[`samples/rocjpeg_samples_utils.h`](../samples/rocjpeg_samples_utils.h)) across every "
        "md5_check-capable sample (jpegDecode, jpegDecodeBatched, jpegDecodeAsync, "
        "jpegDecodeBatchedAsync)."
    )
    out.append("")

    all_records = []
    for spec in args.log:
        if "=" not in spec:
            print(f"WARNING: --log value '{spec}' is not TAG=PATH, skipping", file=sys.stderr)
            continue
        tag, path = spec.split("=", 1)
        all_records.extend(parse_log(tag, path))

    if not all_records:
        out.append("No MD5-check records found (no logs parsed, or FFmpeg was not available at build time - "
                    "see run_coverage.sh).")
        out.append("")
        with open(args.out, "w") as f:
            f.write("\n".join(out) + "\n")
        print(f"WARNING: no MD5-check records found; wrote placeholder to {args.out}", file=sys.stderr)
        return 0

    total = len(all_records)
    matched = sum(1 for _, _, ok in all_records if ok)
    pct = (100.0 * matched / total) if total else 0.0

    out.append("### Overall Summary")
    out.append("")
    out.append("| Metric | Value |")
    out.append("|:-------|------:|")
    out.append(f"| Images checked (all samples combined) | {total:,} |")
    out.append(f"| Images with an exact-match result | {matched:,}/{total:,} (**{pct:.1f}%**) |")
    out.append("")

    by_sample = {}
    for tag, name, ok in all_records:
        d = by_sample.setdefault(tag, {"total": 0, "matched": 0})
        d["total"] += 1
        d["matched"] += 1 if ok else 0

    out.append("### Per-Sample Summary")
    out.append("")
    out.append("| Sample | Matched | Total | Match % |")
    out.append("|:-------|--------:|------:|--------:|")
    for tag in sorted(by_sample):
        d = by_sample[tag]
        p = (100.0 * d["matched"] / d["total"]) if d["total"] else 0.0
        out.append(f"| {tag} | {d['matched']:,} | {d['total']:,} | {p:.1f}% |")
    out.append("")

    out.append("### Per-Image Detail")
    out.append("")
    out.append("| Sample | Image | Result |")
    out.append("|:-------|:------|:-------|")
    for tag, name, ok in all_records:
        out.append(f"| {tag} | {name} | {'match' if ok else '**MISMATCH**'} |")
    out.append("")

    with open(args.out, "w") as f:
        f.write("\n".join(out) + "\n")

    print(f"Wrote {args.out} ({matched}/{total} images matched, {pct:.1f}%)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
