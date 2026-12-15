#!/usr/bin/env bash
#
# Local-only code-coverage runner for rocDecode. Not committed, not pushed.
#
# rocDecode has a genuine CPU/GPU backend split, unlike rocJPEG/rocPyDecode
# (GPU-only) - src/rocdecode-host/ is a separate FFmpeg-based CPU (avcodec)
# decode backend, built alongside the main VA-API/HIP GPU backend
# (src/rocdecode/, src/rocdecode/vaapi/, src/parser/) whenever FFmpeg is
# found and ROCDECODE_ENABLE_HOST_DECODER=ON (the default). Both land in ONE
# instrumented build/profraw merge here (no second CMake configure needed,
# unlike rocAL's CPU-vs-HIP two-full-builds split) - gen_dashboard.py's
# BACKEND_SPLIT["rocdecode"] does a path-prefix split of the one merged lcov
# instead (src/rocdecode-host/ = CPU, everything else under src/ = GPU).
#
# Caveat worth knowing up front: librocdecode-host.so's CPU decode path is
# only actually EXERCISED by ctest's "video_decode-Host-Backend" test
# (-backend 1), which upstream's own test/CMakeLists.txt skips whenever
# USING_THE_ROCK is true (this box's ROCM_PATH has lib/rocm_sysdeps/lib, so
# it is) - so expect rocdecode-host's real runtime coverage to be near-zero
# here even though it builds and links fine; this mirrors upstream's own
# test gating, not a bug in this script.
#
# Like rocJPEG, rocDecode's own ctest suite (test/CMakeLists.txt) is each a
# `ctest --build-and-test` block that configures+builds ONE sample/test
# program from "${ROCM_PATH}/share/rocdecode/..." (an ALREADY-INSTALLED,
# separate copy - the system rocdecode payload, NOT this repo's own source
# tree) against whatever find_package(rocdecode) resolves. Learned the hard
# way on rocJPEG (see its run_coverage.sh) that an older installed payload's
# sample SOURCE can silently predate a feature with no build-time error, so
# this applies that fix up front instead of hitting the bug again: every
# --build-and-test SOURCE directory is overridden (via the
# ROCDECODE_COVERAGE_SAMPLES_ROOT hook patched into test/CMakeLists.txt) to
# resolve against THIS run's own fresh install instead of ROCM_PATH's -
# along with the matching find_package(rocdecode) / find_package(rocdecode-host)
# pin (ROCDECODE_COVERAGE_ROCDECODE_DIR / _ROCDECODE_HOST_DIR) and a
# defensive CMAKE_MODULE_PATH forward for FindFFmpeg.cmake. The video/frames
# test DATA referenced via `-i` is left pointed at ROCM_PATH either way,
# since that's just data, not versioned API/feature surface.
#
# Same $ORIGIN/rocm_sysdeps RUNPATH + LD_LIBRARY_PATH precedence caveat as
# rocJPEG applies here too (librocdecode.so's INSTALL_RPATH is
# "$ORIGIN;$ORIGIN/rocm_sysdeps/lib", and this run's own install has no
# rocm_sysdeps/ of its own) - LD_LIBRARY_PATH below is scoped to
# ${ROCM_PATH}/lib/rocm_sysdeps/lib ONLY, never ${ROCM_PATH}/lib itself,
# or the dynamic linker would silently resolve the system's uninstrumented
# librocdecode.so instead of this run's instrumented one (LD_LIBRARY_PATH is
# searched before a binary's own DT_RUNPATH), producing a silently-passing
# 0%-coverage run with no visible error.
#
# ENABLE_EXTENDED_TESTS=ON is required to register the FFmpeg-based tests
# (videoDecode, videoDecodeMem, videoDecodeAsync, videoDecodeRGB,
# videoDecodeBatch, videoDecodePerf - tests 9-23) that exercise most of the
# demuxer/FFmpeg-interop code and are the only source of MD5 fidelity
# checks; FFmpeg is already present on this box via pkg-config
# (libavcodec/libavformat/libavutil).
#
# Usage:
#   ./coverage/run_coverage.sh
#
# Required env:
#   ROCM_PATH - ROCm install with amdclang++, llvm-profdata, llvm-cov, HIP,
#               libva/libdrm_amdgpu (TheRock's bundled rocm_sysdeps), and the
#               rocdecode test video/frames under share/rocdecode/ (defaults
#               to /home/lms/rocm/therock-10.3)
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
#                              rocDecGetDecoderCaps() live for every
#                              codec x chroma-format x bit-depth combination
#                              and reports the real support matrix for the
#                              actual GPU/driver on this box.
#   functional-coverage.md  - re-runs the same md5_check-capable sample
#                              binaries ctest already built (videoDecode x4
#                              codecs, videoDecodeMem, videoDecodeAsync
#                              sync-copy x4 codecs, plus the no-copy-control
#                              regression case - idempotent, read-only decode
#                              calls), this time capturing stdout so
#                              generate_functional_report.py can parse the
#                              per-stream MD5-digest-vs-FFmpeg-reference
#                              match/mismatch result, not just ctest's
#                              pass/fail for the whole run.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIBS_COVERAGE_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
SRC_ROOT="${SRC_ROOT:-${LIBS_COVERAGE_ROOT}/libs/rocm-systems/projects/rocdecode}"
OUT_ROOT="${OUT_ROOT:-${LIBS_COVERAGE_ROOT}/output/rocdecode}"
if [[ ! -d "${SRC_ROOT}" ]]; then
  echo "FATAL: SRC_ROOT (${SRC_ROOT}) not found - run 'git submodule update --init libs/rocm-systems' first." >&2
  exit 1
