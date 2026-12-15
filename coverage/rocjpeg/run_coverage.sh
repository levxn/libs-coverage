#!/usr/bin/env bash
#
# Local-only code-coverage runner for rocJPEG. Not committed, not pushed.
#
# rocJPEG is a GPU-only hardware JPEG decode SDK (VA-API + HIP post-process
# kernels) with no CPU software-decode path, so unlike rocAL/MIVisionX there
# is no CPU-vs-HIP backend split here - just one instrumented build.
#
# Unlike rocPyDecode/rocAL/MIVisionX, rocJPEG's own ctest suite
# (test/CMakeLists.txt, ~31 add_test() cases: native/crop/batch/async/caps
# decode-format matrix + rocjpeg_negative_api_tests, plus 4 more MD5-check
# tests when FFmpeg is present) is already comprehensive - there is no
# separate "Jenkins gap" tier of script-only / non-ctest-registered coverage
# to chase here, unlike rocAL. test/rocjpeg_benchmark and test/vcn_engine_busy
# are perf/telemetry tools that just re-run the SAME jpegdecodeperf sample
# ctest already exercises (with amd-smi monitoring / repeat-count tuning on
# top) - they don't reach any new rocjpeg code paths, so they're not run here.
#
# Each ctest case is a `ctest --build-and-test` block that configures+builds
# ONE sample/test program from "${ROCM_PATH}/share/rocjpeg/samples/..." (an
# ALREADY-INSTALLED, separate copy - the system rocjpeg payload, NOT this
# repo's own source tree) against whatever `find_package(rocjpeg)` resolves.
# Those sample CMakeLists.txt files use a single ROCM_PATH for BOTH compiler
# discovery (${ROCM_PATH}/lib/llvm/bin/amdclang++) AND `list(APPEND
# CMAKE_PREFIX_PATH ${ROCM_PATH}/lib/cmake)` - the same ROCM_PATH-conflation
# pattern hit repeatedly in rocAL's coverage work. Fixed here the same way:
# keep ROCM_PATH pointed at the real toolchain, and force find_package(rocjpeg)
# to resolve to THIS run's instrumented install via a small, explicit,
# backward-compatible hook patched into test/CMakeLists.txt (gated on the
# ROCJPEG_COVERAGE_ROCJPEG_DIR env var - a no-op, unmodified-upstream-behavior
# when unset): every `--build-and-test` call gets an extra
# `--build-options -Drocjpeg_DIR=<this run's install>/lib/cmake/rocjpeg`,
# which overrides find_package(rocjpeg CONFIG)'s resolution directly (more
# robust than relying on CMAKE_PREFIX_PATH search-order precedence - tried
# first, empirically does NOT reliably win over the explicit
# `list(APPEND CMAKE_PREFIX_PATH ${ROCM_PATH}/lib/cmake)` in each sample's own
# CMakeLists.txt even when set as an env var ahead of time).
#
# Also found the hard way on a real run: our own install's librocjpeg.so.1
# carries a `$ORIGIN/rocm_sysdeps/lib` RUNPATH entry for libva/libdrm_amdgpu
# (mirroring the system install's own layout), but THIS install has no
# rocm_sysdeps/ subdirectory of its own - rocjpeg doesn't install those, the
# toolchain just bundles them. Needs `${ROCM_PATH}/lib/rocm_sysdeps/lib` on
# LD_LIBRARY_PATH at test-run time to resolve. Must NOT also add
# `${ROCM_PATH}/lib` itself to LD_LIBRARY_PATH alongside it though - found on
# a real run that doing so makes the dynamic linker resolve librocjpeg.so.1
# from there instead (LD_LIBRARY_PATH entries are searched before a binary's
# own DT_RUNPATH, so the toolchain's *system* librocjpeg.so.1 would win over
# the sample binary's own RUNPATH, which otherwise correctly lists this run's
# instrumented install/lib first - silently producing a 0% coverage pass with
# no visible error, since the sample still runs and passes against the
# uninstrumented system copy). libamdhip64.so.7 / librocprofiler-register.so.0
# are still found fine without ${ROCM_PATH}/lib on LD_LIBRARY_PATH, via each
# sample binary's own (compiler-default, absolute-path) RUNPATH to the
# toolchain.
#
# Usage:
#   ./coverage/run_coverage.sh
#
# Required env:
#   ROCM_PATH - ROCm install with amdclang++, llvm-profdata, llvm-cov, HIP,
#               libva/libdrm_amdgpu (TheRock's bundled rocm_sysdeps), and the
#               rocjpeg test images under share/rocjpeg/images (defaults to
#               /home/lms/rocm/therock-10.3)
#
# This script does not install anything with sudo (installs to a local
# coverage/work/<timestamp>/install prefix, not ROCM_PATH) and does not
# push/commit anything. It only builds, runs tests, and writes report files
# under coverage/report/ and coverage/work/.
#
# Besides CODE coverage (coverage.md), this also produces two FUNCTIONAL
# coverage reports (a different pillar - did a result actually match the
# correct answer, not just "did this line execute"):
#   capability-matrix.md    - a tiny standalone probe (capability_probe/,
#                              built fresh each run against this run's
#                              instrumented install) that calls
#                              rocJpegGetDecoderCaps() live and reports the
#                              real chroma-subsampling x output-format support
#                              matrix for the actual GPU/driver on this box.
#   functional-coverage.md  - re-runs the same md5_check-capable sample
#                              binaries ctest already built (jpegDecode,
#                              jpegDecodeBatched, jpegDecodeAsync,
#                              jpegDecodeBatchedAsync - idempotent, read-only
#                              decode calls), this time capturing stdout so
#                              generate_functional_report.py can parse every
#                              per-image MD5-digest-vs-FFmpeg-reference
#                              match/mismatch line, not just ctest's
#                              pass/fail for the whole run.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIBS_COVERAGE_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
SRC_ROOT="${SRC_ROOT:-${LIBS_COVERAGE_ROOT}/libs/rocm-systems/projects/rocjpeg}"
OUT_ROOT="${OUT_ROOT:-${LIBS_COVERAGE_ROOT}/output/rocjpeg}"
if [[ ! -d "${SRC_ROOT}" ]]; then
  echo "FATAL: SRC_ROOT (${SRC_ROOT}) not found - run 'git submodule update --init libs/rocm-systems' first." >&2
  exit 1
