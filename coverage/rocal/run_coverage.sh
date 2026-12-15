#!/usr/bin/env bash
#
# Local-only code-coverage runner for rocAL. Not committed, not pushed.
#
# rocAL picks CPU vs HIP at BUILD time (-DBACKEND=), unlike MIVisionX's single
# binary + runtime AGO_DEFAULT_TARGET switch. So, matching MIVisionX's own
# precedent of two separate workflows/reports (conformance.yml for CPU,
# conformance-hip.yml for HIP), this script produces TWO separate coverage
# reports - one per backend - rather than one merged number. Merging profraw
# across two different binaries (different compiled code per backend) would
# not be meaningful.
#
# What each backend pass does:
#   1. configure + build with -DENABLE_CODE_COVERAGE=ON -DCMAKE_BUILD_TYPE=Debug
#      -DBACKEND=<CPU|HIP> -DBUILD_PYPACKAGE=ON
#   2. print the `sudo make install` line and wait - this script never runs
#      sudo itself (no interactive tool call can), matching the rocal-validate
#      skill's Phase 2 handling
#   3. configure tests/pybind as its own project (it is NOT add_subdirectory'd
#      by the top-level CMakeLists, same gap rocal-validate Phase 4 works around)
#   4. run tests/cpp_api (ctest), tests/pybind (ctest), and
#      tests/python_api/unit_tests.sh, each with LLVM_PROFILE_FILE set so the
#      instrumented librocal.so / rocal_pybind*.so dump .profraw on exit
#   5. merge all .profraw for that backend -> coverage-<backend>.profdata
#   6. llvm-cov report/export (text, json, lcov) against librocal.so (+
#      rocal_pybind*.so when BUILD_PYPACKAGE landed)
#   7. write coverage/report/coverage-<backend>.md using the same summary-table
#      shape as MIVisionX's CI "Post coverage summary" step
#
# Usage:
#   ./coverage/run_coverage.sh [cpu|hip|both]      (default: both)
#
# Required env (same as rocal-validate Phase 0b):
#   ROCM_PATH       - ROCm install with amdclang++, llvm-profdata, llvm-cov.
#                     Auto-detected by ../common/detect-rocm-path.sh if unset
#                     (checks $ROCM_PATH, /opt/rocm, ~/rocm/*, which hipcc).
#   ROCAL_DATA_PATH - MIVisionX-data checkout holding the goldens. No
#                     portable default - must be set explicitly (this is test
#                     data, not a toolchain path auto-detection can find).
#
# This script does NOT install anything with sudo and does NOT push/commit
# anything. It only builds, runs tests, and writes report files under
# coverage/report/ and coverage/work/.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIBS_COVERAGE_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
SRC_ROOT="${SRC_ROOT:-${LIBS_COVERAGE_ROOT}/libs/rocAL}"
OUT_ROOT="${OUT_ROOT:-${LIBS_COVERAGE_ROOT}/output/rocal}"
if [[ ! -d "${SRC_ROOT}" ]]; then
  echo "FATAL: SRC_ROOT (${SRC_ROOT}) not found - run 'git submodule update --init libs/rocAL' first." >&2
  exit 1
fi
cd "${SRC_ROOT}"

# Note: rocAL's build/test flow has no GPU_TARGETS dependency (CPU vs HIP is
# selected via -DBACKEND=, not an arch list), so only ROCm-path detection is
# needed here - detect-gpu-target.sh is intentionally not sourced.
source "${SCRIPT_DIR}/../common/detect-rocm-path.sh"

# ROCAL_DATA_PATH is test DATA (a MIVisionX-data checkout holding the golden
# outputs), not a toolchain path - there's no portable way to auto-detect
# where a given machine keeps that checkout, so (unlike ROCM_PATH/GPU_TARGETS)
# this one is a required, explicit env var with no machine-specific default.
if [ -z "${ROCAL_DATA_PATH:-}" ]; then
  echo "FATAL: ROCAL_DATA_PATH is not set." >&2
  echo "       Point it at a MIVisionX-data checkout, e.g.:" >&2
  echo "         export ROCAL_DATA_PATH=/path/to/MIVisionX-data" >&2
  exit 1
fi
export ROCAL_DATA_PATH

LLVM_BIN="${ROCM_PATH}/lib/llvm/bin"
LLVM_PROFDATA="${LLVM_BIN}/llvm-profdata"
LLVM_COV="${LLVM_BIN}/llvm-cov"