fi
cd "${SRC_ROOT}"

# No GPU_TARGETS dependency here (same reasoning as rocJPEG - no CMake
# GPU_TARGETS option of its own).
source "${SCRIPT_DIR}/../common/detect-rocm-path.sh"

LLVM_BIN="${ROCM_PATH}/lib/llvm/bin"
LLVM_PROFDATA="${LLVM_BIN}/llvm-profdata"
LLVM_COV="${LLVM_BIN}/llvm-cov"

if [ ! -x "${LLVM_PROFDATA}" ] || [ ! -x "${LLVM_COV}" ]; then
  echo "ERROR: llvm-profdata / llvm-cov not found under ${LLVM_BIN}" >&2
  exit 1
fi

VIDEO_DIR="${ROCM_PATH}/share/rocdecode/video"
FRAMES_DIR="${ROCM_PATH}/share/rocdecode/frames"
if [ ! -d "${VIDEO_DIR}" ] || [ ! -d "${FRAMES_DIR}" ]; then
  echo "ERROR: ${VIDEO_DIR} / ${FRAMES_DIR} not found - the ctest suite needs the system" >&2
  echo "       rocdecode install's sample video/frame files (installed as part of" >&2
  echo "       ROCM_PATH, not this repo's own build)." >&2
  exit 1
fi

TS="$(date +%Y%m%d_%H%M%S)"
WORK="${OUT_ROOT}/work/${TS}"
REPORT_DIR="${OUT_ROOT}/report"
BUILD_DIR="${WORK}/build"
INSTALL_DIR="${WORK}/install"
PROFRAW_DIR="${WORK}/profraw"
mkdir -p "${WORK}" "${REPORT_DIR}" "${BUILD_DIR}" "${INSTALL_DIR}" "${PROFRAW_DIR}"

echo "== rocDecode coverage run ${TS} =="
echo "   ROCM_PATH=${ROCM_PATH}"
echo "   work dir: ${WORK}"
echo "   install prefix: ${INSTALL_DIR}"