fi
cd "${SRC_ROOT}"

# No GPU_TARGETS dependency here (rocJPEG itself has no CMake GPU_TARGETS
# option - it's a thin host-side SDK over the system VA-API/HIP runtime).
source "${SCRIPT_DIR}/../common/detect-rocm-path.sh"

LLVM_BIN="${ROCM_PATH}/lib/llvm/bin"
LLVM_PROFDATA="${LLVM_BIN}/llvm-profdata"
LLVM_COV="${LLVM_BIN}/llvm-cov"

if [ ! -x "${LLVM_PROFDATA}" ] || [ ! -x "${LLVM_COV}" ]; then
  echo "ERROR: llvm-profdata / llvm-cov not found under ${LLVM_BIN}" >&2
  exit 1
fi

IMAGES_DIR="${ROCM_PATH}/share/rocjpeg/images"
if [ ! -d "${IMAGES_DIR}" ] || ! compgen -G "${IMAGES_DIR}/*.jpg" > /dev/null; then
  echo "ERROR: ${IMAGES_DIR}/*.jpg not found - the ctest suite needs the system" >&2
  echo "       rocjpeg install's sample images (installed as part of ROCM_PATH," >&2
  echo "       not this repo's own build)." >&2
  exit 1
fi

TS="$(date +%Y%m%d_%H%M%S)"
WORK="${OUT_ROOT}/work/${TS}"
REPORT_DIR="${OUT_ROOT}/report"
BUILD_DIR="${WORK}/build"
INSTALL_DIR="${WORK}/install"
PROFRAW_DIR="${WORK}/profraw"
mkdir -p "${WORK}" "${REPORT_DIR}" "${BUILD_DIR}" "${INSTALL_DIR}" "${PROFRAW_DIR}"

echo "== rocJPEG coverage run ${TS} =="
echo "   ROCM_PATH=${ROCM_PATH}"
echo "   work dir: ${WORK}"
echo "   install prefix: ${INSTALL_DIR}"

