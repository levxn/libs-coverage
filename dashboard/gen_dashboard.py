#!/usr/bin/env python3
"""Generate a single self-contained Codecov-style HTML dashboard for
rocAL / rocCV / rocPyDecode coverage, from the LCOV reports already
produced by each repo's coverage/run_coverage.sh."""
import json
import os
import re
import time

SOURCES = [
    {
        "key": "rpp",
        "label": "RPP",
        "sublabel": "single build - BACKEND=HIP builds both HOST (AVX2/SSE) and HIP code paths into one librpp.so; full GoogleTest suite (utilities/test, one ctest per operator) across datatype/layout/ROI/size/backend",
        "lcov": "~/libs-coverage/output/rpp/report/coverage.lcov",
        "root": "~/libs-coverage/libs/rocm-libraries/projects/rpp/",
    },
    {
        "key": "mivisionx",
        "label": "MIVisionX",
        "sublabel": "AMD OpenVX engine (amd_openvx/) - CPU + HIP backends (conformance/API/GDF/vision tests, merged)",
        "lcov": [
            "~/libs-coverage/output/mivisionx/report/coverage-cpu.lcov",
            "~/libs-coverage/output/mivisionx/report/coverage-hip.lcov",
        ],
        "root": "~/libs-coverage/libs/MIVisionX/",
    },
    {
        "key": "rocal",
        "label": "rocAL",
        "sublabel": "CPU + HIP backends (cpp_api/pybind/python_api tests, merged)",
        "root": "~/libs-coverage/libs/rocAL/",
        # Two data variants, selectable as a "Current / With Jenkins" tab
        # inside this library's own Code Coverage sub-tab (not a separate
        # top-level card) - see compute_backend_split()'s BACKEND_SPLIT
        # lookup via each variant's own backend_split_key.
        "variants": [
            {
                "key": "current",
                "label": "Current",
                "lcov": [
                    "~/libs-coverage/output/rocal/report/coverage-cpu.lcov",
                    "~/libs-coverage/output/rocal/report/coverage-hip.lcov",
                ],
                "backend_split_key": "rocal",
            },
            {
                "key": "jenkins",
                "label": "With Jenkins",
                "tooltip": (
                    "Same CPU+HIP installs, PLUS the Jenkins/manual-QA "
                    "coverage gap-closing suites: testAllScripts.sh's full "
                    "augmentation matrix, image_augmentation, "
                    "multiple_dataloaders_test, the video_tests matrix, and "
                    "numpy_reader.py."
                ),
                "lcov": [
                    "~/libs-coverage/output/rocal/report/coverage-cpu-jenkins.lcov",
                    "~/libs-coverage/output/rocal/report/coverage-hip-jenkins.lcov",
                ],
                "backend_split_key": "rocal_jenkins",
            },
        ],
    },
    {
        "key": "roccv",
        "label": "rocCV",
        "sublabel": "single build - CPU+HIP runtime dispatch, C++ + Python bindings",
        "lcov": "~/libs-coverage/output/roccv/report/coverage.lcov",
        "root": "~/libs-coverage/libs/rocCV/",
    },
    {
        "key": "rocjpeg",
        "label": "rocJPEG",
        "sublabel": "single build - GPU-only (VA-API + HIP post-process kernels, no CPU decode path); full ctest suite (decode format/crop/batch/async/caps matrix, negative-API tests, MD5 checks), merged",
        "lcov": "~/libs-coverage/output/rocjpeg/report/coverage.lcov",
        "root": "~/libs-coverage/libs/rocm-systems/projects/rocjpeg/",
    },
    {
        "key": "rocdecode",
        "label": "rocDecode",
        "sublabel": "single build - GPU/VA-API decode (src/rocdecode) + optional FFmpeg-based CPU decode (src/rocdecode-host), merged; full ctest suite (raw/rocdec/caps/negative-API/destroy-at-exit/device-context + FFmpeg-based decode/batch/RGB/mem/async matrix, MD5 checks)",
        "lcov": "~/libs-coverage/output/rocdecode/report/coverage.lcov",
        "root": "~/libs-coverage/libs/rocm-systems/projects/rocdecode/",
    },
    {
        "key": "rocpydecode",
        "label": "rocPyDecode",
        "sublabel": "compiled rocpydecode / rocpyjpegdecode extensions + pyRocVideoDecode / pyRocJpegDecode wrapper layer",
        "lcov": [
            "~/libs-coverage/output/rocpydecode/report/coverage-cpp.lcov",
            "~/libs-coverage/output/rocpydecode/report/coverage-python.lcov",
        ],
        "root": "~/libs-coverage/libs/rocPyDecode/",
    },
]

def _expand_lcov(val):
    return (
        [os.path.expanduser(p) for p in val]
        if isinstance(val, list)
        else os.path.expanduser(val)
    )


def _last_updated(paths):
    """Human-readable 'most recently modified' timestamp across a set of
    already-expanded lcov paths - the simplest honest proxy for 'when was
    this library's coverage data actually generated', without needing to
    separately track/parse each repo's own coverage/work/<timestamp>/ dirs.
    Returns None (rendered as nothing, not a stale/wrong date) if none of
    the files exist."""
    mtimes = [os.path.getmtime(p) for p in paths if os.path.exists(p)]
    if not mtimes:
        return None
    return time.strftime("%Y-%m-%d %H:%M", time.localtime(max(mtimes)))


for _src in SOURCES:
    _src["root"] = os.path.expanduser(_src["root"])
    if "lcov" in _src:
        _src["lcov"] = _expand_lcov(_src["lcov"])
    for _variant in _src.get("variants", []):
        _variant["lcov"] = _expand_lcov(_variant["lcov"])

MAX_FILE_BYTES = 400_000  # don't embed pathologically huge generated files

# Functional coverage: a different pillar from code coverage above - it
# answers "when a test DID run, did its result actually match the correct
# answer" (CPU-golden-model-vs-GPU numeric/frame fidelity, live hardware
# capability), not "did this line execute". Sourced from the markdown
# reports already produced by each repo's coverage/run_coverage.sh (rocCV's
# test_helpers.hpp CompareVectors*/pyav_regression_test.py's per-frame hash
# tally / codec_capability_matrix.py). rocAL is intentionally excluded - see
# skipped_reason below.
FUNCTIONAL_SOURCES = [
    {
        "lib": "rpp",
        "label": "RPP",
        "intro": (
            "measures whether RPP's GoogleTest suite actually matched an independent, "
            "host-computed reference model (<code>src/reference/*_ref.hpp</code>) within a "
            "numeric tolerance (<code>compare.hpp</code>) - not just whether the test process "
            "exited cleanly. A suite can pass while absorbing real numerical drift inside that "
            "tolerance; the tables below surface the exact OK/FAILED/SKIPPED tally per operator "
            "instead of hiding it behind one checkmark."
        ),
        "reports": [
            {"key": "fidelity", "title": "GoogleTest vs Independent Host-Computed Reference Models",
             "path": "~/libs-coverage/output/rpp/report/functional-coverage.md"},
        ],
    },
    {
        "lib": "mivisionx",
        "label": "MIVisionX",
        "intro": (
            "measures whether MIVisionX's kernel results actually matched an independent "
            "OpenCV cross-implementation reference when a conformance test ran - not whether "
            "the test merely executed. The table below surfaces the per-check numeric fidelity "
            "instead of a single pass/fail checkmark."
        ),
        "reports": [
            {"key": "fidelity", "title": "MIVisionX vs OpenCV Cross-Impl Fidelity",
             "path": "~/libs-coverage/output/mivisionx/report/functional-coverage.md"},
        ],
    },
    {
        "lib": "rocal",
        "label": "rocAL",
        "intro": (
            "would measure whether rocAL's augmentation output actually matched an independent "
            "reference image bank - but that underlying reference-check "
            "(<code>image_comparison.py</code>) has known correctness bugs of its own, so this "
            "pillar is skipped here rather than shown dressed up as clean."
        ),
        "skipped_reason": (
            "Skipped by design. rocAL's existing image_comparison.py reference-check has "
            "documented correctness/integrity bugs (see coverage/coverage-gaps.md) that would "
            "make a derived fidelity metric misleading rather than trustworthy - showing a "
            "clean number here would hide that problem instead of surfacing it. Revisit once "
            "those bugs are fixed."
        ),
        "reports": [],
    },
    {
        "lib": "roccv",
        "label": "rocCV",
        "intro": (
            "measures whether rocCV's HIP-dispatch kernel results actually matched its own "
            "CPU-dispatch path numerically (<code>test_helpers.hpp</code>'s "
            "<code>CompareVectors*</code>), not just whether the test exited zero."
        ),
        "reports": [
            {"key": "fidelity", "title": "CPU vs GPU Numeric Fidelity",
             "path": "~/libs-coverage/output/roccv/report/functional-coverage.md"},
        ],
    },
    {
        "lib": "rocjpeg",
        "label": "rocJPEG",
        "intro": (
            "measures whether the hardware JPEG decode path (VA-API/VCN) actually produced "
            "the same decoded output, byte-for-byte (MD5 hash comparison), as independently "
            "decoding the same image with FFmpeg - not just whether the decode call returned "
            "success."
        ),
        "reports": [
            {"key": "fidelity", "title": "GPU (VA-API/VCN) vs FFmpeg Hardware-Decode MD5 Fidelity",
             "path": "~/libs-coverage/output/rocjpeg/report/functional-coverage.md"},
            {"key": "codecs", "title": "Capability Matrix (chroma subsampling x output format)",
             "path": "~/libs-coverage/output/rocjpeg/report/capability-matrix.md"},
        ],
    },
    {
        "lib": "rocdecode",
        "label": "rocDecode",
        "intro": (
            "measures whether the hardware video decode path (VA-API/VCN) actually produced "
            "the same decoded output, byte-for-byte (MD5 hash comparison), as independently "
            "decoding the same stream with FFmpeg - not just whether the decode call returned "
            "success."
        ),
        "reports": [
            {"key": "fidelity", "title": "GPU (VA-API/VCN) vs FFmpeg Hardware-Decode MD5 Fidelity",
             "path": "~/libs-coverage/output/rocdecode/report/functional-coverage.md"},
            {"key": "codecs", "title": "Capability Matrix (codec x chroma format x bit depth)",
             "path": "~/libs-coverage/output/rocdecode/report/capability-matrix.md"},
        ],
    },
    {
        "lib": "rocpydecode",
        "label": "rocPyDecode",
        "intro": (
            "measures whether rocPyDecode's compiled extension actually produced the same "
            "decoded frame, byte-for-byte, as the independent pyav/FFmpeg-based Python "
            "reference path - not just whether the call returned without raising."
        ),
        "reports": [
            {"key": "fidelity", "title": "CPU vs GPU Frame Fidelity",
             "path": "~/libs-coverage/output/rocpydecode/report/functional-coverage.md"},
            {"key": "codecs", "title": "Codec Capability Matrix",
             "path": "~/libs-coverage/output/rocpydecode/report/codec-capability-matrix.md"},
        ],
    },
]

for _src in FUNCTIONAL_SOURCES:
    for _r in _src.get("reports", []):
        _r["path"] = os.path.expanduser(_r["path"])


def parse_markdown_report(path):
    """Minimal parser for the specific markdown shape generate_functional_report.py /
    codec_capability_matrix.py produce: a '## Title', an optional intro paragraph,
    one or more '### Section' headed GFM tables, and optional trailing '_italic_' notes."""
    with open(path, "r", errors="replace") as fh:
        text = fh.read()
    lines = text.split("\n")
    title = ""
    intro_parts = []
    sections = []
    notes = []
    cur = None
    sep_re = re.compile(r"^:?-+:?$")
    for line in lines:
        stripped = line.strip()
        if stripped.startswith("## ") and not title:
            title = stripped[3:].strip()
        elif stripped.startswith("### "):
            cur = {"name": stripped[4:].strip(), "headers": [], "rows": []}
            sections.append(cur)
        elif stripped.startswith("|") and stripped.endswith("|"):
            cells = [c.strip() for c in stripped.strip("|").split("|")]
            if all(sep_re.match(c) for c in cells):
                continue  # header/body separator row
            if cur is not None:
                if not cur["headers"]:
                    cur["headers"] = cells
                else:
                    cur["rows"].append(cells)
        elif stripped.startswith("_") and stripped.endswith("_") and len(stripped) > 2:
            notes.append(stripped[1:-1].strip())
        elif cur is None and title and stripped and not stripped.startswith("#"):
            intro_parts.append(stripped)
    return {"title": title, "intro": " ".join(intro_parts), "sections": sections, "notes": notes}


