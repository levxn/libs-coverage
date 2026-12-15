#!/usr/bin/env bash
#
# Local-only code-coverage runner for rocPyDecode. Not committed, not pushed.
#
# This repo's tests are plain argparse CLI scripts invoked directly by CMake's
# add_test (rocpyvideo_add_test / rocpyjpeg_add_test wrap them with the right
# -i/--media-dir args), not pytest. So "code coverage" here is two passes over
# the SAME scripts, not pytest-cov:
#   Pass 1 (ctest): the authoritative pass/fail signal, exactly as CMake wires
#     it. LLVM_PROFILE_FILE is set so the instrumented rocpydecode*.so /
#     rocpyjpegdecode*.so dump .profraw even though the parent process is
#     python3.
#   Pass 2 (coverage.py): re-runs the same scripts directly (idempotent,
#     read-only decode operations) wrapped in `coverage run --parallel-mode`
#     to get Python-side line coverage of pyRocVideoDecode / pyRocJpegDecode,
#     which llvm-cov cannot see at all (it only instruments the compiled .so).
#
# IMPORTANT, found while wiring this up: two real regression tests in this
# tree are NOT registered by CMake at all -
#   videoDecode/tests/decoder_rgb_dlpack_test.py
#   jpegDecode/tests/jpeg_tensor_test.py
# - see coverage/coverage-gaps.md item 2. Both are run explicitly in pass 2
#   below, labeled, so this script's coverage numbers reflect them even
#   though `ctest` alone would not exercise them.
#
# Usage:
#   ./coverage/run_coverage.sh
#
# Required env:
#   ROCM_PATH - ROCm install with amdclang++, llvm-profdata, llvm-cov, and the
#               rocdecode/rocjpeg test media under share/rocdecode/video and
#               share/rocjpeg/images (defaults to /home/lms/rocm/therock-10.3)
#
# Needs `coverage` (coverage.py) on PATH for pass 2:
#   pip3 install --user coverage
#
# This script does not install anything with sudo and does not push/commit
# anything. It only builds, runs tests, and writes report files under
# coverage/report/ and coverage/work/.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIBS_COVERAGE_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
SRC_ROOT="${SRC_ROOT:-${LIBS_COVERAGE_ROOT}/libs/rocPyDecode}"
OUT_ROOT="${OUT_ROOT:-${LIBS_COVERAGE_ROOT}/output/rocpydecode}"
if [[ ! -d "${SRC_ROOT}" ]]; then
  echo "FATAL: SRC_ROOT (${SRC_ROOT}) not found - run 'git submodule update --init libs/rocPyDecode' first." >&2
  exit 1
fi
cd "${SRC_ROOT}"

# No GPU_TARGETS dependency here (this is a Python-binding layer over
# already-built rocdecode/rocjpeg - no CMake GPU_TARGETS option of its own).
source "${SCRIPT_DIR}/../common/detect-rocm-path.sh"

LLVM_BIN="${ROCM_PATH}/lib/llvm/bin"
LLVM_PROFDATA="${LLVM_BIN}/llvm-profdata"
LLVM_COV="${LLVM_BIN}/llvm-cov"

if [ ! -x "${LLVM_PROFDATA}" ] || [ ! -x "${LLVM_COV}" ]; then
  echo "ERROR: llvm-profdata / llvm-cov not found under ${LLVM_BIN}" >&2
  exit 1
fi

if ! python3 -c "import coverage" >/dev/null 2>&1; then
  echo "ERROR: Python 'coverage' package not installed." >&2
  echo "       Run: pip3 install --user coverage" >&2
  exit 1
fi

# Found the hard way on a real run: pyav_regression_test.py imports numpy
# unconditionally and self-skips with a plain print() (exit 0) if it's
# missing - run_covered()'s "|| echo (non-zero exit...)" never catches that,
# so the whole test silently contributes zero coverage. jpeg_input_test.py
# degrades more subtly: it has a real numpy-optional code path, so it still
# "passes" but quietly skips every numpy-array-input branch. Fail loudly
# instead of shipping a quietly-undercounted report.
if ! python3 -c "import numpy" >/dev/null 2>&1; then
  echo "ERROR: Python 'numpy' package not installed - pyav_regression_test.py" >&2
  echo "       would silently skip entirely (self-skip, exit 0) and" >&2
  echo "       jpeg_input_test.py would silently skip its numpy-array-input" >&2
  echo "       branches, undercounting coverage without failing the run." >&2
  echo "       Run: pip3 install --user numpy" >&2
  exit 1
