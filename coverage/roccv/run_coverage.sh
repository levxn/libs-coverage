#!/usr/bin/env bash
#
# Local-only code-coverage runner for rocCV. Not committed, not pushed.
#
# Unlike rocAL/MIVisionX, rocCV compiles CPU and HIP kernels into ONE binary
# with runtime dispatch (eDeviceType), and its existing test pattern already
# runs the golden-model comparison (CPU result vs GPU result, byte-for-byte)
# per operator - see rocCV/CLAUDE.md. So a single instrumented build+run is
# enough to exercise both code paths; there is no CPU/HIP split the way
# rocAL needs.
#
# What this script does:
#   1. configure + build with -DENABLE_CODE_COVERAGE=ON -DCMAKE_BUILD_TYPE=Debug
#      -DTESTS=ON -DBUILD_PYPACKAGE=ON  (no install needed - rocCV's own docs
#      run tests straight out of the build dir)
#   2. run ctest (tests/roccv/cpp, one binary per operator + core/plumbing
#      tests) with LLVM_PROFILE_FILE set
#   3. run pytest tests/roccv/python/ (PYTHONPATH=build/lib) with
#      LLVM_PROFILE_FILE set, so the instrumented libroccv.so / rocpycv*.so
#      dump .profraw even though the process is python3
#   4. merge .profraw -> coverage.profdata
#   5. llvm-cov report/export (text, json, lcov) against libroccv.so + rocpycv*.so
#   6. write coverage/report/coverage.md using the same summary-table shape
#      as MIVisionX's CI "Post coverage summary" step
#
# Usage:
#   ./coverage/run_coverage.sh
#
# Required env:
#   ROCM_PATH   - ROCm install with amdclang++, llvm-profdata, llvm-cov
#                 (defaults to /home/lms/rocm/therock-10.3 on this box)
#   GPU_TARGETS - defaults to gfx950 (this box's GPU) only. The default
#                 fat-binary build (~17 architectures) plus coverage
#                 instrumentation plus -gdwarf-4 debug info made the final
#                 link of libroccv.so overflow ld.lld's PC32 relocation range
#                 (`relocation R_X86_64_PC32 out of range`) on a real run -
#                 single-arch avoids that and is all a local coverage run on
#                 this device needs anyway.
#
# This script does not install anything, does not need sudo, and does not
# push/commit anything. It only builds, runs tests, and writes report files
# under coverage/report/ and coverage/work/.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIBS_COVERAGE_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
SRC_ROOT="${SRC_ROOT:-${LIBS_COVERAGE_ROOT}/libs/rocCV}"
OUT_ROOT="${OUT_ROOT:-${LIBS_COVERAGE_ROOT}/output/roccv}"
if [[ ! -d "${SRC_ROOT}" ]]; then
  echo "FATAL: SRC_ROOT (${SRC_ROOT}) not found - run 'git submodule update --init libs/rocCV' first." >&2
  exit 1
fi
cd "${SRC_ROOT}"

source "${SCRIPT_DIR}/../common/detect-gpu-target.sh"
source "${SCRIPT_DIR}/../common/detect-rocm-path.sh"

LLVM_BIN="${ROCM_PATH}/lib/llvm/bin"
LLVM_PROFDATA="${LLVM_BIN}/llvm-profdata"
LLVM_COV="${LLVM_BIN}/llvm-cov"

if [ ! -x "${LLVM_PROFDATA}" ] || [ ! -x "${LLVM_COV}" ]; then
  echo "ERROR: llvm-profdata / llvm-cov not found under ${LLVM_BIN}" >&2
  echo "       Set ROCM_PATH to a ROCm install that ships amdclang's LLVM tools." >&2
  exit 1
fi

# Found the hard way on a real run: `python3 -m pytest ... || true` below
# silently swallows a missing pytest just as cleanly as a real empty test
# collection, and the script sailed on to produce a report claiming 0%
# coverage for python/ - indistinguishable from "tests ran but exercised
# nothing" unless you read pytest.log by hand. Fail loudly up front instead.
if ! python3 -c "import pytest" >/dev/null 2>&1; then
  echo "ERROR: Python 'pytest' package not installed - tests/roccv/python/ would" >&2
  echo "       silently collect/run nothing (the trailing '|| true' on the pytest" >&2
  echo "       call does not distinguish that from a real failure)." >&2
  echo "       Run: pip3 install --user pytest" >&2
  exit 1
fi

TS="$(date +%Y%m%d_%H%M%S)"
WORK="${OUT_ROOT}/work/${TS}"
REPORT_DIR="${OUT_ROOT}/report"
BUILD_DIR="${WORK}/build"
PROFRAW_DIR="${WORK}/profraw"
mkdir -p "${WORK}" "${REPORT_DIR}" "${BUILD_DIR}" "${PROFRAW_DIR}"

echo "== rocCV coverage run ${TS} =="
echo "   ROCM_PATH=${ROCM_PATH}"
echo "   work dir: ${WORK}"