if [ ! -x "${LLVM_PROFDATA}" ] || [ ! -x "${LLVM_COV}" ]; then
  echo "ERROR: llvm-profdata / llvm-cov not found under ${LLVM_BIN}" >&2
  echo "       Set ROCM_PATH to a ROCm install that ships amdclang's LLVM tools." >&2
  exit 1
fi

if [ ! -d "${ROCAL_DATA_PATH}/rocal_data/GoldenOutputsTensor" ]; then
  echo "ERROR: ${ROCAL_DATA_PATH}/rocal_data/GoldenOutputsTensor not found." >&2
  echo "       Set ROCAL_DATA_PATH to a MIVisionX-data checkout." >&2
  exit 1
fi

TS="$(date +%Y%m%d_%H%M%S)"
WORK="${OUT_ROOT}/work/${TS}"
REPORT_DIR="${OUT_ROOT}/report"
mkdir -p "${WORK}" "${REPORT_DIR}"

echo "== rocAL coverage run ${TS} =="
echo "   ROCM_PATH=${ROCM_PATH}"
echo "   ROCAL_DATA_PATH=${ROCAL_DATA_PATH}"
echo "   work dir: ${WORK}"

requested="${1:-both}"
case "${requested}" in
  cpu)  BACKENDS=(CPU) ;;
  hip)  BACKENDS=(HIP) ;;
  both) BACKENDS=(CPU HIP) ;;
  *) echo "ERROR: usage: $0 [cpu|hip|both]" >&2; exit 1 ;;
esac