# See the big comment block above: these are read by the local-only hooks
# patched into test/CMakeLists.txt. Must be exported BEFORE the configure
# below, since the hooks' values are baked into the generated
# CTestTestfile.cmake at configure time - setting them only before `ctest`
# runs (after configure) is too late.
export ROCDECODE_COVERAGE_ROCDECODE_DIR="${INSTALL_DIR}/lib/cmake/rocdecode"
export ROCDECODE_COVERAGE_ROCDECODE_HOST_DIR="${INSTALL_DIR}/lib/cmake/rocdecode-host"
export ROCDECODE_COVERAGE_CMAKE_MODULE_PATH="${INSTALL_DIR}/share/rocdecode/cmake"
export ROCDECODE_COVERAGE_MD5_DIR="${INSTALL_DIR}/share/rocdecode/md5"
export ROCDECODE_COVERAGE_SAMPLES_ROOT="${INSTALL_DIR}/share/rocdecode"

echo
echo "---------------------------------------------------------------"
echo "Configure (ENABLE_EXTENDED_TESTS=ON for the FFmpeg-based MD5-fidelity"
echo "tests; BUILD_TESTS=OFF - ctest's own add_subdirectory(test) is"
echo "unconditional and is what actually registers the add_test() cases;"
echo "BUILD_TESTS only gates installing extra standalone sample binaries to"
echo "share/rocdecode/bin, which this run doesn't need)"
echo "---------------------------------------------------------------"
cmake -S "${SRC_ROOT}" -B "${BUILD_DIR}" \
  -DROCM_PATH="${ROCM_PATH}" \
  -DCMAKE_BUILD_TYPE=Debug \
  -DENABLE_CODE_COVERAGE=ON \
  -DROCDECODE_ENABLE_HOST_DECODER=ON \
  -DENABLE_EXTENDED_TESTS=ON \
  -DCMAKE_INSTALL_PREFIX="${INSTALL_DIR}" \
  -DBUILD_TESTS=OFF \
  2>&1 | tee "${WORK}/configure.log"

echo
echo "[rocDecode] Build"
cmake --build "${BUILD_DIR}" -j"$(nproc)" 2>&1 | tee "${WORK}/build.log"

if [ ! -f "${BUILD_DIR}/lib/librocdecode.so" ]; then
  echo "ERROR: ${BUILD_DIR}/lib/librocdecode.so not found after build - aborting." >&2
  exit 1
fi
HAVE_HOST_LIB=0
if [ -f "${BUILD_DIR}/lib/librocdecode-host.so" ]; then
  HAVE_HOST_LIB=1
else
  echo "WARNING: ${BUILD_DIR}/lib/librocdecode-host.so not built - FFmpeg not found at configure" >&2
  echo "          time? The CPU backend will be entirely absent from this run's coverage." >&2
fi

echo
echo "[rocDecode] Install to local prefix (no sudo needed - not ROCM_PATH)"
cmake --install "${BUILD_DIR}" --prefix "${INSTALL_DIR}" 2>&1 | tail -5

if [ ! -f "${ROCDECODE_COVERAGE_ROCDECODE_DIR}/rocdecode-config.cmake" ]; then
  echo "ERROR: ${ROCDECODE_COVERAGE_ROCDECODE_DIR}/rocdecode-config.cmake not found after install." >&2
  exit 1
fi

echo
echo "---------------------------------------------------------------"
echo "ctest (videoDecodeRaw/rocdecDecode/Caps/negative-API/destroy-at-exit/"
echo "device-context matrix, + FFmpeg-based MD5-check tests)"
echo "---------------------------------------------------------------"
export LLVM_PROFILE_FILE="${PROFRAW_DIR}/ctest_%p.profraw"
# Scoped to rocm_sysdeps/lib ONLY - see the big comment block above for why
# ${ROCM_PATH}/lib itself must NOT also be on LD_LIBRARY_PATH here.
export LD_LIBRARY_PATH="${ROCM_PATH}/lib/rocm_sysdeps/lib"
( cd "${BUILD_DIR}" && ctest --output-on-failure 2>&1 | tee "${WORK}/ctest.log" ) || true