echo
echo "---------------------------------------------------------------"
echo "Configure"
echo "---------------------------------------------------------------"
cmake -S "${SRC_ROOT}" -B "${BUILD_DIR}" \
  -DROCM_PATH="${ROCM_PATH}" \
  -DCMAKE_BUILD_TYPE=Debug \
  -DENABLE_CODE_COVERAGE=ON \
  -DGPU_TARGETS="${GPU_TARGETS}" \
  -DTESTS=ON \
  -DBUILD_PYPACKAGE=ON \
  2>&1 | tee "${WORK}/configure.log"

echo
echo "Build"
cmake --build "${BUILD_DIR}" --parallel 2>&1 | tee "${WORK}/build.log"

LIBROCCV="$(find "${BUILD_DIR}" -iname 'libroccv.so' | head -1 || true)"
if [ -z "${LIBROCCV}" ]; then
  echo "ERROR: libroccv.so not found under ${BUILD_DIR} after build." >&2
  exit 1
fi

echo
echo "---------------------------------------------------------------"
echo "Run ctest (tests/roccv/cpp)"
echo "---------------------------------------------------------------"
# Functional-coverage side channel (CPU-vs-GPU numeric fidelity, see
# test_helpers.hpp's FunctionalCoverageRecorder) - each operator test binary
# flushes its own <binary>.jsonl here on exit. Purely additive to code
# coverage; does not affect ctest's own pass/fail.
FUNCTIONAL_COVERAGE_DIR="${WORK}/functional_coverage"
mkdir -p "${FUNCTIONAL_COVERAGE_DIR}"
export ROCCV_FUNCTIONAL_COVERAGE_DIR="${FUNCTIONAL_COVERAGE_DIR}"
export LLVM_PROFILE_FILE="${PROFRAW_DIR}/ctest_%p.profraw"
( cd "${BUILD_DIR}" && ctest --output-on-failure 2>&1 | tee "${WORK}/ctest.log" ) || true

echo
echo "---------------------------------------------------------------"
echo "Run pytest (tests/roccv/python)"
echo "---------------------------------------------------------------"
export PYTHONPATH="${BUILD_DIR}/lib:${PYTHONPATH:-}"
export LLVM_PROFILE_FILE="${PROFRAW_DIR}/pytest_%p.profraw"
python3 -m pytest "${SRC_ROOT}/tests/roccv/python/" \
  --data_dir="${SRC_ROOT}/data" \
  2>&1 | tee "${WORK}/pytest.log" || true

echo
echo "---------------------------------------------------------------"
echo "Merge profraw"
echo "---------------------------------------------------------------"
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
echo "---------------------------------------------------------------"
echo "llvm-cov report/export"
echo "---------------------------------------------------------------"
COV_OBJECTS=("${LIBROCCV}")
ROCPYCV_SO="$(find "${BUILD_DIR}" -iname 'rocpycv*.so' | head -1 || true)"
[ -n "${ROCPYCV_SO}" ] && COV_OBJECTS+=(-object "${ROCPYCV_SO}")

"${LLVM_COV}" report "${COV_OBJECTS[@]}" \
  -instr-profile="${WORK}/coverage.profdata" \
  -ignore-filename-regex='(tests/|third_party/)' \
  | tee "${WORK}/coverage_report.txt"

"${LLVM_COV}" export "${COV_OBJECTS[@]}" \
  -instr-profile="${WORK}/coverage.profdata" \
  -format=text -ignore-filename-regex='(tests/|third_party/)' \
  > "${WORK}/coverage.json"

"${LLVM_COV}" export "${COV_OBJECTS[@]}" \
  -instr-profile="${WORK}/coverage.profdata" \
  -format=lcov -ignore-filename-regex='(tests/|third_party/)' \
  > "${WORK}/coverage.lcov"

if command -v genhtml >/dev/null 2>&1; then
  genhtml "${WORK}/coverage.lcov" \
    --output-directory "${REPORT_DIR}/html" \
    --branch-coverage --title "rocCV Code Coverage" \
    --ignore-errors source 2>&1 || echo "WARNING: genhtml had errors" >&2
else
  echo "NOTE: genhtml/lcov not installed - skipping HTML report (llvm-cov numbers are unaffected)."
fi

echo
echo "Writing summary -> ${REPORT_DIR}/coverage.md"
python3 "${SCRIPT_DIR}/generate_report.py" \
  --json "${WORK}/coverage.json" \
  --title "rocCV Code Coverage Report" \
  --strip-prefix "rocCV/" \
  --out "${REPORT_DIR}/coverage.md"

cp "${WORK}/coverage.profdata" "${REPORT_DIR}/coverage.profdata"
cp "${WORK}/coverage.lcov" "${REPORT_DIR}/coverage.lcov"

echo
echo "Writing functional-coverage summary -> ${REPORT_DIR}/functional-coverage.md"
python3 "${SCRIPT_DIR}/generate_functional_report.py" \
  --dir "${FUNCTIONAL_COVERAGE_DIR}" \
  --out "${REPORT_DIR}/functional-coverage.md"

echo
echo "================================================================="
echo "Done. Report written under: ${REPORT_DIR}"
echo
echo "This run covers CODE COVERAGE only. For test-coverage and"
echo "functionality-coverage, see the hand-written gap analysis at:"
echo "  ${SCRIPT_DIR}/coverage-gaps.md"
echo "================================================================="