# See the big comment block above: these are read by the local-only hook
# patched into test/CMakeLists.txt. Must be exported BEFORE the configure
# below, since the hook's value is baked into the generated CTestTestfile.cmake
# at configure time - setting it only before `ctest` runs (after configure)
# is too late.
export ROCJPEG_COVERAGE_ROCJPEG_DIR="${INSTALL_DIR}/lib/cmake/rocjpeg"
# share/rocjpeg/cmake/FindFFmpeg.cmake, so the md5_check-capable samples'
# own find_package(FFmpeg) succeeds even when ROCM_PATH's installed payload
# predates that install(FILES ...) rule (see test/CMakeLists.txt hook comment).
export ROCJPEG_COVERAGE_CMAKE_MODULE_PATH="${INSTALL_DIR}/share/rocjpeg/cmake"
# Found on a real run: ROCM_PATH's installed payload on this box also has no
# share/rocjpeg/md5/ reference-digest directory at all (same packaging-gap
# vintage as the missing cmake/ dir above) - point the ctest -md5_check
# argument at this run's own fresh install instead, which does install one
# (from data/md5/).
export ROCJPEG_COVERAGE_MD5_DIR="${INSTALL_DIR}/share/rocjpeg/md5"
# Found on a real run, root cause of the above two: ROCM_PATH's installed
# payload on this box is the OLDER rocjpeg v1.14.0 sample/test SOURCE, which
# predates the -md5_check/-md5 feature entirely - no CMAKE_MODULE_PATH or
# reference-digest-path fix can make that older jpegDecode.cpp source
# recognize an argument its own arg parser has no code path for at all (it
# just prints usage text and exits 0 - a false PASS with zero decoding).
# Build every ctest sample from this run's own current (v1.15.0+) install
# instead, which does carry the up-to-date sample sources.
export ROCJPEG_COVERAGE_SAMPLES_ROOT="${INSTALL_DIR}/share/rocjpeg"

echo
echo "---------------------------------------------------------------"
echo "Configure (BUILD_TESTS=OFF - ctest's own add_subdirectory(test) is"
echo "unconditional and is what actually registers the 31 add_test() cases;"
echo "BUILD_TESTS only gates installing extra standalone sample binaries to"
echo "share/rocjpeg/bin, which this run doesn't need)"
echo "---------------------------------------------------------------"
cmake -S "${SRC_ROOT}" -B "${BUILD_DIR}" \
  -DROCM_PATH="${ROCM_PATH}" \
  -DCMAKE_BUILD_TYPE=Debug \
  -DENABLE_CODE_COVERAGE=ON \
  -DCMAKE_INSTALL_PREFIX="${INSTALL_DIR}" \
  -DBUILD_TESTS=OFF \
  2>&1 | tee "${WORK}/configure.log"

echo
echo "[rocJPEG] Build"
cmake --build "${BUILD_DIR}" -j"$(nproc)" 2>&1 | tee "${WORK}/build.log"

if [ ! -f "${BUILD_DIR}/lib/librocjpeg.so" ]; then
  echo "ERROR: ${BUILD_DIR}/lib/librocjpeg.so not found after build - aborting." >&2
  exit 1
fi

echo
echo "[rocJPEG] Install to local prefix (no sudo needed - not ROCM_PATH)"
cmake --install "${BUILD_DIR}" --prefix "${INSTALL_DIR}" 2>&1 | tail -5

if [ ! -f "${ROCJPEG_COVERAGE_ROCJPEG_DIR}/rocjpeg-config.cmake" ]; then
  echo "ERROR: ${ROCJPEG_COVERAGE_ROCJPEG_DIR}/rocjpeg-config.cmake not found after install." >&2
  exit 1
fi

echo
echo "---------------------------------------------------------------"
echo "ctest (31 add_test() cases: decode format/crop/batch/async/caps matrix,"
echo "rocjpeg_negative_api_tests, + MD5-check tests if FFmpeg was found)"
echo "---------------------------------------------------------------"
export LLVM_PROFILE_FILE="${PROFRAW_DIR}/ctest_%p.profraw"
# Scoped to rocm_sysdeps/lib ONLY - see the big comment block above for why
# ${ROCM_PATH}/lib itself must NOT also be on LD_LIBRARY_PATH here.
export LD_LIBRARY_PATH="${ROCM_PATH}/lib/rocm_sysdeps/lib"
( cd "${BUILD_DIR}" && ctest --output-on-failure 2>&1 | tee "${WORK}/ctest.log" ) || true

echo
echo "---------------------------------------------------------------"
echo "Functional coverage 1/2: capability matrix (live rocJpegGetDecoderCaps()"
echo "query against the real GPU/driver on this box)"
echo "---------------------------------------------------------------"
CAPPROBE_BUILD="${WORK}/capability_probe_build"
mkdir -p "${CAPPROBE_BUILD}"
cmake -S "${SCRIPT_DIR}/capability_probe" -B "${CAPPROBE_BUILD}" \
  -DROCM_PATH="${ROCM_PATH}" \
  -Drocjpeg_DIR="${ROCJPEG_COVERAGE_ROCJPEG_DIR}" \
  2>&1 | tee "${WORK}/configure-capability_probe.log" | tail -5
cmake --build "${CAPPROBE_BUILD}" -j"$(nproc)" 2>&1 | tee "${WORK}/build-capability_probe.log" | tail -10
export LLVM_PROFILE_FILE="${PROFRAW_DIR}/capprobe_%p.profraw"
"${CAPPROBE_BUILD}/capability_probe" -o "${WORK}/capability-matrix.md" || \
  echo "WARNING: capability_probe failed - see above." >&2

