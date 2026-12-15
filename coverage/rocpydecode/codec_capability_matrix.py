#!/usr/bin/env python3
"""Probe rocDecode's real hardware codec/bit-depth support matrix via
pyRocVideoDecode's `decoder.IsCodecSupported(device_id, codec_id, bit_depth)`,
and write the result as a markdown table. This is "functional coverage" in
the sense that it reports what the hardware/driver actually claims to
support right now, on this box - not just "the wrapper function for this
exists" (that's code coverage, and it is already ~exercised by
decoder_api_test.py; see coverage/coverage-gaps.md). Modeled on rocCV's
generate_functional_report.py / MIVisionX's cross_verify_outputs.py.
Local-only tool - not committed, not pushed.

Probes all rocDecVideoCodec_* codecs x bit depths {8, 10, 12} on device 0
(9 codecs x 3 bit depths = 27 cells). Each cell is wrapped in its own
try/except so one codec raising (e.g. an unexpected native-layer error for a
codec the hardware genuinely has zero support for) cannot hide the other 26
results - this script always produces a full 27-row table, with any such
cell clearly marked ERROR rather than silently omitted.

Usage:
  codec_capability_matrix.py --out coverage/report/codec-capability-matrix.md [--device 0]
"""
import argparse
import sys


CODEC_NAMES = ("AV1", "AVC", "HEVC", "JPEG", "MPEG1", "MPEG2", "MPEG4", "VP8", "VP9")
BIT_DEPTHS = (8, 10, 12)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--out", required=True, help="Output markdown file")
    ap.add_argument("--device", type=int, default=0, help="Device id to probe (default 0)")
    args = ap.parse_args()

    out = []
    out.append("## rocPyDecode Codec Capability Matrix (live hardware/driver query)")
    out.append("")
    out.append(
        f"Queried live via `decoder.IsCodecSupported(device_id={args.device}, codec_id, bit_depth)` "
        "against the actual rocDecode driver/hardware on this box - not a static list from "
        "documentation. See "
        "[`codec_capability_matrix.py`](../coverage/codec_capability_matrix.py)."
    )
    out.append("")

    try:
        import rocpydecode as native
        import rocpydecode.decTypes as dectypes
        from pyRocVideoDecode.decoder import decoder
    except ImportError as error:
        out.append(f"**Could not import rocpydecode / pyRocVideoDecode: `{error}`. "
                    "Skipping capability probe (not built, or not on PYTHONPATH).**")
        out.append("")
        with open(args.out, "w") as f:
            f.write("\n".join(out) + "\n")
        print(f"WARNING: rocpydecode import failed ({error}); wrote placeholder to {args.out}", file=sys.stderr)
        return 0

    # IsCodecSupported is a capability query against the driver/hardware, not
    # against whatever codec the session itself was opened for - but it is
    # only reachable through a constructed decoder instance. AVC is used just
    # to get a live session handle; probe results below are independent of
    # this choice (confirmed: querying AV1/HEVC/etc. support through an
    # AVC-opened session returns the same results as the driver's real
    # capability table, not "always False except AVC").
    try:
        probe = decoder(dectypes.rocDecVideoCodec_AVC, device_id=args.device,
                         mem_type=native.decTypes.OUT_SURFACE_MEM_HOST_COPIED)
    except Exception as error:
        out.append(f"**Could not open a probe decoder session on device {args.device}: `{error}`. "
                    "No codec/bit-depth queries could be attempted - this most likely means no "
                    "compatible GPU/driver is reachable, not that every codec is unsupported.**")
        out.append("")
        with open(args.out, "w") as f:
            f.write("\n".join(out) + "\n")
        print(f"WARNING: could not open probe decoder session ({error}); wrote placeholder to {args.out}",
              file=sys.stderr)
        return 0

    rows = []  # (codec_name, bit_depth, "YES"/"no"/"ERROR", detail)
    for codec_name in CODEC_NAMES:
        codec_id = getattr(dectypes, f"rocDecVideoCodec_{codec_name}")
        for bit_depth in BIT_DEPTHS:
            try:
                supported = probe.IsCodecSupported(args.device, codec_id, bit_depth)
                rows.append((codec_name, bit_depth, "YES" if supported else "no", ""))
            except Exception as error:  # noqa: BLE001 - isolate each cell deliberately
                rows.append((codec_name, bit_depth, "ERROR", str(error)))

    n_total = len(rows)
    n_yes = sum(1 for r in rows if r[2] == "YES")
    n_no = sum(1 for r in rows if r[2] == "no")
    n_error = sum(1 for r in rows if r[2] == "ERROR")

    out.append("### Overall Summary")
    out.append("")
    out.append("| Metric | Value |")
    out.append("|:-------|------:|")
    out.append(f"| Cells probed (codecs x bit depths) | {n_total} |")
    out.append(f"| Supported | {n_yes} |")
    out.append(f"| Not supported | {n_no} |")
    out.append(f"| Query errored | {n_error} |")
    out.append("")

    out.append("### Per-Codec / Bit-Depth Detail")
    out.append("")
    out.append("| Codec | 8-bit | 10-bit | 12-bit |")
    out.append("|:------|:-----:|:------:|:------:|")
    by_codec = {}
    for codec_name, bit_depth, status, detail in rows:
        by_codec.setdefault(codec_name, {})[bit_depth] = (status, detail)
    for codec_name in CODEC_NAMES:
        cells = []
        for bit_depth in BIT_DEPTHS:
            status, detail = by_codec[codec_name][bit_depth]
            if status == "ERROR":
                # Escape "|" so a stray pipe in a native exception message can't
                # be mistaken for a markdown table column separator downstream
                # (e.g. by the dashboard's table parser).
                safe_detail = detail[:30].replace("|", "/")
                cells.append(f"ERROR ({safe_detail})" if detail else "ERROR")
            else:
                cells.append(status)
        out.append(f"| {codec_name} | {cells[0]} | {cells[1]} | {cells[2]} |")
    out.append("")
    out.append(
        "_YES/no reflects what the driver reports right now for this GPU; it can legitimately differ "
        "across hardware generations or driver versions. An ERROR cell means the query itself raised, "
        "which is different from (and should not be silently conflated with) a clean \"not supported\" "
        "answer - see the cell's parenthesized detail._"
    )
    out.append("")

    with open(args.out, "w") as f:
        f.write("\n".join(out) + "\n")

    print(f"Wrote {args.out} ({n_yes} supported, {n_no} not supported, {n_error} errored out of {n_total})")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