echo
echo "---------------------------------------------------------------"
echo "Functional coverage 1/2: capability matrix (live rocDecGetDecoderCaps()"
echo "query against the real GPU/driver on this box)"
echo "---------------------------------------------------------------"
CAPPROBE_BUILD="${WORK}/capability_probe_build"
mkdir -p "${CAPPROBE_BUILD}"
cmake -S "${SCRIPT_DIR}/capability_probe" -B "${CAPPROBE_BUILD}" \
  -DROCM_PATH="${ROCM_PATH}" \
  -Drocdecode_DIR="${ROCDECODE_COVERAGE_ROCDECODE_DIR}" \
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
echo "capturing stdout this time so every stream-level match/mismatch result"
echo "can be parsed, not just ctest's pass/fail for the whole run. Also"
echo "contributes additional profraw to the merge below."
echo "---------------------------------------------------------------"
MD5_DIR="${ROCDECODE_COVERAGE_MD5_DIR}"
MD5_LOG_ARGS=()
CONTROL_ARGS=()
if [ -d "${MD5_DIR}" ]; then
  # tag::bin_subdir::exe::extra_args::video_file::md5_file
  # bin_subdir is each test's own ${CMAKE_CURRENT_BINARY_DIR} suffix from
  # test/CMakeLists.txt (one independent nested build per codec for
  # videoDecode/videoDecodeAsync, one shared dir for videoDecodeMem).
  MD5_SAMPLES=(
    "videoDecode-HEVC::videoDecode-HEVC::videodecode::::AMD_driving_virtual_20-H265.mp4::AMD_driving_virtual_20-H265_yuv420.md5"
    "videoDecode-AVC::videoDecode-AVC::videodecode::::AMD_driving_virtual_20-H264.mp4::AMD_driving_virtual_20-H264_yuv420.md5"
    "videoDecode-AV1::videoDecode-AV1::videodecode::::AMD_driving_virtual_20-AV1.mp4::AMD_driving_virtual_20-AV1_yuv420.md5"
    "videoDecode-VP9::videoDecode-VP9::videodecode::::AMD_driving_virtual_20-VP9.ivf::AMD_driving_virtual_20-VP9_yuv420.md5"
    "videoDecodeMem-HEVC::videoDecodeMem::videodecodemem::::AMD_driving_virtual_20-H265.mp4::AMD_driving_virtual_20-H265_yuv420.md5"
    "videoDecodeAsync-sync-copy-HEVC::videoDecodeAsync-sync-copy-HEVC::videodecodeasync::-p sync-copy::AMD_driving_virtual_20-H265.mp4::AMD_driving_virtual_20-H265_yuv420.md5"
    "videoDecodeAsync-sync-copy-AVC::videoDecodeAsync-sync-copy-AVC::videodecodeasync::-p sync-copy::AMD_driving_virtual_20-H264.mp4::AMD_driving_virtual_20-H264_yuv420.md5"
    "videoDecodeAsync-sync-copy-AV1::videoDecodeAsync-sync-copy-AV1::videodecodeasync::-p sync-copy::AMD_driving_virtual_20-AV1.mp4::AMD_driving_virtual_20-AV1_yuv420.md5"
    "videoDecodeAsync-sync-copy-VP9::videoDecodeAsync-sync-copy-VP9::videodecodeasync::-p sync-copy::AMD_driving_virtual_20-VP9.ivf::AMD_driving_virtual_20-VP9_yuv420.md5"
    "videoDecodeAsync-no-copy-control::videoDecodeAsync-no-copy-control::videodecodeasync::-p no-copy -w lag:8 -dd 0::AMD_driving_virtual_20-H265.mp4::AMD_driving_virtual_20-H265_yuv420.md5"
  )
  for entry in "${MD5_SAMPLES[@]}"; do
    # bash's `read` IFS splits on individual characters, not the literal
    # 2-char substring "::" - so first turn each "::" into a single "|" and
    # split on that instead. extra_args can safely contain one bare ":"
    # (e.g. "lag:8" in the control case below) without being misread as a
    # field separator, since that never forms a real "::" pair.
    IFS='|' read -r tag bin_subdir exe extra_args video_file md5_file <<< "${entry//::/|}"
    BIN="${BUILD_DIR}/test/${bin_subdir}/${exe}"
    LOG="${WORK}/md5_${tag}.log"
    if [ -x "${BIN}" ]; then
      export LLVM_PROFILE_FILE="${PROFRAW_DIR}/md5fid_${tag}_%p.profraw"
      # shellcheck disable=SC2086
      "${BIN}" -i "${VIDEO_DIR}/${video_file}" ${extra_args} -md5_check "${MD5_DIR}/${md5_file}" > "${LOG}" 2>&1 || \
        echo "  (${tag} -md5_check: non-zero exit - see ${LOG})"
      MD5_LOG_ARGS+=(--log "${tag}=${LOG}")
    else
      echo "  NOTE: ${BIN} not found (FFmpeg/ENABLE_EXTENDED_TESTS not available at build time?) - skipping ${tag}."
    fi
  done
  CONTROL_ARGS=(--control videoDecodeAsync-no-copy-control)