run_backend() {
  local BACKEND="$1"
  local backend_lc
  backend_lc="$(echo "${BACKEND}" | tr '[:upper:]' '[:lower:]')"

  local BUILD_DIR="${WORK}/build-${backend_lc}"
  local INSTALL_PREFIX="${WORK}/install-${backend_lc}"
  local PROFRAW_DIR="${WORK}/profraw-${backend_lc}"
  mkdir -p "${BUILD_DIR}" "${PROFRAW_DIR}"

  echo
  echo "---------------------------------------------------------------"
  echo "[${BACKEND}] Configure"
  echo "---------------------------------------------------------------"
  # The apt rapidjson-dev package on this box (1.1.0+dfsg2-7.2) is Debian's
  # dfsg-repackaged rapidjson, which drops IterativeParseInit/IterativeParseNext
  # (makes IterativeParse private) - found missing on a real run, breaking
  # include/meta_data/lookahead_parser.h. If a corrected override config is
  # present (see coverage/README-local-overrides, written once by hand), point
  # find_package(RapidJSON) at it instead of touching /usr.
  # LibTar (optional - only gates the WebDataset reader, per rocAL/CMakeLists.txt's
  # own "optional packages" grouping). apt's libtar-dev ships libtar.a built
  # without -fPIC - found on a real run: it links fine into the earlier ctest
  # binaries but fails linking the actual librocal.so shared object
  # (`relocation R_X86_64_PC32 ... recompile with -fPIC`). Skip it rather than
  # rebuild libtar from source just for an optional reader.
  local RAPIDJSON_OVERRIDE_ARGS=()
  if [ -f "/home/lms/.cache/rocal_coverage_overrides/rapidjson_cmake/RapidJSONConfig.cmake" ]; then
    RAPIDJSON_OVERRIDE_ARGS=(-DRapidJSON_DIR=/home/lms/.cache/rocal_coverage_overrides/rapidjson_cmake)
  fi

  # pybind11 isn't a system/pip package by default here, and rocAL's own
  # find_package(pybind11 QUIET CONFIG) call has no HINTS of its own - found
  # missing on a real run ("rocAL pybind requires pybind11 >= 3.1, Not
  # Found"), which silently skipped building rocal_pybind entirely (0 pybind
  # coverage, "No tests were found" in tests/pybind). `pip install pybind11`
  # ships a real CMake package; point CONFIG mode at it explicitly.
  local PYBIND11_DIR_ARGS=()
  if python3 -m pybind11 --cmakedir >/dev/null 2>&1; then
    PYBIND11_DIR_ARGS=(-Dpybind11_DIR="$(python3 -m pybind11 --cmakedir)")
  fi

  cmake -S "${SRC_ROOT}" -B "${BUILD_DIR}" \
    -DROCM_PATH="${ROCM_PATH}" \
    -DBACKEND="${BACKEND}" \
    -DCMAKE_BUILD_TYPE=Debug \
    -DENABLE_CODE_COVERAGE=ON \
    -DBUILD_PYPACKAGE=ON \
    -DCMAKE_INSTALL_PREFIX="${INSTALL_PREFIX}" \
    "${RAPIDJSON_OVERRIDE_ARGS[@]}" \
    "${PYBIND11_DIR_ARGS[@]}" \
    -DCMAKE_DISABLE_FIND_PACKAGE_LibTar=ON \
    2>&1 | tee "${WORK}/configure-${backend_lc}.log"

  echo
  echo "[${BACKEND}] Build"
  cmake --build "${BUILD_DIR}" -j"$(nproc)" 2>&1 | tee "${WORK}/build-${backend_lc}.log"

  echo
  echo "---------------------------------------------------------------"
  echo "[${BACKEND}] Needs an install. This script does not run sudo."
  echo "Run this yourself, then press Enter to continue:"
  echo
  echo "  ! cd ${BUILD_DIR} && sudo make install"
  echo "---------------------------------------------------------------"
  read -r -p "Press Enter once installed to ${INSTALL_PREFIX}... " _

  if [ ! -f "${INSTALL_PREFIX}/lib/librocal.so" ]; then
    echo "ERROR: ${INSTALL_PREFIX}/lib/librocal.so not found after install - aborting ${BACKEND} pass." >&2
    return 1
  fi

  echo
  echo "[${BACKEND}] Configure tests/pybind as its own project (not add_subdirectory'd at top level)"
  local PYBIND_BUILD="${WORK}/pybind-${backend_lc}"
  mkdir -p "${PYBIND_BUILD}"
  cmake -S "${SRC_ROOT}/tests/pybind" -B "${PYBIND_BUILD}" \
    -DROCM_PATH="${INSTALL_PREFIX}" \
    2>&1 | tee "${WORK}/configure-pybind-${backend_lc}.log" || true

  echo
  echo "[${BACKEND}] Run tests/cpp_api (ctest)"
  export LD_LIBRARY_PATH="${INSTALL_PREFIX}/lib:${ROCM_PATH}/lib:${LD_LIBRARY_PATH:-}"
  export LLVM_PROFILE_FILE="${PROFRAW_DIR}/cpp_api_%p.profraw"
  ( cd "${BUILD_DIR}" && ctest --output-on-failure 2>&1 | tee "${WORK}/ctest-cpp_api-${backend_lc}.log" ) || true

  echo
  echo "[${BACKEND}] Run tests/pybind (ctest)"
  export PYTHONPATH="${INSTALL_PREFIX}/lib:${PYTHONPATH:-}"
  export LLVM_PROFILE_FILE="${PROFRAW_DIR}/pybind_%p.profraw"
  # librocal.so built with -fprofile-instr-generate carries a large static TLS
  # block (per-function/thread profiling counters). Python's pybind extension
  # loads it via a *late* dlopen() (on `import rocal_pybind`), which only has
  # access to glibc's limited static-TLS surplus pool - found failing on a real
  # HIP+coverage run with "cannot allocate memory in static TLS block" on every
  # single pybind test. Preloading the exact same library at process-startup
  # time (LD_PRELOAD) reserves its static TLS from the full pool instead, and
  # the later dlopen() from the pybind extension then just reuses that already-
  # loaded instance (same soname) - standard glibc workaround for this error
  # class. Harmless to set for CPU too (smaller TLS footprint, never hits the
  # limit, but preloading what would load anyway changes nothing there).
  export LD_PRELOAD="${INSTALL_PREFIX}/lib/librocal.so"
  ( cd "${PYBIND_BUILD}" && ctest --output-on-failure 2>&1 | tee "${WORK}/ctest-pybind-${backend_lc}.log" ) || true
  unset LD_PRELOAD

  echo
  echo "[${BACKEND}] Run tests/python_api/unit_tests.sh"
  local DEV_ARG=0
  [ "${BACKEND}" = "HIP" ] && DEV_ARG=1
  export LLVM_PROFILE_FILE="${PROFRAW_DIR}/python_api_%p.profraw"
  # Same static-TLS-block dlopen issue as the tests/pybind step above - see the
  # comment there.
  export LD_PRELOAD="${INSTALL_PREFIX}/lib/librocal.so"
  (
    cd "${SRC_ROOT}/tests/python_api"
    bash unit_tests.sh "${DEV_ARG}" 2>&1 | tee "${WORK}/python_api-${backend_lc}.log"
  ) || true
  unset LD_PRELOAD
  # Housekeeping: move the suite's output/log artifacts out of tests/python_api
  # into this run's work dir instead of leaving them behind in the repo.
  find "${SRC_ROOT}/tests/python_api" -maxdepth 1 \
    \( -name 'rocal_python_unittest_output_folder_*' -o -name 'rocal_unittest_log_file_*' \) \
    -exec mv {} "${WORK}/" \; 2>/dev/null || true

  echo
  echo "[${BACKEND}] Merge profraw"
  find "${PROFRAW_DIR}" -name '*.profraw' -type f > "${WORK}/profraw_list_${backend_lc}.txt"
  local n
  n=$(wc -l < "${WORK}/profraw_list_${backend_lc}.txt")
  echo "  ${n} profraw files found"
  if [ "${n}" -eq 0 ]; then
    echo "WARNING: no profraw files for ${BACKEND} - no tests ran, or install was stale. Skipping report." >&2
    return 1
  fi
  "${LLVM_PROFDATA}" merge -sparse --failure-mode=all \
    -f "${WORK}/profraw_list_${backend_lc}.txt" \
    -o "${WORK}/coverage-${backend_lc}.profdata"

  echo
  echo "[${BACKEND}] llvm-cov report/export"
  local COV_OBJECTS=("${INSTALL_PREFIX}/lib/librocal.so")
  local PYBIND_SO
  PYBIND_SO="$(find "${INSTALL_PREFIX}/lib" -iname 'rocal_pybind*.so' 2>/dev/null | head -1 || true)"
  [ -n "${PYBIND_SO}" ] && COV_OBJECTS+=(-object "${PYBIND_SO}")

  "${LLVM_COV}" report "${COV_OBJECTS[@]}" \
    -instr-profile="${WORK}/coverage-${backend_lc}.profdata" \
    -ignore-filename-regex='(test|conformance)' \
    | tee "${WORK}/coverage_report-${backend_lc}.txt"

  "${LLVM_COV}" export "${COV_OBJECTS[@]}" \
    -instr-profile="${WORK}/coverage-${backend_lc}.profdata" \
    -format=text -ignore-filename-regex='(test|conformance)' \
    > "${WORK}/coverage-${backend_lc}.json"

  "${LLVM_COV}" export "${COV_OBJECTS[@]}" \
    -instr-profile="${WORK}/coverage-${backend_lc}.profdata" \
    -format=lcov -ignore-filename-regex='(test|conformance)' \
    > "${WORK}/coverage-${backend_lc}.lcov"

  if command -v genhtml >/dev/null 2>&1; then
    genhtml "${WORK}/coverage-${backend_lc}.lcov" \
      --output-directory "${REPORT_DIR}/html-${backend_lc}" \
      --branch-coverage --title "rocAL Code Coverage (${BACKEND})" \
      --ignore-errors source 2>&1 || echo "WARNING: genhtml had errors" >&2
  else
    echo "NOTE: genhtml/lcov not installed - skipping HTML report (llvm-cov numbers are unaffected)."
  fi

  echo
  echo "[${BACKEND}] Writing summary -> ${REPORT_DIR}/coverage-${backend_lc}.md"
  python3 "${SCRIPT_DIR}/generate_report.py" \
    --json "${WORK}/coverage-${backend_lc}.json" \
    --title "rocAL Code Coverage Report (${BACKEND})" \
    --strip-prefix "rocAL/" \
    --out "${REPORT_DIR}/coverage-${backend_lc}.md"

  cp "${WORK}/coverage-${backend_lc}.profdata" "${REPORT_DIR}/coverage-${backend_lc}.profdata"
  cp "${WORK}/coverage-${backend_lc}.lcov" "${REPORT_DIR}/coverage-${backend_lc}.lcov"
}

FAILED=()
for b in "${BACKENDS[@]}"; do
  if ! run_backend "${b}"; then
    FAILED+=("${b}")
  fi
done

echo
echo "================================================================="
echo "Done. Reports written under: ${REPORT_DIR}"
echo
echo "This run covers CODE COVERAGE only. For the test-coverage and"
echo "functionality-coverage pillars, see the existing hand-written gap"
echo "analysis at:"
echo "  ${SRC_ROOT}/.claude/skills/rocal-validate/references/coverage-gaps.md"
echo "Read both together - a green code-coverage number on an untested"
echo "path (per that doc) is the most misleading result either can produce"
echo "alone."
if [ "${#FAILED[@]}" -gt 0 ]; then
  echo
  echo "WARNING: backend(s) with no report produced: ${FAILED[*]}"
fi
echo "================================================================="