def _find_row_value(sections, section_name, metric_substr):
    for sec in sections:
        if sec["name"] != section_name:
            continue
        for row in sec["rows"]:
            if len(row) >= 2 and metric_substr.lower() in row[0].lower():
                return row[1]
    return None


def compute_headline(report_key, sections):
    """A single clean {label, value_str, pct} summary per report, for the Overview
    cards and per-library sub-tab header - computed once here from the already
    -parsed table data (not re-scraped from markdown prose in JS)."""
    pct_re = re.compile(r"\(\*\*([\d.]+)%\*\*\)")
    if report_key == "fidelity":
        for substr, label in (("within tolerance", "Kernels within tolerance"),
                               ("exact-match result", "Exact-match calls"),
                               ("every frame matched", "Calls: all frames matched")):
            val = _find_row_value(sections, "Overall Summary", substr)
            if val:
                m = pct_re.search(val)
                return {"label": label, "value_str": val, "pct": float(m.group(1)) if m else None}
    elif report_key == "codecs":
        supported = _find_row_value(sections, "Overall Summary", "Supported")
        probed = _find_row_value(sections, "Overall Summary", "Cells probed")
        if supported is not None and probed is not None:
            try:
                s, p = int(supported.replace(",", "")), int(probed.replace(",", ""))
                pct = round(100.0 * s / p, 1) if p else None
                return {"label": "Codec/bit-depth combos supported", "value_str": f"{s}/{p}", "pct": pct}
            except ValueError:
                pass
    return None


def build_functional_data():
    out = []
    for src in FUNCTIONAL_SOURCES:
        entry = {"lib": src["lib"], "label": src["label"]}
        if "intro" in src:
            entry["intro"] = src["intro"]
        if "skipped_reason" in src:
            entry["skipped_reason"] = src["skipped_reason"]
        reports = []
        for r in src["reports"]:
            parsed = parse_markdown_report(r["path"]) if os.path.exists(r["path"]) else None
            headline = compute_headline(r["key"], parsed["sections"]) if parsed else None
            reports.append({"key": r["key"], "title": r["title"], "path": r["path"],
                             "parsed": parsed, "headline": headline})
        entry["reports"] = reports
        out.append(entry)
    return out


def parse_lcov(path):
    """Return {filepath: {lines:{ln:hits}, fn_found, fn_hit, br_found, br_hit}}"""
    files = {}
    cur = None
    cur_path = None
    with open(path, "r", errors="replace") as fh:
        for raw in fh:
            line = raw.rstrip("\n")
            if line.startswith("SF:"):
                cur_path = line[3:]
                cur = {"lines": {}, "fn_found": 0, "fn_hit": 0, "br_found": 0, "br_hit": 0}
                files[cur_path] = cur
            elif line.startswith("DA:"):
                rest = line[3:].split(",")
                ln = int(rest[0])
                hits = int(rest[1])
                if cur is not None:
                    # a line can appear more than once (rare); take max hits
                    cur["lines"][ln] = max(cur["lines"].get(ln, 0), hits)
            elif line.startswith("FNF:"):
                if cur is not None:
                    cur["fn_found"] = int(line[4:])
            elif line.startswith("FNH:"):
                if cur is not None:
                    cur["fn_hit"] = int(line[4:])
            elif line.startswith("BRF:"):
                if cur is not None:
                    cur["br_found"] = int(line[4:])
            elif line.startswith("BRH:"):
                if cur is not None:
                    cur["br_hit"] = int(line[4:])
            elif line == "end_of_record":
                cur = None
                cur_path = None
    return files


def file_summary(rec):
    lines = rec["lines"]
    lf = len(lines)
    lh = sum(1 for v in lines.values() if v > 0)
    return {
        "lf": lf, "lh": lh,
        "ff": rec["fn_found"], "fh": rec["fn_hit"],
        "bf": rec["br_found"], "bh": rec["br_hit"],
    }


def pct(hit, found):
    if found == 0:
        return None
    return round(100.0 * hit / found, 2)


def merge_lcov_records(a, b):
    """Merge two {filepath: rec} dicts from parse_lcov into one.

    rocPyDecode's two lcov reports (compiled extension vs. pure-Python
    coverage.py) cover disjoint file sets, so a plain dict union was fine
    there. rocAL's CPU and HIP lcov reports do NOT: both compile almost all
    of the same rocAL/rocAL/source/*.cpp files, just as two different
    binaries/backends - a plain dict.update() would silently let whichever
    report is merged second completely clobber the other's line-hit data for
    every shared file, hiding real coverage one backend captured that the
    other didn't exercise. Union per-line hit counts instead (a line counts
    as covered if hit by *either* backend's test run), which is the correct,
    non-lossy way to combine coverage from two backends of the same source.
    fn_found/br_found normally match across backends compiling the same file
    (same function/branch count); for fn_hit/br_hit, lcov's compact TEXT
    export (no per-id FN:/FNDA: lines, just FNF/FNH/BRF/BRH summary counts)
    gives us no per-function/per-branch identity to union exactly, so take
    the higher of the two reports as the best-known result across backends.
    """
    merged = dict(a)
    for path, rec_b in b.items():
        rec_a = merged.get(path)
        if rec_a is None:
            merged[path] = rec_b
            continue
        lines = dict(rec_a["lines"])
        for ln, hits in rec_b["lines"].items():
            lines[ln] = max(lines.get(ln, 0), hits)
        merged[path] = {
            "lines": lines,
            "fn_found": max(rec_a["fn_found"], rec_b["fn_found"]),
            "fn_hit": max(rec_a["fn_hit"], rec_b["fn_hit"]),
            "br_found": max(rec_a["br_found"], rec_b["br_found"]),
            "br_hit": max(rec_a["br_hit"], rec_b["br_hit"]),
        }
    return merged


def aggregate_summary(file_records, root):
    """Sum file_summary() over a {abspath: rec} dict, filtered to the same
    root-prefix + coverage/work/ build-artifact exclusion build_tree() uses,
    so these numbers stay consistent with what the tree/overview shows."""
    tot = {"lf": 0, "lh": 0, "ff": 0, "fh": 0, "bf": 0, "bh": 0}
    for abspath, rec in file_records.items():
        if not abspath.startswith(root):
            continue
        if abspath[len(root):].startswith("coverage/work/"):
            continue
        s = file_summary(rec)
        for k in tot:
            tot[k] += s[k]
    return tot