fi

# pyRocVideoDecode lazily imports PyAV (require_av()) rather than at module
# top-level, so a missing `av` package wouldn't fail loudly at import time
# either - every video test would fail/skip deep inside its own try/except
# instead. Check it up front too, for the same reason as numpy above.
if ! python3 -c "import av" >/dev/null 2>&1; then
  echo "ERROR: Python 'av' (PyAV) package not installed - every video test" >&2
  echo "       (decoder_api_test, pyav_regression_test, decoder_rgb_dlpack_test)" >&2
  echo "       would fail or self-skip deep inside pyRocVideoDecode's lazy" >&2
  echo "       require_av() check, undercounting coverage without failing" >&2
  echo "       the run loudly up front." >&2
  echo "       Run: pip3 install --user 'av>=18.1'" >&2
  exit 1
fi

VIDEO_MEDIA="${ROCM_PATH}/share/rocdecode/video/AMD_driving_virtual_20-H264.mp4"
JPEG_MEDIA_DIR="${ROCM_PATH}/share/rocjpeg/images"

TS="$(date +%Y%m%d_%H%M%S)"
WORK="${OUT_ROOT}/work/${TS}"
REPORT_DIR="${OUT_ROOT}/report"
BUILD_DIR="${WORK}/build"
PROFRAW_DIR="${WORK}/profraw"
PYCOV_DIR="${WORK}/pycov"
FUNCTIONAL_DIR="${WORK}/functional_coverage"
mkdir -p "${WORK}" "${REPORT_DIR}" "${BUILD_DIR}" "${PROFRAW_DIR}" "${PYCOV_DIR}" "${FUNCTIONAL_DIR}"

# Functional-coverage side channel (CPU(PyAV)-vs-GPU(rocDecode) per-frame
# hash match tally - see pyav_regression_test.py's _record_functional_coverage).
# Purely additive; does not affect pyav_regression_test.py's own pass/fail.
export ROCPYDECODE_FUNCTIONAL_COVERAGE_FILE="${FUNCTIONAL_DIR}/pyav.jsonl"

echo "== rocPyDecode coverage run ${TS} =="
echo "   ROCM_PATH=${ROCM_PATH}"
echo "   work dir: ${WORK}"

echo
echo "---------------------------------------------------------------"
echo "Configure + build (BUILD_TESTING=ON, ENABLE_CODE_COVERAGE=ON)"
echo "---------------------------------------------------------------"
cmake -S "${SRC_ROOT}" -B "${BUILD_DIR}" \
  -DROCM_PATH="${ROCM_PATH}" \
  -DCMAKE_BUILD_TYPE=Debug \
  -DENABLE_CODE_COVERAGE=ON \
  -DBUILD_TESTING=ON \
  2>&1 | tee "${WORK}/configure.log"

cmake --build "${BUILD_DIR}" -j"$(nproc)" 2>&1 | tee "${WORK}/build.log"

ROCPYDECODE_SO="$(find "${BUILD_DIR}" -iname 'rocpydecode*.so' 2>/dev/null | head -1 || true)"
ROCPYJPEGDECODE_SO="$(find "${BUILD_DIR}" -iname 'rocpyjpegdecode*.so' 2>/dev/null | head -1 || true)"

# PYTHONPATH: compiled extension dirs (from the build tree) + the pure-python
# wrapper packages straight from source (pyRocVideoDecode, pyRocJpegDecode are
# not compiled, so there is nothing to build/install for them).
PYPATH="${SRC_ROOT}/videoDecode:${SRC_ROOT}/jpegDecode"
[ -n "${ROCPYDECODE_SO}" ] && PYPATH="$(dirname "${ROCPYDECODE_SO}"):${PYPATH}"
[ -n "${ROCPYJPEGDECODE_SO}" ] && PYPATH="$(dirname "${ROCPYJPEGDECODE_SO}"):${PYPATH}"
export PYTHONPATH="${PYPATH}:${PYTHONPATH:-}"

# The compiled extensions dlopen libamdhip64/librocdecode/librocjpeg at
# import time - found missing on a real run (ImportError: libamdhip64.so.7
# cannot open shared object file) because this was never set. Without it,
# every jpeg test fails at import and reports ~0% coverage.
export LD_LIBRARY_PATH="${ROCM_PATH}/lib:${LD_LIBRARY_PATH:-}"

