#!/usr/bin/env python3
"""Turn the stream-level MD5-check stdout logs from rocDecode's own
-md5_check mechanism (MD5Generator in utils/md5.h) into a markdown
"functional coverage" summary - i.e. did the GPU (VA-API/VCN hardware)
-decoded video stream actually *match* FFmpeg's own hardware-decode reference
digest (data/md5/), not just "did this line run" (that is code coverage, a
different pillar - see coverage/report/coverage.md). Modeled on rocJPEG's
generate_functional_report.py, adapted for rocDecode's shape: unlike
rocJPEG's RocJpegMd5Checker (one digest *per decoded image*), rocDecode's
MD5Generator keeps ONE running digest *over the whole decoded frame
sequence* of a video, so each log yields a single overall match/mismatch
result, not one per frame. Local-only tool - not committed, not pushed.

Each input log is the captured stdout of one -md5_check-enabled sample run
(videoDecode, videoDecodeMem, videoDecodeAsync), which prints:

    MD5 message digest: <32-hex-digit digest>
    MD5 digest matches the reference MD5 digest: <ref digest>
or
    MD5 digest does not match the reference MD5 digest: <ref digest>

One tag can be marked a "control" case via --control TAG (repeatable):
videoDecodeAsync's "no-copy-control" case deliberately reuses a decode
surface the parser has already recycled, so a MISMATCH there is the CORRECT,
expected outcome (proof the harness can detect decode-surface reuse), not a
fidelity failure - it's still shown in the Per-Stream Detail table, just
excluded from the Overall/Per-Sample fidelity tallies so it can't either
inflate a "100% match" headline or wrongly read as a real regression.

Usage:
  generate_functional_report.py --log <tag>=coverage/work/<ts>/md5_<tag>.log [--log ...] \
      [--control <tag>] \
      --out coverage/report/functional-coverage.md
"""
import argparse
import os
import re
import sys


DIGEST_LINE = re.compile(r"^MD5 message digest: [0-9a-f]{32}$")
MATCH_LINE = re.compile(r"^MD5 digest matches the reference MD5 digest: ")
MISMATCH_LINE = re.compile(r"^MD5 digest does not match the reference MD5 digest: ")


def parse_log(tag, path):
    """Returns (tag, matched) or None if no result line is found (sample not
    built / didn't run / log missing)."""
    if not os.path.exists(path):
        print(f"WARNING: log not found for '{tag}': {path}", file=sys.stderr)
        return None
    with open(path, "r", errors="replace") as fh:
        lines = [l.rstrip("\n") for l in fh]
    saw_digest = False
    for line in lines:
        if DIGEST_LINE.match(line):
            saw_digest = True
            continue
        if saw_digest and MATCH_LINE.match(line):
            return (tag, True)
        if saw_digest and MISMATCH_LINE.match(line):
            return (tag, False)
    return None


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--log", action="append", default=[], metavar="TAG=PATH",
                     help="A sample/codec tag and its captured stdout log, repeatable")
    ap.add_argument("--control", action="append", default=[], metavar="TAG",
                     help="Mark TAG as a regression-control case (mismatch is the correct, "
                          "expected result) - excluded from the fidelity tallies, repeatable")
    ap.add_argument("--out", required=True, help="Output markdown file")
    args = ap.parse_args()
    control_tags = set(args.control)

    out = []
    out.append("## rocDecode Functional Coverage Report (GPU decode vs FFmpeg hardware-decode MD5 fidelity)")
    out.append("")
    out.append(
        "Unlike the code-coverage report (`coverage.md`), this measures whether each "
        "VA-API/VCN hardware-decoded video stream actually produced an *exact-match* result "
        "against FFmpeg's own hardware-accelerated decode reference digest (`data/md5/`), using "
        "rocDecode's own `-md5_check` mechanism (`MD5Generator` in [`utils/md5.h`](../utils/md5.h)) "
        "across every md5_check-capable sample (videoDecode, videoDecodeMem, videoDecodeAsync). "
        "Each digest covers the whole decoded frame sequence of one stream, not one frame at a "
        "time, so this is a per-stream (not per-frame) fidelity signal."
    )
    out.append("")

    results = []  # list of (tag, matched, is_control)
    for spec in args.log:
        if "=" not in spec:
            print(f"WARNING: --log value '{spec}' is not TAG=PATH, skipping", file=sys.stderr)
            continue
        tag, path = spec.split("=", 1)
        r = parse_log(tag, path)
        if r is None:
            print(f"WARNING: no MD5 result found in log for '{tag}': {path}", file=sys.stderr)
            continue
        results.append((r[0], r[1], tag in control_tags))

    fidelity_results = [(t, ok) for t, ok, is_control in results if not is_control]

    if not results:
        out.append("No MD5-check records found (no logs parsed, or FFmpeg/ENABLE_EXTENDED_TESTS was not "
                    "available at build time - see run_coverage.sh).")
        out.append("")
        with open(args.out, "w") as f:
            f.write("\n".join(out) + "\n")
        print(f"WARNING: no MD5-check records found; wrote placeholder to {args.out}", file=sys.stderr)
        return 0

    total = len(fidelity_results)
    matched = sum(1 for _, ok in fidelity_results if ok)
    pct = (100.0 * matched / total) if total else 0.0

    out.append("### Overall Summary")
    out.append("")
    out.append("| Metric | Value |")
    out.append("|:-------|------:|")
    out.append(f"| Streams checked (all samples combined, excluding regression-control cases) | {total:,} |")
    out.append(f"| Streams with an exact-match result | {matched:,}/{total:,} (**{pct:.1f}%**) |")
    out.append("")

    def sample_of(tag):
        # e.g. "videoDecode-HEVC" -> "videoDecode", "videoDecodeAsync-sync-copy-AVC" -> "videoDecodeAsync"
        return tag.split("-", 1)[0]

    by_sample = {}
    for tag, ok in fidelity_results:
        d = by_sample.setdefault(sample_of(tag), {"total": 0, "matched": 0})
        d["total"] += 1
        d["matched"] += 1 if ok else 0

    out.append("### Per-Sample Summary")
    out.append("")
    out.append("| Sample | Matched | Total | Match % |")
    out.append("|:-------|--------:|------:|--------:|")
    for sample in sorted(by_sample):
        d = by_sample[sample]
        p = (100.0 * d["matched"] / d["total"]) if d["total"] else 0.0
        out.append(f"| {sample} | {d['matched']:,} | {d['total']:,} | {p:.1f}% |")
    out.append("")

    out.append("### Per-Stream Detail")
    out.append("")
    out.append("| Tag | Result |")
    out.append("|:----|:-------|")
    for tag, ok, is_control in results:
        if is_control:
            label = "mismatch (expected - regression control)" if not ok else "**unexpected match (control case should mismatch!)**"
        else:
            label = "match" if ok else "**MISMATCH**"
        out.append(f"| {tag} | {label} |")
    out.append("")

    with open(args.out, "w") as f:
        f.write("\n".join(out) + "\n")

    print(f"Wrote {args.out} ({matched}/{total} streams matched, {pct:.1f}%)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