# CPU vs GPU/HIP coverage split, shown as a compact, non-authoritative
# breakout on each library's Overview card per the dashboard's explicit UI
# requirement to make CPU vs GPU coverage visually distinguishable without
# a separate tab. Each library's split is computed differently because the
# four repos' CPU/GPU architectures genuinely differ:
#
#   - rocAL / MIVisionX: two SEPARATE full builds+test-runs (CMake
#     BACKEND=CPU vs BACKEND=HIP), each with its own lcov report.
#   - rocCV: ONE build with runtime eDeviceType CPU/GPU dispatch - there is
#     no separate backend build to point at, so the split below is a
#     structural heuristic by source directory (kernels/host/ vs
#     kernels/device/), not two independently-run test passes.
#   - rocPyDecode: hardware-decode-only (rocDecode/rocJpeg), no CPU/software
#     decode path exists anywhere in the codebase to split out.
#
# IMPORTANT CAVEAT (applies to every "gpu"/"hip" number below): Clang's
# source-based coverage mapping (-fprofile-instr-generate -fcoverage-mapping)
# explicitly excludes HIP/CUDA __global__/__device__ kernel bodies from
# coverage maps by design (confirmed against LLVM's own CodeGenPGO test
# suite - see clang/test/CodeGenCUDA/profile-coverage-mapping.cu). So the
# "HIP"/"GPU" numbers here measure real, genuine coverage of the HOST-side
# code reachable in that build/path (buffer setup, hipMemcpy orchestration,
# kernel-launch call sites, etc.) - NOT per-line coverage of what actually
# executes on-device inside a GPU kernel's body. That deeper measurement
# isn't something this LLVM/ROCm toolchain's standard source-based coverage
# produces for any of these four libraries.
BACKEND_SPLIT = {
    "rocal": {
        "type": "separate",
        "cpu_lcov": "~/libs-coverage/output/rocal/report/coverage-cpu.lcov",
        "gpu_lcov": "~/libs-coverage/output/rocal/report/coverage-hip.lcov",
        "cpu_label": "CPU backend build",
        "gpu_label": "HIP backend build",
        "note": (
            "Two separate full builds/test-runs (CMake BACKEND=CPU vs BACKEND=HIP). "
            "\"HIP backend build\" is real coverage of all host-side code reachable "
            "in that build, including GPU dispatch/orchestration (hipMalloc/hipMemcpy/"
            "kernel-launch call sites) - but Clang's coverage mapping excludes "
            "__global__ HIP kernel-body code by design, so this is not per-line "
            "coverage of what runs on-device inside a GPU kernel."
        ),
    },
    "rocal_jenkins": {
        "type": "separate",
        "cpu_lcov": "~/libs-coverage/output/rocal/report/coverage-cpu-jenkins.lcov",
        "gpu_lcov": "~/libs-coverage/output/rocal/report/coverage-hip-jenkins.lcov",
        "cpu_label": "CPU backend build",
        "gpu_label": "HIP backend build",
        "note": (
            "Same two separate full builds as rocAL's \"Current\" variant "
            "(CMake BACKEND=CPU vs BACKEND=HIP), but each test pass "
            "additionally includes the Jenkins-equivalent gap-closing "
            "suites (see the \"With Jenkins\" tab's tooltip for the exact "
            "list). \"HIP backend build\" is "
            "real coverage of all host-side code reachable in that build, "
            "including GPU dispatch/orchestration (hipMalloc/hipMemcpy/"
            "kernel-launch call sites) - but Clang's coverage mapping excludes "
            "__global__ HIP kernel-body code by design, so this is not per-line "
            "coverage of what runs on-device inside a GPU kernel."
        ),
    },
    "mivisionx": {
        "type": "separate",
        "cpu_lcov": "~/libs-coverage/output/mivisionx/report/coverage-cpu.lcov",
        "gpu_lcov": "~/libs-coverage/output/mivisionx/report/coverage-hip.lcov",
        "cpu_label": "CPU backend build",
        "gpu_label": "HIP backend build",
        "note": (
            "Two separate full builds/test-runs (CMake -DGPU_SUPPORT=OFF vs "
            "-DBACKEND=HIP), each conformance/API/GDF/vision suite run twice "
            "(AGO_DEFAULT_TARGET=CPU and GPU) against the HIP build. \"HIP backend "
            "build\" is real coverage of all host-side code reachable in that build - "
            "but Clang's coverage mapping excludes __global__ HIP kernel-body code by "
            "design, so this is not per-line coverage of what runs on-device."
        ),
    },
    "roccv": {
        "type": "dispatch-branch",
        "src_subdir": "src",
        "cpu_label": "CPU dispatch branches",
        "gpu_label": "GPU/HIP dispatch branches",
        "note": (
            "rocCV compiles CPU+HIP into one binary with runtime eDeviceType "
            "dispatch, so there's no separate backend build to point at. This "
            "scans each operator's src/op_*.cpp switch(device){case eDeviceType::"
            "GPU/CPU: ...} dispatch block (e.g. op_resize.cpp's "
            "dispatch_resize_interp) and tallies real line hits inside just that "
            "branch - e.g. op_resize.cpp's `Kernels::Device::resize<<<...>>>(...)` "
            "launch line shows 660 real hits, confirming the GPU path genuinely "
            "runs. This intentionally does NOT use the kernels/host/ vs "
            "kernels/device/ header split: kernels/device/*.hpp holds only the bare "
            "__global__ kernel body template, which Clang's coverage mapping "
            "excludes from coverage maps by design (always 0 records, regardless of "
            "whether the kernel ran) - so a path-based split there would wrongly "
            "read as \"no GPU coverage\" despite real, confirmed GPU-path execution "
            "living in these dispatch branches instead. Covers 16 of rocCV's "
            "operators that use this case-block dispatch shape; others using a "
            "function-pointer-table dispatch shape aren't counted here and are "
            "folded into the library's overall number either way."
        ),
    },
    "rocpydecode": {
        "type": "hip-touch-scan",
        "cpu_label": "CPU-only files (zero HIP calls)",
        "gpu_label": "Files with a HIP touchpoint",
        "note": (
            "No separate CPU/software decode implementation exists to split "
            "against - rocPyDecode only ever decodes via rocDecode/rocJpeg hardware "
            "(HIP-backend-only, confirmed). So instead, this classifies every "
            "already-covered source file by whether it contains any real HIP call "
            "(hipXxx(), __global__, or <<<...>>> launch syntax) at all. "
            "\"CPU-only\" = roc_pybuffer.cpp/roc_pydlpack.cpp (pybind11 buffer + "
            "DLPack bridging), roc_pyjpeg_codestream.cpp, roc_pydecode.cpp, and "
            "others with zero HIP calls. \"HIP touchpoint\" = files like "
            "roc_pyvideodecode.cpp/roc_pyjpeg_decoder.cpp that call into HIP "
            "anywhere. Caveat: this is FILE-level, not line-level - a file that's "
            "95% host orchestration plus one hipMemcpy still counts its whole self "
            "in the \"HIP touchpoint\" bucket, so that bucket's % is not literally "
            "\"GPU-dispatch-line coverage\", just \"coverage of files that touch "
            "HIP somewhere\". The pure-Python pyRocVideoDecode/pyRocJpegDecode layer "
            "(demuxer.py's pyav-based container demuxing, decoder.py orchestration) "
            "is genuinely CPU-only too but isn't in either lcov, so it isn't counted "
            "in this split at all."
        ),
    },
    "rocjpeg": {
        "type": "hip-touch-scan",
        "cpu_label": "CPU-only files (zero HIP calls)",
        "gpu_label": "Files with a HIP touchpoint",
        "note": (
            "No separate CPU/software decode implementation exists to split "
            "against - rocJPEG only ever decodes via VA-API hardware (HIP kernels "
            "handle color-space/post-process conversion). So instead, this "
            "classifies every already-covered source file by whether it contains "
            "any real HIP call (hipXxx(), __global__, or <<<...>>> launch syntax) "
            "at all. \"CPU-only\" = rocjpeg_parser.cpp (the JPEG bitstream/marker/"
            "Huffman-table parser), rocjpeg_api.cpp, rocjpeg_api_dispatch_"
            "interface.cpp, rocjpeg_api_trace.cpp, and rocjpeg_vaapi_loader.cpp (the "
            "dlopen-based libva loader) - all genuinely zero-HIP. \"HIP touchpoint\" "
            "= rocjpeg_decoder.cpp, rocjpeg_vaapi_decoder.cpp, rocjpeg_hip_kernels.cpp. "
            "Caveat: this is FILE-level, not line-level - rocjpeg_decoder.cpp and "
            "rocjpeg_vaapi_decoder.cpp are ~1,378 lines each with well under 20 lines "
            "actually touching HIP, yet their entire file lands in the \"HIP "
            "touchpoint\" bucket, so that bucket's % is not literally \"GPU-dispatch-"
            "line coverage\" - it's \"coverage of files that touch HIP somewhere\", "
            "most of which is still host-side orchestration. As elsewhere, Clang's "
            "coverage mapping excludes __global__ HIP kernel-body code by design, so "
            "the post-process kernels' own bodies aren't individually line-counted "
            "even though they do run."
        ),
    },
    "rocdecode": {
        "type": "path-prefix",
        "cpu_prefix": "src/rocdecode-host/",
        "cpu_label": "CPU (FFmpeg/avcodec) backend",
        "gpu_label": "GPU (VA-API/VCN) backend",
        "note": (
            "rocDecode genuinely builds two separate decode backends into ONE "
            "instrumented build/profraw merge (no second CMake configure needed, "
            "unlike rocAL's CPU-vs-HIP full rebuild split): src/rocdecode-host/ "
            "(librocdecode-host.so, FFmpeg/avcodec-based software decode) and "
            "everything else under src/ (librocdecode.so, the VA-API/VCN "
            "hardware decode path + its parser/bitstream-reader support code). "
            "This splits the one already-merged lcov by source path instead of "
            "scanning dispatch branches, since the two backends are separate "
            "libraries/files, not an in-function runtime switch. Caveat: "
            "upstream's own ctest suite only exercises the CPU backend via "
            "the \"video_decode-Host-Backend\" test (-backend 1), which is "
            "itself skipped whenever USING_THE_ROCK is true (this box's "
            "ROCM_PATH is a TheRock install) - so the CPU number here is "
            "expected to read near-zero even though the library builds and "
            "links cleanly; that's upstream's own test gating, not a gap in "
            "this split."
        ),
    },
    "rpp": {
        "type": "path-prefix",
        "cpu_prefix": "src/modules/tensor/cpu/",
        "cpu_label": "HOST (AVX2/SSE) backend",
        "gpu_label": "HIP backend",
        "note": (
            "RPP builds BOTH the HOST and HIP code paths into one librpp.so when "
            "BACKEND=HIP (CLAUDE.md: \"a HIP-built library...serves both paths from "
            "one binary\") - a single build, like rocCV, not a two-full-builds split "
            "like rocAL/MIVisionX. Unlike rocCV's in-function switch(device) dispatch, "
            "RPP's HOST and HIP kernels live in genuinely separate source directories "
            "(src/modules/tensor/cpu/ vs src/modules/tensor/hip/), so this is a plain "
            "path-prefix split (same type rocDecode's src/rocdecode-host split uses), "
            "not a dispatch-branch line-range scan. The 10 rppt_tensor_*.cpp dispatch "
            "files themselves (validate inputs, switch on backend, call the kernel) are "
            "shared by both paths and fall into the HIP/default bucket here, same "
            "approximation rocCV's own note accepts for its shared dispatch code. "
            "Caveat: the \"single-image fast path\" (8 ops - brightness, blend, flip, "
            "resize, crop, box_filter, median_filter, gaussian_filter) is dispatched "
            "only for single-image batches and is exercised only by the legacy QA "
            "suite's --single_image 1 mode (utilities/test_suite/, not run here), not "
            "by the GoogleTest suite this coverage run uses - so those 8 ops' "
            "*_single_image() kernels read near-zero in both backends even though the "
            "library builds them fine; that's a real gap in what this run covers, not "
            "a bug in this split. SEPARATE CAVEAT (affects every number on this card, "
            "not just the split): llvm-cov's own LCOV exporter under-counts total lines "
            "vs its text/JSON exporter for RPP's heavily macro'd AVX2/SSE SIMD kernel "
            "code (confirmed: identical profdata+object+ignore-regex, same result with "
            "or without --unify-instantiations - box_filter.cpp alone shows 4,704 lines "
            "via -format=text but only 2,664 DA: records via -format=lcov). This "
            "dashboard parses lcov everywhere, so RPP's numbers here read ~35% fewer "
            "total lines (and a few percentage points lower overall coverage) than "
            "coverage/report/coverage.md's own text-exporter-derived figure (80.17% at "
            "the time this was written, merged from the skip-list-on + "
            "RPP_TEST_NO_SKIP_LIST=1 ctest passes - see run_coverage.sh) - that .md "
            "file is the more precise number for RPP specifically; this is an "
            "upstream llvm-cov LCOV-exporter limitation, not a bug in run_coverage.sh "
            "or this dashboard's parsing."
        ),
    },
}


def scan_dispatch_branches(src_dir):
    """Scan rocCV's src/op_*.cpp operator files for `case eDeviceType::GPU:` /
    `case eDeviceType::CPU:` switch blocks (its single-build runtime-dispatch
    pattern - see op_resize.cpp's dispatch_resize_interp for the canonical
    shape) and return {abspath: {"GPU": [(start,end),...], "CPU": [...]}}
    1-indexed line ranges, so dispatch-branch hit/miss can be tallied
    directly from already-parsed lcov DA: records. Brace-depth-tracked from
    the `case` line itself to the matching close, which is simple/robust
    enough for this codebase's consistent `case eDeviceType::X: { ... break;
    }` shape without needing a real C++ parser."""
    import glob
    out = {}
    pattern = re.compile(r"case\s+eDeviceType::(GPU|CPU)\s*:")
    for path in sorted(glob.glob(os.path.join(src_dir, "*.cpp"))):
        with open(path, "r", errors="replace") as fh:
            lines = fh.readlines()
        ranges = {"GPU": [], "CPU": []}
        n = len(lines)
        i = 0
        while i < n:
            m = pattern.search(lines[i])
            if not m:
                i += 1
                continue
            kind = m.group(1)
            start = i + 1
            depth = 0
            opened = False
            j = i
            while j < n:
                for ch in lines[j]:
                    if ch == "{":
                        depth += 1
                        opened = True
                    elif ch == "}":
                        depth -= 1
                if opened and depth == 0:
                    break
                j += 1
            ranges[kind].append((start, j + 1))
            i = j + 1
        if ranges["GPU"] or ranges["CPU"]:
            out[os.path.abspath(path)] = ranges
    return out


HIP_TOUCH_RE = re.compile(r"\bhip[A-Z]\w*\s*\(|__global__|<<<[^>]*>>>")


def classify_hip_touch_files(merged_recs, root):
    """For each already-lcov-parsed file under root, read its actual source
    and classify the whole file as "touches HIP" (contains at least one
    hipXxx(...) call, a __global__ kernel definition, or a <<<...>>> launch)
    vs "CPU-only" (none of those). FILE-level granularity, not line-level -
    see the BACKEND_SPLIT note using this for the honest caveat about what
    that over/under-counts."""
    touches_hip = set()
    for abspath in merged_recs:
        if not abspath.startswith(root):
            continue
        try:
            with open(abspath, "r", errors="replace") as fh:
                content = fh.read()
        except OSError:
            continue
        if HIP_TOUCH_RE.search(content):
            touches_hip.add(abspath)
    return touches_hip


def compute_backend_split(root, merged_recs, split_key):
    """split_key indexes BACKEND_SPLIT directly - decoupled from any one
    SOURCES entry's own "key" so a single library (rocAL) can compute a
    different split per data variant (current vs with-Jenkins) while still
    sharing the same repo root."""
    cfg = BACKEND_SPLIT.get(split_key)
    if not cfg:
        return None
    if cfg["type"] == "gpu-only":
        return {"type": "gpu-only", "note": cfg["note"]}
    if cfg["type"] == "separate":
        cpu_path = os.path.expanduser(cfg["cpu_lcov"])
        gpu_path = os.path.expanduser(cfg["gpu_lcov"])
        if not (os.path.exists(cpu_path) and os.path.exists(gpu_path)):
            return None
        cpu_sum = aggregate_summary(parse_lcov(cpu_path), root)
        gpu_sum = aggregate_summary(parse_lcov(gpu_path), root)
    elif cfg["type"] == "dispatch-branch":
        branches = scan_dispatch_branches(os.path.join(root, cfg["src_subdir"]))
        cpu_sum = {"lf": 0, "lh": 0, "ff": 0, "fh": 0, "bf": 0, "bh": 0}
        gpu_sum = {"lf": 0, "lh": 0, "ff": 0, "fh": 0, "bf": 0, "bh": 0}
        # fn_found/br_found aren't attributable per-branch from lcov's
        # compact summary counters (no per-function/per-branch id) - lines
        # are the real signal shown for this type.
        for abspath, ranges in branches.items():
            rec = merged_recs.get(abspath)
            if rec is None:
                continue
            for kind, acc in (("CPU", cpu_sum), ("GPU", gpu_sum)):
                for start, end in ranges[kind]:
                    for ln in range(start, end + 1):
                        if ln in rec["lines"]:
                            acc["lf"] += 1
                            if rec["lines"][ln] > 0:
                                acc["lh"] += 1
    elif cfg["type"] == "hip-touch-scan":
        # No separate CPU decode backend exists to split against (see "note"),
        # so instead of path-prefix/dispatch-branch, classify every already-
        # lcov-covered file by whether its own source contains a real HIP
        # touchpoint - this is the only honest way to surface "yes there is
        # real non-GPU host code here" without a second build or a clean
        # dispatch-block shape to scan.
        touches_hip = classify_hip_touch_files(merged_recs, root)
        cpu_sum = {"lf": 0, "lh": 0, "ff": 0, "fh": 0, "bf": 0, "bh": 0}
        gpu_sum = {"lf": 0, "lh": 0, "ff": 0, "fh": 0, "bf": 0, "bh": 0}
        for abspath, rec in merged_recs.items():
            if not abspath.startswith(root):
                continue
            acc = gpu_sum if abspath in touches_hip else cpu_sum
            s = file_summary(rec)
            for k in acc:
                acc[k] += s[k]
    elif cfg["type"] == "path-prefix":
        # Two genuinely separate backends built into ONE merged lcov (e.g.
        # rocDecode's src/rocdecode-host/ CPU/FFmpeg backend vs everything
        # else under src/ for the GPU/VA-API backend) - classify each
        # already-parsed file record by whether its path (relative to root)
        # starts with cpu_prefix, tallying straight from file_summary()
        # instead of a line-range scan (dispatch-branch) or a second lcov
        # (separate), since here the split is just "which file is this".
        cpu_prefix = cfg["cpu_prefix"]
        cpu_sum = {"lf": 0, "lh": 0, "ff": 0, "fh": 0, "bf": 0, "bh": 0}
        gpu_sum = {"lf": 0, "lh": 0, "ff": 0, "fh": 0, "bf": 0, "bh": 0}
        for abspath, rec in merged_recs.items():
            if not abspath.startswith(root):
                continue
            rel = abspath[len(root):]
            acc = cpu_sum if rel.startswith(cpu_prefix) else gpu_sum
            s = file_summary(rec)
            for k in acc:
                acc[k] += s[k]
    else:
        return None
    return {
        "type": cfg["type"],
        "cpu_label": cfg["cpu_label"],
        "gpu_label": cfg["gpu_label"],
        "cpu": cpu_sum,
        "gpu": gpu_sum,
        "note": cfg["note"],
    }