# The compiled extensions dlopen libamdhip64/librocdecode/librocjpeg at
# import time - found missing on a real run (ImportError: libamdhip64.so.7
# cannot open shared object file) because this was never set. Without it,
# every jpeg test fails at import and reports ~0% coverage.
export LD_LIBRARY_PATH="${ROCM_PATH}/lib:${LD_LIBRARY_PATH:-}"

echo
echo "---------------------------------------------------------------"
echo "Pass 1: ctest (the tests CMake actually registers)"
echo "---------------------------------------------------------------"
export LLVM_PROFILE_FILE="${PROFRAW_DIR}/ctest_%p.profraw"
( cd "${BUILD_DIR}" && ctest --output-on-failure 2>&1 | tee "${WORK}/ctest.log" ) || true

echo
echo "---------------------------------------------------------------"
echo "Pass 2: coverage.py re-run for Python-side line coverage"
echo "(same scripts ctest already ran, plus the two CMake does not register)"
echo "---------------------------------------------------------------"
cd "${PYCOV_DIR}"

run_covered() {
  # $1 = tag for this .coverage file, remaining args = command
  local tag="$1"; shift
  export COVERAGE_FILE="${PYCOV_DIR}/.coverage.${tag}"
  export LLVM_PROFILE_FILE="${PROFRAW_DIR}/py_${tag}_%p.profraw"
  echo "-- ${tag}: $*"
  python3 -m coverage run --branch \
    --source="pyRocVideoDecode,pyRocJpegDecode" \
    "$@" > "${WORK}/py_${tag}.log" 2>&1 || echo "   (non-zero exit - see ${WORK}/py_${tag}.log)"
}

if [ -f "${VIDEO_MEDIA}" ]; then
  run_covered types_test "${SRC_ROOT}/videoDecode/tests/types_test.py"
  run_covered decoder_api_test "${SRC_ROOT}/videoDecode/tests/decoder_api_test.py" -i "${VIDEO_MEDIA}"
  run_covered pyav_regression_test "${SRC_ROOT}/videoDecode/tests/pyav_regression_test.py" -i "${VIDEO_MEDIA}"
  # Not registered by CMake at all - see coverage/coverage-gaps.md item 2.
  run_covered decoder_rgb_dlpack_test_NOT_IN_CTEST "${SRC_ROOT}/videoDecode/tests/decoder_rgb_dlpack_test.py" -i "${VIDEO_MEDIA}"
else
  echo "NOTE: ${VIDEO_MEDIA} not found - skipping video Python-coverage pass."
fi

if [ -d "${JPEG_MEDIA_DIR}" ] && compgen -G "${JPEG_MEDIA_DIR}/*.jpg" > /dev/null; then
  run_covered jpeg_regression_test "${SRC_ROOT}/jpegDecode/tests/jpeg_regression_test.py" --media-dir "${JPEG_MEDIA_DIR}"
  run_covered jpeg_input_test "${SRC_ROOT}/jpegDecode/tests/jpeg_input_test.py" --media-dir "${JPEG_MEDIA_DIR}"
  # Not registered by CMake at all - see coverage/coverage-gaps.md item 2.
  # Needs PyTorch; skip quietly if unavailable rather than failing the whole run.
  if python3 -c "import torch" >/dev/null 2>&1; then
    run_covered jpeg_tensor_test_NOT_IN_CTEST "${SRC_ROOT}/jpegDecode/tests/jpeg_tensor_test.py" --media-dir "${JPEG_MEDIA_DIR}"
  else
    echo "NOTE: PyTorch not installed - skipping jpeg_tensor_test.py (it requires torch)."
  fi
else
  echo "NOTE: ${JPEG_MEDIA_DIR}/*.jpg not found - skipping jpeg Python-coverage pass."
fi

echo
echo "Combine coverage.py results"
# run_covered() exports COVERAGE_FILE per-tag (.coverage.<tag>) so each run's
# data doesn't clobber the others. That export leaks into this shell though -
# found on a real run: `coverage combine` with COVERAGE_FILE still set to the
# last tag only globs for "<that tag>.*" and reports "No data to combine"
# even though every other tagged file is sitting right there. Unset it so
# combine uses its default ".coverage" target and globs for ".coverage.*",
# which matches every tag.
unset COVERAGE_FILE
( cd "${PYCOV_DIR}" && python3 -m coverage combine && python3 -m coverage json -o "${WORK}/python_coverage.json" \
  && python3 -m coverage report | tee "${WORK}/python_coverage_report.txt" ) || \
  echo "WARNING: no .coverage files produced - Python-side coverage report skipped." >&2