echo
echo "---------------------------------------------------------------"
echo "Functional coverage 2/2: MD5 fidelity (GPU/VA-API decode vs FFmpeg"
echo "hardware-decode reference digest) - re-runs the same md5_check-capable"
echo "sample binaries ctest already built (idempotent, read-only decode calls),"
echo "capturing stdout this time so every per-image match/mismatch line can be"
echo "parsed, not just ctest's pass/fail for the whole run. Also contributes"
echo "additional profraw to the merge below."
echo "---------------------------------------------------------------"
MD5_DIR="${ROCJPEG_COVERAGE_MD5_DIR}"
MD5_LOG_ARGS=()
if [ -d "${MD5_DIR}" ]; then
  declare -A MD5_SAMPLES=(
    [jpegDecode]="jpegdecode"
    [jpegDecodeBatched]="jpegdecodebatched -b 4"
    [jpegDecodeAsync]="jpegdecodeasync"
    [jpegDecodeBatchedAsync]="jpegdecodebatchedasync -b 4"
  )
  for sample_dir in "${!MD5_SAMPLES[@]}"; do
    read -r exe extra_args <<< "${MD5_SAMPLES[$sample_dir]}"
    BIN="${BUILD_DIR}/test/${sample_dir}/${exe}"
    LOG="${WORK}/md5_${sample_dir}.log"
    if [ -x "${BIN}" ]; then
      export LLVM_PROFILE_FILE="${PROFRAW_DIR}/md5fid_${sample_dir}_%p.profraw"
      "${BIN}" -i "${IMAGES_DIR}/" ${extra_args} -md5_check "${MD5_DIR}/" > "${LOG}" 2>&1 || \
        echo "  (${sample_dir} -md5_check: non-zero exit - see ${LOG})"
      MD5_LOG_ARGS+=(--log "${sample_dir}=${LOG}")
    else
      echo "  NOTE: ${BIN} not found (FFmpeg not available at build time?) - skipping ${sample_dir}."
    fi
  done
else
  echo "NOTE: ${MD5_DIR} not found - skipping MD5 fidelity pass."
fi
python3 "${SCRIPT_DIR}/generate_functional_report.py" \
  "${MD5_LOG_ARGS[@]}" \
  --out "${WORK}/functional-coverage.md"

echo
echo "---------------------------------------------------------------"
echo "Merge profraw"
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
echo "llvm-cov report/export"
"${LLVM_COV}" report "${INSTALL_DIR}/lib/librocjpeg.so.1" \
  -instr-profile="${WORK}/coverage.profdata" \
  -ignore-filename-regex='(test/|samples/)' \
  | tee "${WORK}/coverage_report.txt"

"${LLVM_COV}" export "${INSTALL_DIR}/lib/librocjpeg.so.1" \
  -instr-profile="${WORK}/coverage.profdata" \
  -format=text -ignore-filename-regex='(test/|samples/)' \
  > "${WORK}/coverage.json"

"${LLVM_COV}" export "${INSTALL_DIR}/lib/librocjpeg.so.1" \
  -instr-profile="${WORK}/coverage.profdata" \
  -format=lcov -ignore-filename-regex='(test/|samples/)' \
  > "${WORK}/coverage.lcov"

echo
echo "Writing summary -> ${REPORT_DIR}/"
python3 "${SCRIPT_DIR}/generate_report.py" \
  --json "${WORK}/coverage.json" \
  --title "rocJPEG Code Coverage Report" \
  --strip-prefix "rocjpeg/" \
  --strip-prefix "rocm-systems/projects/rocjpeg/" \
  --out "${REPORT_DIR}/coverage.md"

cp "${WORK}/coverage.profdata" "${REPORT_DIR}/coverage.profdata" 2>/dev/null || true
cp "${WORK}/coverage.lcov" "${REPORT_DIR}/coverage.lcov" 2>/dev/null || true
cp "${WORK}/functional-coverage.md" "${REPORT_DIR}/functional-coverage.md" 2>/dev/null || true
cp "${WORK}/capability-matrix.md" "${REPORT_DIR}/capability-matrix.md" 2>/dev/null || true

echo
echo "================================================================="
echo "Done. Reports written under: ${REPORT_DIR}"
echo
echo "This run covers CODE COVERAGE (coverage.md) plus two FUNCTIONAL"
echo "COVERAGE reports (functional-coverage.md: GPU-vs-FFmpeg MD5 fidelity;"
echo "capability-matrix.md: live hardware chroma-subsampling/output-format"
echo "support)."
echo "Raw ctest log: ${WORK}/ctest.log"
echo "================================================================="