def build_tree(file_records, root):
    """file_records: {abspath: rec}. Returns nested dict tree + rollups."""
    tree = {"type": "dir", "name": "", "children": {}, "summary": None, "path": ""}

    def ensure_dir(node, parts, acc_path):
        cur = node
        cur_path = acc_path
        for p in parts:
            cur_path = (cur_path + "/" + p) if cur_path else p
            if p not in cur["children"]:
                cur["children"][p] = {"type": "dir", "name": p, "children": {}, "summary": None, "path": cur_path}
            cur = cur["children"][p]
        return cur

    for abspath, rec in file_records.items():
        if not abspath.startswith(root):
            continue
        rel = abspath[len(root):]
        # Every repo's run_coverage.sh puts its CMake build directory at
        # coverage/work/<timestamp>/... *inside* the repo. CMake-generated
        # sources (protoc .pb.cc/.pb.h for rocAL's .proto schemas, etc.) land
        # there too, which otherwise slip past the root-prefix filter and show
        # up as a bogus "coverage/" folder in the tree. These are build
        # outputs, not committed source - exclude them, matching how Codecov
        # itself only tracks real repo source, not generated build artifacts.
        if rel.startswith("coverage/work/"):
            continue
        parts = rel.split("/")
        dirparts, fname = parts[:-1], parts[-1]
        parent = ensure_dir(tree, dirparts, "")
        s = file_summary(rec)
        rel_path = rel
        parent["children"][fname] = {
            "type": "file",
            "name": fname,
            "path": rel_path,
            "abspath": abspath,
            "summary": s,
        }

    def rollup(node):
        if node["type"] == "file":
            return node["summary"]
        tot = {"lf": 0, "lh": 0, "ff": 0, "fh": 0, "bf": 0, "bh": 0}
        for child in node["children"].values():
            cs = rollup(child)
            for k in tot:
                tot[k] += cs[k]
        node["summary"] = tot
        return tot

    rollup(tree)
    return tree


def collapse_single_child_dirs(node):
    """Collapse chains of directories that have exactly one child directory
    and no files, Codecov/VSCode-explorer style (e.g. src/core/detail ->
    shown as one row), for a tidier tree. Only collapses pure pass-through
    dirs (single child, which is itself a dir)."""
    if node["type"] != "dir":
        return node
    children = {k: collapse_single_child_dirs(v) for k, v in node["children"].items()}
    while len(children) == 1:
        only_key = next(iter(children))
        only = children[only_key]
        if only["type"] != "dir":
            break
        # merge name
        merged_name = node["name"] + "/" + only["name"] if node["name"] else only["name"]
        node = {"type": "dir", "name": merged_name, "children": only["children"],
                "summary": only["summary"], "path": only["path"]}
        children = node["children"]
    node["children"] = children
    return node


def tree_to_json(node):
    if node["type"] == "file":
        return {
            "type": "file",
            "name": node["name"],
            "path": node["path"],
            "summary": node["summary"],
        }
    kids = [tree_to_json(c) for c in node["children"].values()]
    kids.sort(key=lambda n: (n["type"] != "dir", n["name"].lower()))
    return {
        "type": "dir",
        "name": node["name"],
        "path": node["path"],
        "summary": node["summary"],
        "children": kids,
    }


def read_source_with_hits(abspath, lines_hits):
    try:
        size = os.path.getsize(abspath)
        if size > MAX_FILE_BYTES:
            return None
        with open(abspath, "r", errors="replace") as fh:
            text = fh.read()
    except OSError:
        return None
    out = []
    for i, line in enumerate(text.split("\n"), start=1):
        if i in lines_hits:
            h = lines_hits[i]
            state = "hit" if h > 0 else "miss"
        else:
            state = "none"
            h = None
        out.append({"t": line, "h": h, "s": state})
    # drop a possible trailing empty line from final newline
    if out and out[-1]["t"] == "" and out[-1]["s"] == "none":
        out.pop()
    return out


def _attach_sources(node, recs, root, counter):
    """Attach source text to file leaves (walks the tree once). counter is a
    one-element list used as a mutable int, since this now gets called once
    per data variant (e.g. rocAL's "current" and "jenkins" variants share
    one library entry but each need their own tree walk)."""
    if node["type"] == "file":
        counter[0] += 1
        abspath = root + node["path"]
        rec = recs.get(abspath)
        lines_hits = rec["lines"] if rec else {}
        node["source"] = read_source_with_hits(abspath, lines_hits)
    else:
        for c in node["children"]:
            _attach_sources(c, recs, root, counter)


def build_variant(lcov_paths, root, split_key, counter):
    """Build one tree+summary+backend_split for one set of lcov files under
    one repo root. Returns (overall, tree_json, backend_split)."""
    recs = {}
    for lp in lcov_paths:
        # Multiple lcov reports under the same repo root (e.g.
        # rocPyDecode's compiled-extension + pure-Python coverage.py
        # passes, or rocAL's CPU + HIP backend passes) get merged into one
        # tree instead of two separate library entries. See
        # merge_lcov_records() for why this has to be a real per-line
        # union rather than a plain dict update.
        recs = merge_lcov_records(recs, parse_lcov(lp))
    tree = build_tree(recs, root)
    tree = collapse_single_child_dirs(tree)
    tree_json = tree_to_json(tree)
    _attach_sources(tree_json, recs, root, counter)
    overall = tree_json["summary"]
    backend_split = compute_backend_split(root, recs, split_key)
    return overall, tree_json, backend_split


def main():
    libraries = []
    total_file_count = [0]
    for src in SOURCES:
        root = src["root"]
        variants_cfg = src.get("variants")
        if variants_cfg:
            # Multiple selectable data variants sharing one library entry -
            # e.g. rocAL's "Current" vs "With Jenkins" tab, picked inside
            # that library's own Code Coverage sub-tab rather than as a
            # separate top-level card. variants[0] ("current") doubles as
            # this entry's top-level overall/tree/backend_split, so the
            # Overview card (which only ever reads those top-level fields)
            # keeps showing the default variant unchanged.
            variant_entries = []
            for vcfg in variants_cfg:
                lcov_paths = vcfg["lcov"] if isinstance(vcfg["lcov"], list) else [vcfg["lcov"]]
                split_key = vcfg.get("backend_split_key", src["key"])
                overall, tree_json, backend_split = build_variant(lcov_paths, root, split_key, total_file_count)
                variant_entries.append({
                    "key": vcfg["key"],
                    "label": vcfg["label"],
                    "tooltip": vcfg.get("tooltip", ""),
                    "overall": overall,
                    "tree": tree_json,
                    "backend_split": backend_split,
                    "last_updated": _last_updated(lcov_paths),
                })
            default = variant_entries[0]
            libraries.append({
                "key": src["key"],
                "label": src["label"],
                "sublabel": src["sublabel"],
                "overall": default["overall"],
                "tree": default["tree"],
                "backend_split": default["backend_split"],
                "last_updated": default["last_updated"],
                "variants": variant_entries,
            })
            print(f"{src['key']}: {default['overall']}")
        else:
            lcov_paths = src["lcov"] if isinstance(src["lcov"], list) else [src["lcov"]]
            overall, tree_json, backend_split = build_variant(lcov_paths, root, src["key"], total_file_count)
            libraries.append({
                "key": src["key"],
                "label": src["label"],
                "sublabel": src["sublabel"],
                "overall": overall,
                "tree": tree_json,
                "backend_split": backend_split,
                "last_updated": _last_updated(lcov_paths),
            })
            print(f"{src['key']}: {overall}")

    print("total files embedded:", total_file_count[0])

    data_json = json.dumps(libraries, separators=(",", ":"))
    print("payload size: {:.1f} MB".format(len(data_json) / 1_000_000))

    functional_data = build_functional_data()
    functional_json = json.dumps(functional_data, separators=(",", ":"))
    print("functional coverage payload size: {:.1f} KB".format(len(functional_json) / 1_000))

    html = HTML_TEMPLATE.replace("__DATA_JSON__", data_json)
    html = html.replace("__FUNCTIONAL_JSON__", functional_json)
    out_path = os.path.expanduser("~/libs-coverage/coverage_dashboard.html")
    with open(out_path, "w") as fh:
        fh.write(html)
    print("wrote", out_path, "{:.1f} MB".format(os.path.getsize(out_path) / 1_000_000))


HTML_TEMPLATE = r"""<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>Coverage Dashboard &mdash; rocAL / rocCV / rocPyDecode</title>
<style>
__CSS__
</style>
</head>
<body>
<div id="app"></div>
<script>
const LIBS = __DATA_JSON__;
const FUNCTIONAL = __FUNCTIONAL_JSON__;
__JS__
</script>
</body>
</html>
"""