echo
echo "---------------------------------------------------------------"
echo "Merge profraw (C++ / compiled extension side)"
echo "---------------------------------------------------------------"
cd "${SRC_ROOT}"
find "${PROFRAW_DIR}" -name '*.profraw' -type f > "${WORK}/profraw_list.txt"
N="$(wc -l < "${WORK}/profraw_list.txt")"
echo "  ${N} profraw files found"
if [ "${N}" -eq 0 ]; then
  echo "ERROR: no profraw files produced - nothing ran, or the build wasn't instrumented." >&2
  exit 1
fi
"${LLVM_PROFDATA}" merge -sparse --failure-mode=all \
  -f "${WORK}/profraw_list.txt" \
  -o "${WORK}/coverage.profdata"

echo
echo "llvm-cov report/export (compiled extensions)"
COV_OBJECTS=()
[ -n "${ROCPYDECODE_SO}" ] && COV_OBJECTS+=("${ROCPYDECODE_SO}")
[ -n "${ROCPYJPEGDECODE_SO}" ] && COV_OBJECTS+=(-object "${ROCPYJPEGDECODE_SO}")
if [ "${#COV_OBJECTS[@]}" -eq 0 ]; then
  echo "ERROR: neither rocpydecode*.so nor rocpyjpegdecode*.so found under ${BUILD_DIR}" >&2
  exit 1
fi

"${LLVM_COV}" report "${COV_OBJECTS[@]}" \
  -instr-profile="${WORK}/coverage.profdata" \
  -ignore-filename-regex='(tests/|third_party/)' \
  | tee "${WORK}/coverage_report.txt"

"${LLVM_COV}" export "${COV_OBJECTS[@]}" \
  -instr-profile="${WORK}/coverage.profdata" \
  -format=text -ignore-filename-regex='(tests/|third_party/)' \
  > "${WORK}/coverage-cpp.json"

"${LLVM_COV}" export "${COV_OBJECTS[@]}" \
  -instr-profile="${WORK}/coverage.profdata" \
  -format=lcov -ignore-filename-regex='(tests/|third_party/)' \
  > "${WORK}/coverage-cpp.lcov"

echo
echo "Writing summaries -> ${REPORT_DIR}/"
python3 "${SCRIPT_DIR}/generate_report.py" \
  --json "${WORK}/coverage-cpp.json" \
  --title "rocPyDecode Code Coverage Report (C++ extensions)" \
  --strip-prefix "rocPyDecode/" \
  --out "${REPORT_DIR}/coverage-cpp.md"

{
  echo "## rocPyDecode Code Coverage Report (Python layer: pyRocVideoDecode, pyRocJpegDecode)"
  echo
  echo '```'
  cat "${WORK}/python_coverage_report.txt" 2>/dev/null || echo "(no data - see run log)"
  echo '```'
} > "${REPORT_DIR}/coverage-python.md"

cp "${WORK}/coverage.profdata" "${REPORT_DIR}/coverage.profdata" 2>/dev/null || true
cp "${WORK}/coverage-cpp.lcov" "${REPORT_DIR}/coverage-cpp.lcov" 2>/dev/null || true
cp "${WORK}/python_coverage.json" "${REPORT_DIR}/python_coverage.json" 2>/dev/null || true

echo
echo "---------------------------------------------------------------"
echo "Functional coverage: CPU-vs-GPU frame fidelity (pyav_regression_test)"
echo "---------------------------------------------------------------"
python3 "${SCRIPT_DIR}/generate_functional_report.py" \
  --file "${ROCPYDECODE_FUNCTIONAL_COVERAGE_FILE}" \
  --out "${REPORT_DIR}/functional-coverage.md"

echo
echo "---------------------------------------------------------------"
echo "Functional coverage: codec/bit-depth capability matrix (live device query)"
echo "---------------------------------------------------------------"
python3 "${SCRIPT_DIR}/codec_capability_matrix.py" \
  --out "${REPORT_DIR}/codec-capability-matrix.md" || \
  echo "WARNING: codec_capability_matrix.py failed - see above." >&2

echo
echo "================================================================="
echo "Done. Reports written under: ${REPORT_DIR}"
echo
echo "This run covers CODE COVERAGE plus two FUNCTIONAL COVERAGE reports"
echo "(functional-coverage.md: CPU-vs-GPU frame fidelity;"
echo " codec-capability-matrix.md: live hardware codec/bit-depth support)."
echo "For known gaps and methodology notes, see:"
echo "  ${SCRIPT_DIR}/coverage-gaps.md"
echo "================================================================="