else
  echo "NOTE: ${MD5_DIR} not found - skipping MD5 fidelity pass."
fi
python3 "${SCRIPT_DIR}/generate_functional_report.py" \
  "${MD5_LOG_ARGS[@]}" \
  "${CONTROL_ARGS[@]}" \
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

# Both librocdecode.so.1 (GPU/VA-API backend) and librocdecode-host.so.1 (CPU
# FFmpeg backend, when built) are profiled together via one -object per extra
# binary sharing the same -instr-profile, same as llvm-cov's own multi-binary
# support - gen_dashboard.py's BACKEND_SPLIT["rocdecode"] then splits this one
# merged report by source path (src/rocdecode-host/ vs everything else) for
# the CPU/GPU breakdown shown on the dashboard.
COV_OBJECTS=("${INSTALL_DIR}/lib/librocdecode.so.1")
if [ "${HAVE_HOST_LIB}" -eq 1 ] && [ -f "${INSTALL_DIR}/lib/librocdecode-host.so.1" ]; then
  COV_OBJECTS+=(-object "${INSTALL_DIR}/lib/librocdecode-host.so.1")
fi

echo
echo "llvm-cov report/export"
"${LLVM_COV}" report "${COV_OBJECTS[@]}" \
  -instr-profile="${WORK}/coverage.profdata" \
  -ignore-filename-regex='(test/|samples/)' \
  | tee "${WORK}/coverage_report.txt"

"${LLVM_COV}" export "${COV_OBJECTS[@]}" \
  -instr-profile="${WORK}/coverage.profdata" \
  -format=text -ignore-filename-regex='(test/|samples/)' \
  > "${WORK}/coverage.json"

"${LLVM_COV}" export "${COV_OBJECTS[@]}" \
  -instr-profile="${WORK}/coverage.profdata" \
  -format=lcov -ignore-filename-regex='(test/|samples/)' \
  > "${WORK}/coverage.lcov"

echo
echo "Writing summary -> ${REPORT_DIR}/"
python3 "${SCRIPT_DIR}/generate_report.py" \
  --json "${WORK}/coverage.json" \
  --title "rocDecode Code Coverage Report" \
  --strip-prefix "rocdecode/" \
  --strip-prefix "rocm-systems/projects/rocdecode/" \
  --out "${REPORT_DIR}/coverage.md"

cp "${WORK}/coverage.profdata" "${REPORT_DIR}/coverage.profdata" 2>/dev/null || true
cp "${WORK}/coverage.lcov" "${REPORT_DIR}/coverage.lcov" 2>/dev/null || true
cp "${WORK}/functional-coverage.md" "${REPORT_DIR}/functional-coverage.md" 2>/dev/null || true
cp "${WORK}/capability-matrix.md" "${REPORT_DIR}/capability-matrix.md" 2>/dev/null || true

echo
echo "================================================================="
echo "Done. Reports written under: ${REPORT_DIR}"
echo
echo "This run covers CODE COVERAGE (coverage.md, both the GPU/VA-API and CPU/"
echo "FFmpeg backends merged into one report) plus two FUNCTIONAL COVERAGE"
echo "reports (functional-coverage.md: GPU-vs-FFmpeg MD5 fidelity;"
echo "capability-matrix.md: live hardware codec/chroma/bit-depth support)."
echo "Raw ctest log: ${WORK}/ctest.log"
echo "================================================================="