CSS = r"""
:root{
  --bg:#0d1117; --panel:#161b22; --panel2:#1c2129; --border:#2a313c;
  --text:#c9d1d9; --muted:#8b949e; --accent:#58a6ff; --heading:#ffffff;
  --green:#3fb950; --yellow:#d29922; --red:#f85149; --none:#30363d;
  --src-bg:#0a0d12; --ln-color:#4b5563;
  --hit-bg:#1f6f3a22; --hit-ln-bg:#1f6f3a33; --hit-text:#8fd19e;
  --miss-bg:#8f1f1f22; --miss-ln-bg:#8f1f1f33; --miss-text:#f3a0a0;
  --select-bg:#1f6feb33; --select-outline:#1f6feb55;
  --func-badge-bg:#3b2f0f; --func-accent:#d29922;
  --shadow:none; --shadow-hover:none;
  --code-chip-bg:#1c2129;
}
:root[data-theme="light"]{
  --bg:#f6f8fa; --panel:#ffffff; --panel2:#f1f3f5; --border:#d0d7de;
  --text:#1f2328; --muted:#59636e; --accent:#0969da; --heading:#1f2328;
  --green:#1a7f37; --yellow:#9a6700; --red:#cf222e; --none:#d8dee4;
  --src-bg:#ffffff; --ln-color:#8c959f;
  --hit-bg:#dafbe1; --hit-ln-bg:#aceebb; --hit-text:#116329;
  --miss-bg:#ffebe9; --miss-ln-bg:#ffcecb; --miss-text:#a40e26;
  --select-bg:#ddf4ff; --select-outline:#54aeff88;
  --func-badge-bg:#fff8c5; --func-accent:#9a6700;
  --shadow:0 1px 2px rgba(31,35,40,.06); --shadow-hover:0 4px 12px rgba(31,35,40,.1);
  --code-chip-bg:#eef0f2;
}
*{box-sizing:border-box}
html,body{margin:0;padding:0;background:var(--bg);color:var(--text);
  font-family:-apple-system,"Segoe UI",Roboto,Helvetica,Arial,sans-serif;font-size:14px}
body{transition:background-color .15s,color .15s}
#app{min-height:100vh;display:flex;flex-direction:column}
a{color:var(--accent);text-decoration:none;cursor:pointer}
a:hover{text-decoration:underline}

.topbar{display:flex;align-items:center;gap:18px;padding:12px 22px;
  background:var(--panel);border-bottom:1px solid var(--border);position:sticky;top:0;z-index:10}
.topbar .brand{font-weight:700;font-size:16px;color:var(--heading);display:flex;align-items:center;gap:8px}
.topbar .brand .dot{width:10px;height:10px;border-radius:50%;background:var(--green)}
.tabs{display:flex;gap:4px;margin-left:12px;align-items:center}
.tab{padding:8px 14px;border-radius:6px;color:var(--muted);font-weight:600;font-size:13px}
.tab.active{background:var(--panel2);color:var(--heading)}
.tab:hover{color:var(--heading)}
.spacer{flex:1}
.theme-btn{background:var(--panel2);border:1px solid var(--border);border-radius:16px;
  padding:7px 14px;color:var(--text);font-size:12.5px;font-weight:600;cursor:pointer;white-space:nowrap}
.theme-btn:hover{border-color:var(--accent)}
.searchbox{background:var(--panel2);border:1px solid var(--border);border-radius:6px;
  padding:6px 10px;color:var(--text);font-size:13px;width:220px}
.searchbox::placeholder{color:var(--muted)}

/* ---- Cross-library global file search, topbar ---- */
.global-search-wrap{position:relative}
.global-search-input{background:var(--panel2);color:var(--text);border:1px solid var(--border);
  border-radius:6px;padding:7px 10px;font-size:13px;font-family:inherit;width:220px}
.global-search-input::placeholder{color:var(--muted)}
.global-search-input:focus{outline:none;border-color:var(--accent)}
.global-search-dropdown{position:absolute;top:calc(100% + 8px);right:0;width:400px;max-height:60vh;
  overflow:auto;background:var(--panel);border:1px solid var(--border);border-radius:8px;
  box-shadow:0 10px 30px rgba(0,0,0,.4);z-index:50;padding:6px 0}
.gs-group-title{font-size:11px;font-weight:700;text-transform:uppercase;letter-spacing:.04em;
  color:var(--muted);padding:8px 14px 4px}
.gs-result-row{display:flex;justify-content:space-between;align-items:center;gap:10px;
  padding:6px 14px;cursor:pointer;font-size:12.5px}
.gs-result-row:hover{background:var(--panel2)}
.gs-result-path{overflow:hidden;text-overflow:ellipsis;white-space:nowrap;
  font-family:ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;font-size:11px;color:var(--text)}
.gs-empty{padding:14px;color:var(--muted);font-size:12px;text-align:center}

.content{padding:22px;max-width:1400px;margin:0 auto;width:100%}

/* ---- Overview cards ---- */
.cards{display:grid;grid-template-columns:repeat(auto-fit,minmax(320px,1fr));gap:18px;margin-top:8px}
.card{background:var(--panel);border:1px solid var(--border);border-radius:10px;padding:18px;
  transition:border-color .15s,box-shadow .15s,transform .15s;box-shadow:var(--shadow)}
.card:hover{box-shadow:var(--shadow-hover)}
.card-codeblock{cursor:pointer}
.card-codeblock:hover h3{color:var(--accent)}
.card h3{margin:0 0 14px 0;font-size:16px;color:var(--heading);transition:color .15s}
.ring-row{display:flex;align-items:center;gap:16px}
.ring{position:relative;width:76px;height:76px;flex:0 0 auto}
.ring svg{transform:rotate(-90deg)}
.ring .pctlabel{position:absolute;inset:0;display:flex;align-items:center;justify-content:center;
  font-weight:700;font-size:15px;color:var(--heading)}
.metrics-mini{display:grid;grid-template-columns:1fr 1fr;gap:6px 14px;flex:1}
.metrics-mini div{display:flex;justify-content:space-between;font-size:12px;color:var(--muted)}
.metrics-mini b{color:var(--text);font-weight:600}

.note{background:var(--panel2);border:1px solid var(--border);border-left:3px solid var(--yellow);
  border-radius:6px;padding:10px 14px;font-size:12.5px;color:var(--muted);margin:18px 0}
.note b{color:var(--text)}

/* ---- Repo view ---- */
.repo-layout{display:flex;gap:18px;align-items:flex-start}
.sidebar{width:320px;flex:0 0 auto;background:var(--panel);border:1px solid var(--border);
  border-radius:10px;padding:10px;max-height:calc(100vh - 190px);overflow:auto;position:sticky;top:126px}
.sidebar .sb-title{font-size:11px;text-transform:uppercase;letter-spacing:.05em;color:var(--muted);
  padding:4px 8px 8px}
.tree-node{user-select:none}
.tree-row{display:flex;align-items:center;gap:6px;padding:5px 8px;border-radius:6px;cursor:pointer;
  font-size:12.5px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.tree-row:hover{background:var(--panel2)}
.tree-row.selected{background:var(--select-bg);outline:1px solid var(--select-outline)}
.tree-row .chev{width:12px;color:var(--muted);flex:0 0 auto;font-size:10px}
.tree-row .icon{flex:0 0 auto;opacity:.8}
.tree-row .name{overflow:hidden;text-overflow:ellipsis;flex:1}
.tree-row .pct{flex:0 0 auto;font-size:11px;font-weight:700;width:40px;text-align:right}
.tree-children{margin-left:14px;border-left:1px dashed var(--border);padding-left:4px}
.tree-children.collapsed{display:none}

.main{flex:1;min-width:0;background:var(--panel);border:1px solid var(--border);border-radius:10px;
  padding:18px;box-shadow:var(--shadow)}
.breadcrumb{font-size:13px;color:var(--muted);margin-bottom:12px}
.breadcrumb a{color:var(--accent)}
.breadcrumb .sep{margin:0 6px;color:var(--border)}

/* ---- One-line description of a library's build/test setup (e.g. "single
   build - GPU-only..."). Shown once you've clicked into the library's own
   tab (above the Code Coverage / Functional Coverage sub-tabs, so it
   applies to both), not on the Overview card. ---- */
.lib-sublabel{color:var(--muted);font-size:13px;margin-bottom:14px}
.lib-updated{color:var(--muted);font-size:11px;margin-top:-8px;margin-bottom:14px}
.card-updated{color:var(--muted);font-size:10.5px;margin-top:6px}

/* ---- "Lowest-coverage files" quick-jump list on the Overview card ---- */
.worst-files{margin-top:14px;padding-top:14px;border-top:1px dashed var(--border)}
.worst-file-row{display:flex;justify-content:space-between;align-items:center;gap:10px;
  font-size:12px;color:var(--muted);margin-bottom:5px;cursor:pointer}
.worst-file-row:hover .wf-name{color:var(--accent)}
.wf-name{overflow:hidden;text-overflow:ellipsis;white-space:nowrap;
  font-family:ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;font-size:11.5px}
.wf-pct{font-weight:700;white-space:nowrap;margin-left:8px}

/* ---- Per-library sub-tabs: Code Coverage vs Functional Coverage ---- */
.subtabs{display:flex;gap:4px;margin-bottom:18px;border-bottom:1px solid var(--border)}
.subtab{padding:10px 16px;font-size:13px;font-weight:600;color:var(--muted);cursor:pointer;
  border-bottom:2px solid transparent;margin-bottom:-1px;transition:color .15s,border-color .15s}
.subtab:hover{color:var(--text)}
.subtab.active{color:var(--accent);border-bottom-color:var(--accent)}
.subtab.func.active{color:var(--func-accent);border-bottom-color:var(--func-accent)}

/* ---- Data-variant tabs nested inside one library's Code Coverage
   sub-tab (e.g. rocAL's "Current" vs "With Jenkins") - deliberately a
   smaller, pill-shaped row so it reads as "a toggle within this tab",
   not another top-level tab. ---- */
.varianttabs{display:flex;gap:8px;margin-bottom:16px}
.varianttab{padding:5px 14px;font-size:12px;font-weight:600;color:var(--muted);cursor:pointer;
  border:1px solid var(--border);border-radius:999px;background:var(--panel2);transition:color .15s,border-color .15s,background .15s}
.varianttab:hover{color:var(--text)}
.varianttab.active{color:#fff;background:var(--accent);border-color:var(--accent)}

.summary-bar{display:flex;gap:26px;flex-wrap:wrap;padding:14px 16px;background:var(--panel2);
  border:1px solid var(--border);border-radius:8px;margin-bottom:16px}
.summary-item{min-width:110px}
.summary-item .label{font-size:11px;color:var(--muted);text-transform:uppercase;letter-spacing:.04em}
.summary-item .value{font-size:20px;font-weight:700;margin-top:2px}
.summary-item .frac{font-size:11px;color:var(--muted)}

table.filetable{width:100%;border-collapse:collapse;font-size:13px}
table.filetable th{text-align:left;padding:8px 10px;color:var(--muted);font-weight:600;
  border-bottom:1px solid var(--border);cursor:pointer;font-size:11.5px;text-transform:uppercase;letter-spacing:.03em}
table.filetable th:hover{color:var(--heading)}
table.filetable td{padding:8px 10px;border-bottom:1px solid var(--border)}
table.filetable tr.rowlink{cursor:pointer}
table.filetable tr.rowlink:hover{background:var(--panel2)}
.name-cell{display:flex;align-items:center;gap:8px}
.bar-cell{display:flex;align-items:center;gap:8px;min-width:140px}
.bar-track{flex:1;height:6px;border-radius:3px;background:var(--none);overflow:hidden}
.bar-fill{height:100%}
.badge{font-size:11px;font-weight:700;width:48px;text-align:right}

.pill-green{color:var(--green)} .pill-yellow{color:var(--yellow)} .pill-red{color:var(--red)} .pill-none{color:var(--muted)}
.bg-green{background:var(--green)} .bg-yellow{background:var(--yellow)} .bg-red{background:var(--red)} .bg-none{background:var(--none)}

/* ---- Source viewer ---- */
.src-summary{display:flex;gap:10px;align-items:center;margin-bottom:10px;flex-wrap:wrap}
.src-legend{display:flex;gap:14px;font-size:11.5px;color:var(--muted);margin-left:auto}
.src-legend span{display:inline-flex;align-items:center;gap:5px}
.legend-swatch{width:10px;height:10px;border-radius:2px;display:inline-block}
pre.src{margin:0;background:var(--src-bg);border:1px solid var(--border);border-radius:8px;overflow:auto;
  max-height:72vh;font-family:ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;font-size:12.5px;line-height:1.55}
.srcline{display:flex}
.srcline .ln{flex:0 0 52px;text-align:right;padding-right:12px;color:var(--ln-color);user-select:none;
  border-right:1px solid var(--border)}
.srcline .code{flex:1;white-space:pre;padding-left:12px;padding-right:12px}
.srcline.hit{background:var(--hit-bg)}
.srcline.hit .ln{background:var(--hit-ln-bg);color:var(--hit-text)}
.srcline.miss{background:var(--miss-bg)}
.srcline.miss .ln{background:var(--miss-ln-bg);color:var(--miss-text)}
.hitcount{float:right;color:var(--muted);font-size:10.5px;padding-left:10px}

.empty-state{color:var(--muted);text-align:center;padding:60px 20px;font-size:13px}
.footer-note{color:var(--muted);font-size:11.5px;text-align:center;margin-top:24px;padding-bottom:30px}

/* ---- Functional coverage: mini summary on Overview cards ---- */
.func-mini{margin-top:14px;padding-top:14px;border-top:1px dashed var(--border);cursor:pointer}
.func-mini:hover .func-mini-title{color:var(--func-accent)}
.func-mini-title{font-size:11px;font-weight:700;text-transform:uppercase;letter-spacing:.05em;
  color:var(--muted);margin-bottom:8px;transition:color .15s}
.func-headline-row{display:flex;justify-content:space-between;align-items:baseline;gap:10px;
  font-size:12px;color:var(--muted);margin-bottom:5px}
.func-headline-label{overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.func-headline-val{font-weight:700;white-space:nowrap}
.func-headline-frac{font-weight:400;color:var(--muted);margin-left:6px;font-size:11px}
.func-mini-skip{font-size:12px;color:var(--muted)}
.func-mini-skip b{color:var(--red)}

/* ---- CPU vs GPU/HIP backend split: compact mini summary on Overview cards ---- */
.backend-split{margin-top:14px;padding-top:14px;border-top:1px dashed var(--border);cursor:help}
.backend-split .func-mini-title{display:flex;align-items:center;gap:5px}
.backend-split .info-dot{font-size:11px;opacity:.55;font-weight:400;text-transform:none;letter-spacing:0}
.backend-split-frac{font-weight:400;color:var(--muted);margin-left:6px;font-size:11px}

/* ---- Same CPU/GPU split, as a compact single-line bar shown inside the
   library's own Code Coverage sub-tab (not just the Overview card) - stays
   visible no matter which file/folder is currently selected. ---- */
.backend-split-bar{display:flex;align-items:center;gap:20px;flex-wrap:wrap;padding:10px 16px;
  background:var(--panel2);border:1px solid var(--border);border-radius:8px;margin-bottom:16px;
  font-size:12px;cursor:help}
.backend-split-bar .bsb-title{font-weight:700;color:var(--muted);text-transform:uppercase;
  font-size:11px;letter-spacing:.04em;display:flex;align-items:center;gap:5px;white-space:nowrap}
.backend-split-bar .bsb-item{display:flex;align-items:center;gap:6px;white-space:nowrap}
.backend-split-bar .bsb-label{color:var(--muted)}
.backend-split-bar .bsb-val{font-weight:700}
.backend-split-bar .bsb-frac{font-weight:400;color:var(--muted);font-size:11px}

/* ---- Functional coverage: full per-library sub-tab page ---- */
.func-page .note{margin-top:0}
.func-report{margin-top:18px}
.func-report:first-of-type{margin-top:0}
.func-report h4{margin:0 0 6px 0;font-size:14px;color:var(--heading)}
.func-intro{font-size:12.5px;color:var(--muted);margin-bottom:10px;line-height:1.5}
.func-section-title{font-size:11.5px;text-transform:uppercase;letter-spacing:.04em;color:var(--muted);
  margin:14px 0 6px}
.func-note{font-size:12px;color:var(--muted);font-style:italic;margin-top:8px;line-height:1.5}
table.functional-table td code, .func-intro code, .func-note code{
  background:var(--code-chip-bg);border:1px solid var(--border);border-radius:4px;padding:1px 5px;font-size:11.5px}
.func-skip{background:var(--panel2);border:1px solid var(--border);border-left:3px solid var(--red);
  border-radius:6px;padding:10px 14px;font-size:12.5px;color:var(--muted)}
"""

JS = r"""
function colorClass(p){
  if(p===null) return "none";
  if(p>=80) return "green";
  if(p>=50) return "yellow";
  return "red";
}
function fmtPct(hit,found){
  if(found===0) return null;
  return Math.round((hit/found)*10000)/100;
}
function pctLabel(p){ return p===null? "&ndash;" : p.toFixed(1)+"%"; }

function escapeHtml(s){
  return s.replace(/&/g,"&amp;").replace(/</g,"&lt;").replace(/>/g,"&gt;");
}

/* ---- Data provenance: "last updated" is the newest mtime across the
   lcov file(s) actually feeding this library/variant - the simplest honest
   signal for "is this stale". Absent on older captured snapshots (e.g. the
   navi machine's pre-existing yoda-*.html) - render nothing rather than
   guessing or erroring. */
function lastUpdatedHtml(ts, cls){
  if(!ts) return "";
  return `<div class="${cls}">Last updated: ${escapeHtml(ts)}</div>`;
}

const state = { tab: "overview", subTab: {}, variant: {}, pySub: {}, selectedPath: {}, expanded: {}, search: {}, sort: {}, funcSearch: {}, globalSearch: "", globalSearchOpen: false };

/* ---- Theme (light/dark) ---- */
function getStoredTheme(){
  try { return localStorage.getItem("cov-dash-theme"); } catch(e){ return null; }
}
function setStoredTheme(t){
  try { localStorage.setItem("cov-dash-theme", t); } catch(e){}
}
let theme = getStoredTheme() || "dark";
document.documentElement.setAttribute("data-theme", theme);
function toggleTheme(){
  theme = theme === "dark" ? "light" : "dark";
  document.documentElement.setAttribute("data-theme", theme);
  setStoredTheme(theme);
  render();
}
function cssVar(name){
  return getComputedStyle(document.documentElement).getPropertyValue(name).trim();
}

function ring(p, size){
  const cls = colorClass(p);
  const r = (size/2)-5, c = 2*Math.PI*r;
  const frac = p===null ? 0 : p/100;
  const col = cssVar("--"+cls);
  const track = cssVar("--none");
  return `<div class="ring" style="width:${size}px;height:${size}px">
    <svg width="${size}" height="${size}">
      <circle cx="${size/2}" cy="${size/2}" r="${r}" fill="none" stroke="${track}" stroke-width="6"/>
      <circle cx="${size/2}" cy="${size/2}" r="${r}" fill="none" stroke="${col}" stroke-width="6"
        stroke-dasharray="${c}" stroke-dashoffset="${c*(1-frac)}" stroke-linecap="round"/>
    </svg>
    <div class="pctlabel">${pctLabel(p)}</div>
  </div>`;
}

function countFiles(node){
  if(node.type==="file") return 1;
  let n=0; for(const c of node.children) n+=countFiles(c); return n;
}

/* ---- "Lowest-coverage files" quick-jump list on the Overview card - a
   way to spot hotspots without first clicking in and manually sorting the
   file table. Only considers files with at least one instrumented line
   (summary.lf>0); files with no instrumented lines at all (e.g. headers
   with nothing to run) aren't "worst", they're just not relevant here. ---- */
function collectAllFiles(node, out){
  if(node.type==="file"){
    out.push(node);
  } else {
    for(const c of node.children) collectAllFiles(c, out);
  }
  return out;
}
function collectInstrumentedFiles(node, out){
  for(const f of collectAllFiles(node, [])) if(f.summary.lf > 0) out.push(f);
  return out;
}
function worstFiles(tree, n){
  const files = collectInstrumentedFiles(tree, []);
  files.sort((a,b)=>fmtPct(a.summary.lh,a.summary.lf) - fmtPct(b.summary.lh,b.summary.lf));
  return files.slice(0, n);
}
function jumpToFile(key, path){
  state.tab = key;
  state.subTab[key] = "code";
  state.selectedPath[key] = path;
  render();
  window.scrollTo(0,0);
}
function worstFilesHtml(lib){
  const worst = worstFiles(lib.tree, 3);
  if(!worst.length) return "";
  const rows = worst.map(f=>{
    const lp = fmtPct(f.summary.lh, f.summary.lf);
    return `<div class="worst-file-row" onclick="event.stopPropagation(); jumpToFile('${lib.key}','${f.path.replace(/'/g,"\\'")}')">
      <span class="wf-name" title="${escapeHtml(f.path)}">${escapeHtml(f.name)}</span>
      <span class="wf-pct pill-${colorClass(lp)}">${pctLabel(lp)}</span>
    </div>`;
  }).join("");
  return `<div class="worst-files">
    <div class="func-mini-title">&#128269; Lowest-Coverage Files</div>
    ${rows}
  </div>`;
}

/* ---- Cross-library global file search (topbar) - scoped to file path/
   name matching, not full-text source search. Each library's own search
   box only ever filters within that one library's already-open tree; this
   one lets you jump straight to a file in ANY library without visiting
   its tab first. ---- */
function globalSearchGroups(query, maxPerLib){
  const q = query.toLowerCase();
  const groups = [];
  for(const lib of LIBS){
    const matches = collectAllFiles(lib.tree, []).filter(f=>f.path.toLowerCase().includes(q));
    if(matches.length) groups.push({lib, matches: matches.slice(0, maxPerLib), total: matches.length});
  }
  return groups;
}
function onGlobalSearch(val){
  state.globalSearch = val;
  state.globalSearchOpen = !!val;
  render();
}
function closeGlobalSearch(){
  state.globalSearchOpen = false;
  render();
}
function globalSearchKeydown(ev){
  if(ev.key === "Escape") closeGlobalSearch();
}
function selectGlobalResult(libKey, path){
  state.globalSearch = "";
  state.globalSearchOpen = false;
  jumpToFile(libKey, path);
}
function renderGlobalSearchDropdown(){
  if(!state.globalSearchOpen || !state.globalSearch) return "";
  const groups = globalSearchGroups(state.globalSearch, 6);
  if(!groups.length){
    return `<div class="global-search-dropdown"><div class="gs-empty">No files match &ldquo;${escapeHtml(state.globalSearch)}&rdquo;.</div></div>`;
  }
  const body = groups.map(g=>{
    const rows = g.matches.map(f=>{
      const lp = fmtPct(f.summary.lh, f.summary.lf);
      return `<div class="gs-result-row" onclick="selectGlobalResult('${g.lib.key}','${f.path.replace(/'/g,"\\'")}')">
        <span class="gs-result-path" title="${escapeHtml(f.path)}">${escapeHtml(f.path)}</span>
        <span class="pill-${colorClass(lp)}">${pctLabel(lp)}</span>
      </div>`;
    }).join("");
    const more = g.total > g.matches.length ? `<div class="gs-empty" style="padding:4px 14px;text-align:left">+${g.total-g.matches.length} more in ${escapeHtml(g.lib.label)}</div>` : "";
    return `<div class="gs-group-title">${escapeHtml(g.lib.label)}</div>${rows}${more}`;
  }).join("");
  return `<div class="global-search-dropdown">${body}</div>`;
}

function findLib(key){ return LIBS.find(l=>l.key===key); }
function findFunctional(key){ return FUNCTIONAL.find(f=>f.lib===key); }

/* ---- Functional coverage: shared rendering helpers (used both in the
   Overview mini-summary and each library's own "Functional Coverage"
   sub-tab) - a different pillar from code coverage: did a test's result
   actually match the correct answer, not just "did this line execute". ---- */
function mdInline(s){
  let t = escapeHtml(s);
  t = t.replace(/\[([^\]]+)\]\([^)]*\)/g, "$1");           // [text](link) -> text (not navigable here)
  t = t.replace(/`([^`]+)`/g, "<code>$1</code>");
  t = t.replace(/\*\*([^*]+)\*\*/g, "<b>$1</b>");
  return t;
}

function functionalCellClass(header, val){
  const m = val.match(/\(?\*{0,2}([\d.]+)%\*{0,2}\)?/);
  if(m && /%/.test(val)){
    return "pill-"+colorClass(parseFloat(m[1]));
  }
  if(val==="YES") return "pill-green";
  if(val==="no") return "pill-none";
  if(/^ERROR/.test(val)) return "pill-red";
  return "";
}

function rowMatchesSearch(row, search){
  if(!search) return true;
  const s = search.toLowerCase();
  return row.some(v=>String(v).toLowerCase().includes(s));
}

function functionalTable(headers, rows, search){
  const filtered = search ? rows.filter(r=>rowMatchesSearch(r, search)) : rows;
  if(search && filtered.length===0) return "";
  const thead = "<tr>"+headers.map(h=>`<th>${mdInline(h)}</th>`).join("")+"</tr>";
  const tbody = filtered.map(r=>"<tr>"+r.map((v,i)=>
    `<td class="${functionalCellClass(headers[i],v)}">${mdInline(v)}</td>`
  ).join("")+"</tr>").join("");
  return `<table class="filetable functional-table"><thead>${thead}</thead><tbody>${tbody}</tbody></table>`;
}

function renderFunctionalReport(report, search){
  if(!report.parsed){
    return `<div class="func-report"><h4>${escapeHtml(report.title)}</h4>
      <div class="empty-state">Report not found on disk: <code>${escapeHtml(report.path)}</code>.
      Run coverage/run_coverage.sh for this repo first.</div></div>`;
  }
  const p = report.parsed;
  let html = `<div class="func-report"><h4>${escapeHtml(p.title)}</h4>`;
  if(p.intro) html += `<div class="func-intro">${mdInline(p.intro)}</div>`;
  let anySection = false;
  for(const sec of p.sections){
    const tableHtml = functionalTable(sec.headers, sec.rows, search);
    if(search && !tableHtml) continue;   // nothing in this section matched - hide its title too
    anySection = true;
    html += `<div class="func-section-title">${escapeHtml(sec.name)}</div>`;
    html += tableHtml;
  }
  if(search && !anySection){
    html += `<div class="empty-state">No rows in this report match &ldquo;${escapeHtml(search)}&rdquo;.</div>`;
  }
  for(const note of p.notes){
    html += `<div class="func-note">${mdInline(note)}</div>`;
  }
  html += `</div>`;
  return html;
}

function onFuncSearch(key, val){ state.funcSearch[key]=val; render(); }

/* Full functional-coverage page for one library's "Functional Coverage" sub-tab. */
function renderLibFunctional(lib){
  const entry = findFunctional(lib.key);
  const intro = (entry && entry.intro) || `measures whether ${escapeHtml(lib.label)}'s
    GPU results actually <i>matched</i> the correct CPU-golden-model reference when a test ran - not
    whether the test code merely executed. A test can report PASS while still revealing a nonzero
    CPU/GPU difference absorbed by tolerance; the tables below surface that instead of hiding it
    behind a checkmark.`;
  let html = `<div class="func-page">
    <div class="note" style="border-left-color:var(--func-accent)"><b>Functional coverage</b> is a
    different pillar from the Code Coverage tab above: it ${intro}</div>`;
  if(!entry){
    html += `<div class="empty-state">No functional-coverage data configured for this library.</div>`;
  } else if(entry.skipped_reason){
    html += `<div class="func-skip" style="margin-top:14px"><b>Skipped.</b> ${escapeHtml(entry.skipped_reason)}</div>`;
  } else if(!entry.reports.length){
    html += `<div class="empty-state">No functional-coverage reports configured.</div>`;
  } else {
    const search = state.funcSearch[lib.key] || "";
    html += `<input class="searchbox" id="funcsearch-${lib.key}" style="width:100%;margin:14px 0 4px" placeholder="Filter rows across all tables below..."
      value="${escapeHtml(search)}" oninput="onFuncSearch('${lib.key}', this.value)">`;
    for(const report of entry.reports) html += renderFunctionalReport(report, search);
  }
  html += `</div>`;
  return html;
}

/* Compact headline row shown on the Overview card for one functional report. */
function functionalHeadlineRow(report){
  if(!report.headline) return `<div class="func-headline-row"><span class="func-headline-label">${escapeHtml(report.title)}</span></div>`;
  const h = report.headline;
  const cls = h.pct===null ? "none" : colorClass(h.pct);
  const frac = h.value_str.replace(/\(\*\*[\d.]+%\*\*\)/,"").trim();
  return `<div class="func-headline-row">
    <span class="func-headline-label">${escapeHtml(h.label)}</span>
    <span class="func-headline-val pill-${cls}">${h.pct!==null ? h.pct.toFixed(1)+"%" : ""}<span class="func-headline-frac">${escapeHtml(frac)}</span></span>
  </div>`;
}

/* ---- CPU vs GPU/HIP backend split (compact Overview-card summary) ----
   Not a separate tab per the UI request - a small dashed-divider block
   stacked under the main ring, same visual language as the Functional
   Coverage mini block below it. Hover (title attr) surfaces the full
   methodology caveat for that library (how the split was computed, and
   the "Clang excludes HIP device-kernel bodies from coverage maps by
   design" caveat that applies to every GPU/HIP number on this dashboard). */
function backendSplitRow(label, hit, found){
  if(found===0){
    return `<div class="func-headline-row">
      <span class="func-headline-label">${escapeHtml(label)}</span>
      <span class="func-headline-val pill-none">no data</span>
    </div>`;
  }
  const p = fmtPct(hit, found);
  const cls = colorClass(p);
  return `<div class="func-headline-row">
    <span class="func-headline-label">${escapeHtml(label)}</span>
    <span class="func-headline-val pill-${cls}">${pctLabel(p)}<span class="backend-split-frac">${hit}/${found}</span></span>
  </div>`;
}

function backendSplitBlock(lib){
  const bs = lib.backend_split;
  if(!bs) return "";
  if(bs.type === "gpu-only"){
    return `<div class="backend-split" title="${escapeHtml(bs.note)}">
      <div class="func-mini-title">&#9881; CPU / GPU Split <span class="info-dot">&#9432;</span></div>
      <div class="func-mini-skip">Hardware-decode only &mdash; no alternate CPU/software decode path to split against (hover for what CPU code does run)</div>
    </div>`;
  }
  return `<div class="backend-split" title="${escapeHtml(bs.note)}">
    <div class="func-mini-title">&#9881; CPU / GPU Split <span class="info-dot">&#9432;</span></div>
    ${backendSplitRow(bs.cpu_label, bs.cpu.lh, bs.cpu.lf)}
    ${backendSplitRow(bs.gpu_label, bs.gpu.lh, bs.gpu.lf)}
  </div>`;
}

/* ---- Same data as backendSplitBlock() above, but as a compact single-line
   bar for renderRepo()'s Code Coverage sub-tab - so this context doesn't
   disappear the moment you click into a library and start browsing files. */
function bsbItem(label, hit, found){
  if(found===0){
    return `<div class="bsb-item"><span class="bsb-label">${escapeHtml(label)}:</span>
      <span class="bsb-val pill-none">no data</span></div>`;
  }
  const p = fmtPct(hit, found);
  return `<div class="bsb-item"><span class="bsb-label">${escapeHtml(label)}:</span>
    <span class="bsb-val pill-${colorClass(p)}">${pctLabel(p)}</span>
    <span class="bsb-frac">${hit.toLocaleString()}/${found.toLocaleString()}</span></div>`;
}
function backendSplitBar(bs){
  if(!bs) return "";
  if(bs.type === "gpu-only"){
    return `<div class="backend-split-bar" title="${escapeHtml(bs.note)}">
      <div class="bsb-title">&#9881; CPU / GPU Split <span class="info-dot">&#9432;</span></div>
      <div class="bsb-item">Hardware-decode only &mdash; no alternate CPU/software decode path to split against (hover for what CPU code does run)</div>
    </div>`;
  }
  return `<div class="backend-split-bar" title="${escapeHtml(bs.note)}">
    <div class="bsb-title">&#9881; CPU / GPU Split <span class="info-dot">&#9432;</span></div>
    ${bsbItem(bs.cpu_label, bs.cpu.lh, bs.cpu.lf)}
    ${bsbItem(bs.gpu_label, bs.gpu.lh, bs.gpu.lf)}
  </div>`;
}

function overviewFunctionalBlock(libKey){
  const entry = findFunctional(libKey);
  if(!entry) return "";
  let body;
  if(entry.skipped_reason){
    body = `<div class="func-mini-skip"><b>Skipped</b> &mdash; known reference-check integrity issue, see tab for why</div>`;
  } else if(!entry.reports.length){
    body = `<div class="func-mini-skip">No functional-coverage data yet</div>`;
  } else {
    body = entry.reports.map(functionalHeadlineRow).join("");
  }
  return `<div class="func-mini" onclick="openLibFunctional('${libKey}')">
    <div class="func-mini-title">&#9889; Functional Coverage</div>
    ${body}
  </div>`;
}

/* ---- Data variants (e.g. rocAL's "Current" vs "With Jenkins") - a tab
   nested INSIDE one library's own Code Coverage sub-tab, not a separate
   top-level library card. Only libraries with >1 entry in lib.variants show
   this row at all; everyone else's lib.tree/overall is used as-is. ---- */
function activeVariant(lib){
  if(!lib.variants || lib.variants.length<=1) return null;
  const selKey = state.variant[lib.key] || lib.variants[0].key;
  return lib.variants.find(v=>v.key===selKey) || lib.variants[0];
}
function setVariant(key, vkey){
  state.variant[key]=vkey;
  state.selectedPath[key]="";   // avoid landing on a path that only exists in the other variant's tree
  render();
}

function openLibCode(key){ state.tab=key; state.subTab[key]="code"; render(); window.scrollTo(0,0); }
function openLibFunctional(key){ state.tab=key; state.subTab[key]="functional"; render(); window.scrollTo(0,0); }

function overviewCard(lib){
  const o = lib.overall;
  const lp = fmtPct(o.lh,o.lf), fp = fmtPct(o.fh,o.ff), bp = fmtPct(o.bh,o.bf);
  return `<div class="card">
    <div class="card-codeblock" onclick="openLibCode('${lib.key}')">
      <h3>${lib.label}</h3>
      <div class="ring-row">
        ${ring(lp,76)}
        <div class="metrics-mini">
          <div>Lines <b>${pctLabel(lp)}</b></div>
          <div>Functions <b>${pctLabel(fp)}</b></div>
          <div>Branches <b>${pctLabel(bp)}</b></div>
          <div>Files <b>${countFiles(lib.tree)}</b></div>
        </div>
      </div>
      ${lastUpdatedHtml(lib.last_updated, "card-updated")}
    </div>
    ${worstFilesHtml(lib)}
    ${backendSplitBlock(lib)}
    ${overviewFunctionalBlock(lib.key)}
  </div>`;
}

function renderOverview(){
  let cards = LIBS.map(overviewCard).join("");
  return `
  <div class="cards">${cards}</div>`;
}

function findNode(root, path){
  if(path==="") return root;
  // Walk by matching each child's *full* stored path as a prefix of the
  // target, not by reconstructing single path-segment prefixes - dirs that
  // collapse_single_child_dirs() merged (e.g. "amd_openvx/openvx" as one
  // node, skipping the intermediate "amd_openvx" level) never have a node
  // whose path is just "amd_openvx", so segment-by-segment matching always
  // failed to find anything under a collapsed chain (every file lookup
  // under such a subtree silently returned null).
  let cur = root;
  while(cur.path !== path){
    const next = cur.children && cur.children.find(c => path===c.path || path.startsWith(c.path+"/"));
    if(!next) return null;
    cur = next;
  }
  return cur;
}

function breadcrumb(lib, node){
  const parts = node.path ? node.path.split("/") : [];
  let acc = "";
  let html = `<a onclick="selectPath('${lib.key}','')">${lib.label}</a>`;
  for(const p of parts){
    acc = acc ? acc+"/"+p : p;
    html += `<span class="sep">/</span><a onclick="selectPath('${lib.key}','${acc.replace(/'/g,"\\'")}')">${escapeHtml(p)}</a>`;
  }
  return `<div class="breadcrumb">${html}</div>`;
}

function summaryBar(summary){
  const lp=fmtPct(summary.lh,summary.lf), fp=fmtPct(summary.fh,summary.ff), bp=fmtPct(summary.bh,summary.bf);
  function item(label, p, hit, found){
    return `<div class="summary-item">
      <div class="label">${label}</div>
      <div class="value pill-${colorClass(p)}">${pctLabel(p)}</div>
      <div class="frac">${hit} / ${found}</div>
    </div>`;
  }
  return `<div class="summary-bar">
    ${item("Lines",lp,summary.lh,summary.lf)}
    ${item("Functions",fp,summary.fh,summary.ff)}
    ${item("Branches",bp,summary.bh,summary.bf)}
  </div>`;
}

function barCell(p, hit, found){
  const cls = colorClass(p);
  const w = p===null?0:p;
  return `<div class="bar-cell">
    <div class="bar-track"><div class="bar-fill bg-${cls}" style="width:${w}%"></div></div>
    <div class="badge pill-${cls}">${pctLabel(p)}</div>
  </div>`;
}

function childRowsHtml(lib, node){
  let kids = node.children.slice();
  const sortKey = state.sort[lib.key] || {col:"name", dir:1};
  // "lines"/"fn"/"br" each sort by their own hit/found pair - this used to
  // fall through to the Lines comparator for every non-"name" column, so
  // clicking the Functions or Branches header silently re-sorted by Lines.
  const pctFor = {
    name: null,
    lines: (n)=>fmtPct(n.summary.lh, n.summary.lf),
    fn: (n)=>fmtPct(n.summary.fh, n.summary.ff),
    br: (n)=>fmtPct(n.summary.bh, n.summary.bf),
  };
  kids.sort((a,b)=>{
    if(sortKey.col==="name"){
      if(a.type!==b.type) return a.type==="dir" ? -1 : 1;
      return a.name.localeCompare(b.name) * sortKey.dir;
    }
    const getter = pctFor[sortKey.col] || pctFor.lines;
    const pa = getter(a) ?? -1;
    const pb = getter(b) ?? -1;
    return (pa-pb) * sortKey.dir;
  });
  return kids.map(k=>{
    const lp = fmtPct(k.summary.lh,k.summary.lf);
    const icon = k.type==="dir" ? "\u{1F4C1}" : "\u{1F4C4}";
    const nextPath = k.path;
    return `<tr class="rowlink" onclick="selectPath('${lib.key}','${nextPath.replace(/'/g,"\\'")}')">
      <td><div class="name-cell"><span>${icon}</span><span>${escapeHtml(k.name)}</span></div></td>
      <td>${barCell(lp, k.summary.lh, k.summary.lf)}</td>
      <td class="pill-${colorClass(fmtPct(k.summary.fh,k.summary.ff))}">${pctLabel(fmtPct(k.summary.fh,k.summary.ff))}</td>
      <td class="pill-${colorClass(fmtPct(k.summary.bh,k.summary.bf))}">${pctLabel(fmtPct(k.summary.bh,k.summary.bf))}</td>
    </tr>`;
  }).join("");
}

function sortHeader(lib, col, label){
  return `<th onclick="setSort('${lib.key}','${col}')">${label}</th>`;
}

function renderFolderTable(lib, node){
  return `<table class="filetable">
    <thead><tr>
      ${sortHeader(lib,"name","Name")}
      ${sortHeader(lib,"lines","Lines")}
      ${sortHeader(lib,"fn","Functions")}
      ${sortHeader(lib,"br","Branches")}
    </tr></thead>
    <tbody>${childRowsHtml(lib,node)}</tbody>
  </table>`;
}

function renderSource(lib, node){
  const s = node.summary;
  if(!node.source){
    return summaryBar(s) + `<div class="empty-state">Source not embedded for this file
      (binary, too large, or unavailable at generation time) &mdash; metrics above are still real.</div>`;
  }
  let lines = node.source.map((row,i)=>{
    const cls = row.s==="none" ? "" : row.s;
    const hc = (row.h!==null && row.h!==undefined) ? `<span class="hitcount">${row.h}&times;</span>` : "";
    return `<div class="srcline ${cls}"><div class="ln">${i+1}</div><div class="code">${escapeHtml(row.t)}${hc}</div></div>`;
  }).join("");
  return summaryBar(s) +
    `<div class="src-summary"><div class="src-legend">
      <span><i class="legend-swatch" style="background:var(--hit-text)"></i>covered</span>
      <span><i class="legend-swatch" style="background:var(--miss-text)"></i>uncovered</span>
      <span><i class="legend-swatch" style="background:var(--none)"></i>not instrumented</span>
    </div></div>
    <pre class="src">${lines}</pre>`;
}

function renderRepo(lib){
  const funcEntry = findFunctional(lib.key);
  const sub = state.subTab[lib.key] || "code";
  // Moved here from the Overview card (which only showed the library name)
  // so it's visible once you've actually clicked into the library, on
  // either sub-tab, instead of cluttering the landing page.
  const subLabelHtml = lib.sublabel ? `<div class="lib-sublabel">${escapeHtml(lib.sublabel)}</div>` : "";
  const variant = activeVariant(lib);
  // rocAL's "Current" vs "With Jenkins" variants were regenerated at
  // different times - show whichever variant is actually selected's own
  // timestamp, not always the library's default/top-level one.
  const updatedHtml = lastUpdatedHtml(variant ? variant.last_updated : lib.last_updated, "lib-updated");
  let subtabsHtml = `<div class="subtabs">
    <div class="subtab ${sub==="code"?"active":""}" onclick="goSubTab('${lib.key}','code')">\u{1F4CA} Code Coverage</div>`;
  if(funcEntry){
    subtabsHtml += `<div class="subtab func ${sub==="functional"?"active":""}" onclick="goSubTab('${lib.key}','functional')">&#9889; Functional Coverage</div>`;
  }
  subtabsHtml += `</div>`;

  if(sub==="functional" && funcEntry){
    return subLabelHtml + updatedHtml + subtabsHtml + renderLibFunctional(lib);
  }

  let variantTabsHtml = "";
  if(lib.variants && lib.variants.length>1){
    variantTabsHtml = `<div class="varianttabs">` + lib.variants.map(v=>
      `<div class="varianttab ${variant.key===v.key?"active":""}"${v.tooltip?` title="${escapeHtml(v.tooltip)}"`:""} onclick="setVariant('${lib.key}','${v.key}')">${escapeHtml(v.label)}</div>`
    ).join("") + `</div>`;
  }

  const tree = variant ? variant.tree : lib.tree;
  const selPath = state.selectedPath[lib.key] || "";
  const node = findNode(tree, selPath) || tree;
  const search = state.search[lib.key] || "";
  // Use the currently-selected variant's own split (rocAL's "Current" vs
  // "With Jenkins" have different underlying lcov runs, hence different
  // splits) rather than always the library's default/top-level one.
  const activeSplit = variant ? variant.backend_split : lib.backend_split;

  return subLabelHtml + updatedHtml + subtabsHtml + variantTabsHtml + backendSplitBar(activeSplit) + `<div class="repo-layout">
    <div class="sidebar">
      <div class="sb-title">${lib.label} &mdash; files</div>
      <input class="searchbox" id="treesearch-${lib.key}" style="width:100%;margin-bottom:8px" placeholder="Filter files..."
        value="${escapeHtml(search)}" oninput="onSearch('${lib.key}', this.value)">
      <div id="tree-${lib.key}">${renderTree(lib, tree, "", search)}</div>
    </div>
    <div class="main">
      ${breadcrumb(lib, node)}
      ${node.type==="dir" ? summaryBar(node.summary) : ""}
      ${node.type==="dir" ? renderFolderTable(lib, node) : renderSource(lib, node)}
    </div>
  </div>`;
}

function goSubTab(key, sub){ state.subTab[key]=sub; render(); }

function matchesSearch(node, search){
  if(!search) return true;
  const s = search.toLowerCase();
  if(node.type==="file") return node.name.toLowerCase().includes(s);
  return node.children.some(c=>matchesSearch(c, search));
}

function renderTree(lib, node, depth, search){
  if(node.type==="file"){
    if(!matchesSearch(node, search)) return "";
    const lp = fmtPct(node.summary.lh, node.summary.lf);
    const selected = (state.selectedPath[lib.key]||"")===node.path ? "selected" : "";
    return `<div class="tree-row ${selected}" onclick="selectPath('${lib.key}','${node.path.replace(/'/g,"\\'")}')">
      <span class="chev"></span><span class="icon">\u{1F4C4}</span>
      <span class="name">${escapeHtml(node.name)}</span>
      <span class="pct pill-${colorClass(lp)}">${pctLabel(lp)}</span>
    </div>`;
  }
  const kids = node.children.filter(c=>matchesSearch(c, search));
  if(node.path!=="" && kids.length===0) return "";
  const expandKey = lib.key+":"+node.path;
  const isRoot = node.path==="";
  const autoExpand = !!search;
  const expanded = isRoot || autoExpand || state.expanded[expandKey];
  const lp = fmtPct(node.summary.lh, node.summary.lf);
  const kidsSorted = kids.slice().sort((a,b)=>{
    if(a.type!==b.type) return a.type==="dir"?-1:1;
    return a.name.localeCompare(b.name);
  });
  const kidsHtml = kidsSorted.map(c=>renderTree(lib,c, depth, search)).join("");
  const selected = (state.selectedPath[lib.key]||"")===node.path ? "selected" : "";
  const rowHtml = isRoot ? "" : `<div class="tree-row ${selected}" onclick="toggleAndSelect('${lib.key}','${node.path.replace(/'/g,"\\'")}','${expandKey.replace(/'/g,"\\'")}')">
      <span class="chev">${expanded?"\u25BE":"\u25B8"}</span><span class="icon">\u{1F4C1}</span>
      <span class="name">${escapeHtml(node.name)}</span>
      <span class="pct pill-${colorClass(lp)}">${pctLabel(lp)}</span>
    </div>`;
  return `<div class="tree-node">${rowHtml}<div class="tree-children ${expanded?"":"collapsed"}">${kidsHtml}</div></div>`;
}

function toggleAndSelect(key, path, expandKey){
  state.expanded[expandKey] = !state.expanded[expandKey];
  selectPath(key, path);
}
function onSearch(key, val){ state.search[key]=val; render(); }
function setSort(key, col){
  const cur = state.sort[key] || {col:"name", dir:1};
  state.sort[key] = cur.col===col ? {col, dir:-cur.dir} : {col, dir:1};
  render();
}
function selectPath(key, path){ state.selectedPath[key]=path; render(); }
function goTab(key){ state.tab = key; render(); window.scrollTo(0,0); }

/* ---- Deep-linking: the core "where am I" state (tab/subTab/variant/
   selectedPath) round-trips through window.location.hash, so a link can be
   shared/bookmarked and reproduce which file someone was looking at.
   Deliberately scoped to just these four fields, not search/sort/expanded-
   tree-state - keeps the hash short and readable, and those other fields
   are session-local conveniences rather than "where am I" state anyway. */
function encodeStateToHash(){
  const parts = { tab: state.tab };
  if(state.tab !== "overview"){
    const sub = state.subTab[state.tab];
    const vkey = state.variant[state.tab];
    const path = state.selectedPath[state.tab];
    if(sub) parts.sub = sub;
    if(vkey) parts.variant = vkey;
    if(path) parts.path = path;
  }
  const qs = Object.entries(parts).map(([k,v])=>`${k}=${encodeURIComponent(v)}`).join("&");
  const newHash = "#" + qs;
  if(window.location.hash !== newHash){
    history.replaceState(null, "", newHash);
  }
}
function applyHashToState(){
  const raw = window.location.hash.replace(/^#/, "");
  if(!raw) return;
  const params = new URLSearchParams(raw);
  const tab = params.get("tab");
  if(!tab || (tab!=="overview" && !findLib(tab))) return;   // unknown tab - ignore, stay on default
  state.tab = tab;
  if(tab === "overview") return;
  const sub = params.get("sub");
  const vkey = params.get("variant");
  const path = params.get("path");
  if(sub) state.subTab[tab] = sub;
  if(vkey) state.variant[tab] = vkey;
  if(path) state.selectedPath[tab] = path;
}
window.addEventListener("hashchange", ()=>{ applyHashToState(); render(); });

function render(){
  const app = document.getElementById("app");
  // render() fully replaces app.innerHTML on every keystroke in any search
  // box (onSearch/onFuncSearch/onGlobalSearch all call it). That destroys
  // and recreates the <input> DOM node each time, which would otherwise
  // drop keyboard focus and cursor position after a single character -
  // save/restore both around the rebuild so typing feels normal.
  const active = document.activeElement;
  const focusInfo = (active && active.tagName==="INPUT" && active.id)
    ? {id: active.id, start: active.selectionStart, end: active.selectionEnd} : null;
  let tabsHtml = `<div class="tab ${state.tab==="overview"?"active":""}" onclick="goTab('overview')">Overview</div>`;
  for(const lib of LIBS){
    tabsHtml += `<div class="tab ${state.tab===lib.key?"active":""}" onclick="goTab('${lib.key}')">${lib.label}</div>`;
  }
  let body;
  if(state.tab==="overview"){
    body = renderOverview();
  } else {
    const lib = findLib(state.tab);
    body = renderRepo(lib);
  }
  app.innerHTML = `
    <div class="topbar">
      <div class="brand"><span class="dot"></span> Coverage Dashboard</div>
      <div class="tabs">${tabsHtml}</div>
      <div class="spacer"></div>
      <div class="global-search-wrap">
        <input class="global-search-input" id="global-search-input" placeholder="Search files across all libraries..."
          value="${escapeHtml(state.globalSearch)}" oninput="onGlobalSearch(this.value)"
          onkeydown="globalSearchKeydown(event)">
        ${renderGlobalSearchDropdown()}
      </div>
      <div class="theme-btn" onclick="toggleTheme()">${theme==="dark" ? "\u2600\uFE0F Light" : "\u{1F319} Dark"}</div>
    </div>
    <div class="content">
      ${body}
      <div class="footer-note">Generated locally from llvm-cov / coverage.py LCOV output. Not uploaded anywhere.</div>
    </div>`;
  if(focusInfo){
    const el = document.getElementById(focusInfo.id);
    if(el){
      el.focus();
      try{ el.setSelectionRange(focusInfo.start, focusInfo.end); }catch(e){}
    }
  }
  encodeStateToHash();
}

applyHashToState();
render();
"""


if __name__ == "__main__":
    HTML_TEMPLATE = HTML_TEMPLATE.replace("__CSS__", CSS).replace("__JS__", JS)
    main()
