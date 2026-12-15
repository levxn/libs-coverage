#!/usr/bin/env bash
#
# Local-only runner for rocAL's "Jenkins gap" test suites: the ones a prior
# chat investigation confirmed are NOT wired into ctest at all, so the
# normal coverage/run_coverage.sh `ctest` pass never exercises them even
# though a real Jenkins/manual QA run does:
#
#   - tests/cpp_api/unit_tests/testAllScripts.sh   (the real, full ~103-op
#     augmentation matrix, both colorspaces - vs. ctest's single fixed
#     test_case=1/rocalCropResize invocation per unit_tests_{cpu,gpu,gray})
#   - tests/cpp_api/image_augmentation              (no add_test at all)
#   - tests/cpp_api/multiple_dataloaders_test       (no add_test at all)
#   - tests/cpp_api/video_tests' full reader_case/flag matrix (ctest only
#     registers 2 fixed invocations: video_tests_ffmpeg, video_tests_rocdecode)
#   - tests/python_api's standalone reader scripts: external_source_reader.py,
#     numpy_reader.py, prefetch_queue_depth/prefetch_queue_depth.py
#     (unit_tests.sh only ever invokes unit_test.py + image_comparison.py)
#
# Deliberately NOT included here (see chat for why - different cost/risk
# class, not just "not wired into ctest"):
#   - tests/cpp_api/audio_tests  - rocAL was built with AUDIO_SUPPORT=FALSE
#     (libsndfile1-dev missing, confirmed - RPP itself has audio kernels,
#     VX_EXT_RPP_AUDIO_SUPPORT=1). Needs a full librocal.so rebuild with
#     -DROCAL_AUDIO, a separate effort, not just a new invocation.
#   - tests/cpp_api/dataloader   - its add_test is commented out as
#     "non-functional with database", AND no CIFAR-10 dataset exists
#     anywhere under ROCAL_DATA_PATH on this box.
#   - tests/cpp_api/external_source AND tests/python_api/external_source_reader.py
#     - CONFIRMED BROKEN this session, both drivers of the same rocAL
#     external-source feature: running the C++ test with the exact
#     README-documented usage against our reused CPU install deadlocks (4
#     threads parked on futex_wait_queue) right after "Processing Batch:
#     0", never returning from its first rocalRun(); the Python reader
#     (same feature via fn.external_source) hangs the same way, spinning up
#     200+ parked threads and never progressing past loading vx_rpp
#     kernels. This reproduced with correct, source-verified args/CLI, so it
#     looks like a real, pre-existing bug in rocAL's external-source feature
#     itself, independent of coverage instrumentation or which driver calls
#     it. Skipped rather than debugged further (see chat) - flagged here the
#     same way dataloader is: attempted, confirmed non-functional, excluded.
#   - tests/python_api/prefetch_queue_depth/prefetch_queue_depth.py - does
#     NOT crash, but confirmed this session to be an open-ended throughput
#     benchmark (`for _ in range(0,10): for _ in imageIterator: time.sleep(1)`)
#     that ran 180+ real seconds without completing even one of its 10
#     benchmark epochs. Not worth including: (a) its real runtime is
#     unbounded/unknown, and (b) LLVM's coverage profiler only flushes
#     .profraw on normal process exit, so force-killing it on a timeout
#     would contribute zero coverage anyway. Skipped, same as the two items
#     above.
#
# Deliberately reuses an EXISTING, already coverage-built+installed rocAL
# backend rather than rebuilding librocal.so - point INSTALL_DIR_CPU /
# INSTALL_DIR_HIP at a coverage/work/<ts>/install-<backend> dir already
# produced by a prior coverage/run_coverage.sh run. This script's own new
# .profraw get merged with that same backend's original profraw-<backend>/
# (also pointed at via PROFRAW_DIR_CPU/HIP) into one combined
# coverage-<backend>-jenkins.{lcov,md,profdata} - the plain
# coverage-<backend>.{lcov,md,profdata} from the original run is left
# untouched, so the dashboard can show both numbers side by side.
#
# Usage: ./coverage/run_coverage_jenkins_gaps.sh [cpu|hip|both]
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

# No GPU_TARGETS dependency here either (see run_coverage.sh's note).
source "${SCRIPT_DIR}/../common/detect-rocm-path.sh"
if [ -z "${ROCAL_DATA_PATH:-}" ]; then
  echo "FATAL: ROCAL_DATA_PATH is not set - point it at a MIVisionX-data checkout." >&2
  exit 1
fi
export ROCAL_DATA_PATH

# This script deliberately reuses an EXISTING coverage/run_coverage.sh
# install+profraw dir rather than rebuilding librocal.so (see header
# comment above). INSTALL_DIR_<BACKEND>/PROFRAW_DIR_<BACKEND> can be set
# explicitly; otherwise default to the most recently modified
# output/rocal/work/*/install-<backend> / profraw-<backend> this box has
# already produced - there is no portable "correct" default otherwise.
_latest_dir() {
  # $1 = glob under ${OUT_ROOT}/work/*/<name>
  ls -1dt ${OUT_ROOT}/work/*/"$1" 2>/dev/null | head -1 || true
}
: "${INSTALL_DIR_CPU:=$(_latest_dir install-cpu)}"
: "${INSTALL_DIR_HIP:=$(_latest_dir install-hip)}"
: "${PROFRAW_DIR_CPU:=$(_latest_dir profraw-cpu)}"
: "${PROFRAW_DIR_HIP:=$(_latest_dir profraw-hip)}"
if [ -z "${INSTALL_DIR_CPU}" ] && [ -z "${INSTALL_DIR_HIP}" ]; then
  echo "FATAL: no prior output/rocal/work/*/install-{cpu,hip} dir found, and" >&2
  echo "       INSTALL_DIR_CPU/INSTALL_DIR_HIP were not set explicitly." >&2
  echo "       Run coverage/rocal/run_coverage.sh first, or set these manually." >&2
  exit 1
fi

LLVM_BIN="${ROCM_PATH}/lib/llvm/bin"
LLVM_PROFDATA="${LLVM_BIN}/llvm-profdata"
LLVM_COV="${LLVM_BIN}/llvm-cov"

if [ ! -x "${LLVM_PROFDATA}" ] || [ ! -x "${LLVM_COV}" ]; then
  echo "ERROR: llvm-profdata / llvm-cov not found under ${LLVM_BIN}" >&2
  exit 1
fi

TS="$(date +%Y%m%d_%H%M%S)"
WORK="${OUT_ROOT}/work/jenkins_${TS}"
REPORT_DIR="${OUT_ROOT}/report"
mkdir -p "${WORK}" "${REPORT_DIR}"

echo "== rocAL Jenkins-gap coverage run ${TS} =="
echo "   WORK dir: ${WORK}"

requested="${1:-both}"
case "${requested}" in
  cpu)  BACKENDS=(CPU) ;;
  hip)  BACKENDS=(HIP) ;;
  both) BACKENDS=(CPU HIP) ;;
  *) echo "ERROR: usage: $0 [cpu|hip|both]" >&2; exit 1 ;;
esac

NUMPY_DATA="${ROCAL_DATA_PATH}/rocal_data/numpy"
VIDEO_LABELLED="${ROCAL_DATA_PATH}/rocal_data/video_and_sequence_samples/labelled_videos"
VIDEO_LABELLED_ONE_FOLDER="${VIDEO_LABELLED}/0"
VIDEO_SEQUENCE="${ROCAL_DATA_PATH}/rocal_data/video_and_sequence_samples/sequence"
VIDEO_FRAMENUM="${ROCAL_DATA_PATH}/rocal_data/video_and_sequence_samples/test_frame/test_frame_num.mp4"
VIDEO_TIMESTAMPS="${ROCAL_DATA_PATH}/rocal_data/video_and_sequence_samples/test_timestamps/test_timestamps.mp4"

run_backend() {
  local BACKEND="$1"
  local backend_lc
  backend_lc="$(echo "${BACKEND}" | tr '[:upper:]' '[:lower:]')"
  local INSTALL_DIR PROFRAW_DIR_ORIG
  if [ "${BACKEND}" = "CPU" ]; then
    INSTALL_DIR="${INSTALL_DIR_CPU}"
    PROFRAW_DIR_ORIG="${PROFRAW_DIR_CPU}"
  else
    INSTALL_DIR="${INSTALL_DIR_HIP}"
    PROFRAW_DIR_ORIG="${PROFRAW_DIR_HIP}"
  fi
  local DEVICE_ARG=0
  [ "${BACKEND}" = "HIP" ] && DEVICE_ARG=1

  if [ ! -f "${INSTALL_DIR}/lib/librocal.so" ]; then
    echo "ERROR: ${INSTALL_DIR}/lib/librocal.so not found - set INSTALL_DIR_${BACKEND} to a real install-${backend_lc} dir." >&2
    return 1
  fi
  if [ ! -d "${PROFRAW_DIR_ORIG}" ]; then
    echo "WARNING: ${PROFRAW_DIR_ORIG} not found - the merged report will only contain this script's new profraw, not the original ctest's." >&2
  fi

  local NEW_PROFRAW_DIR="${WORK}/profraw-${backend_lc}"
  mkdir -p "${NEW_PROFRAW_DIR}"
  export LD_LIBRARY_PATH="${INSTALL_DIR}/lib:${ROCM_PATH}/lib:${LD_LIBRARY_PATH:-}"

  build_test() {
    # $1 = dir name under tests/cpp_api -> builds + echoes path to the binary
    #
    # Each tests/cpp_api/*/CMakeLists.txt reads ENV{ROCM_PATH} (falling back
    # to the -DROCM_PATH cache var, then /opt/rocm) to pick BOTH the AMD
    # Clang compiler under ${ROCM_PATH}/lib/llvm/bin AND the rocal
    # include/lib dirs under ${ROCM_PATH}/{include,lib} - it does not
    # cleanly separate "which toolchain" from "which rocal install" (only
    # video_tests.cpp/image_augmentation have a CMAKE_INSTALL_PREFIX
    # fallback; external_source/multiple_dataloaders_test do not). So to
    # link against our already-instrumented, already-built install dir
    # while still finding the real amdclang++, we unset ENV ROCM_PATH for
    # this one cmake invocation and instead pass ROCM_PATH=<install dir> as
    # a plain -D cache var (so include_directories/link_directories resolve
    # to the install), plus explicit compiler paths pointing at the real
    # toolchain (so configure doesn't go looking for a compiler inside the
    # install dir, which has none).
    local name="$1"
    local src="${SRC_ROOT}/tests/cpp_api/${name}"
    local build="${WORK}/build-${name}-${backend_lc}"
    mkdir -p "${build}"
    {
      env -u ROCM_PATH cmake -S "${src}" -B "${build}" \
        -DROCM_PATH="${INSTALL_DIR}" \
        -DCMAKE_C_COMPILER="${ROCM_PATH}/lib/llvm/bin/amdclang" \
        -DCMAKE_CXX_COMPILER="${ROCM_PATH}/lib/llvm/bin/amdclang++" \
        -DCMAKE_CXX_FLAGS="-I${ROCM_PATH}/include" \
        -DCMAKE_EXE_LINKER_FLAGS="-L${ROCM_PATH}/lib -Wl,-rpath,${INSTALL_DIR}/lib"
      cmake --build "${build}" -j"$(nproc)"
    } >"${WORK}/build-${name}-${backend_lc}.log" 2>&1
    echo "${build}/${name}"
  }

  echo
  echo "---------------------------------------------------------------"
  echo "[${BACKEND} Jenkins-gap 1/5] testAllScripts.sh (full ~103-op matrix, both colorspaces)"
  echo "---------------------------------------------------------------"
  export LLVM_PROFILE_FILE="${NEW_PROFRAW_DIR}/testAllScripts_%p.profraw"
  (
    cd "${SRC_ROOT}/tests/cpp_api/unit_tests"
    # ROCAL_INSTALL_PREFIX: picked up by this repo's own (locally patched)
    # testAllScripts.sh, which passes it through as -DCMAKE_INSTALL_PREFIX
    # so its self-built unit_tests binary links against our reused,
    # already-instrumented install instead of the system ROCm layout.
    # ROCM_PATH is left at the real toolchain path here (unlike the
    # build_test() helper below) so unit_tests/CMakeLists.txt's own
    # amdclang++/half.hpp discovery keeps working unmodified.
    ROCAL_INSTALL_PREFIX="${INSTALL_DIR}" bash testAllScripts.sh "${DEVICE_ARG}" 2
  ) >"${WORK}/testAllScripts-${backend_lc}.log" 2>&1 || echo "NOTE: testAllScripts.sh reported an issue (see testAllScripts-${backend_lc}.log)" >&2
  find "${SRC_ROOT}/tests/cpp_api/unit_tests" -maxdepth 1 -iname 'rocal_unittest_output_folder_*' -exec mv {} "${WORK}/" \; 2>/dev/null || true

  echo
  echo "---------------------------------------------------------------"
  echo "[${BACKEND}] SKIPPING external_source - confirmed broken this session"
  echo "  (deadlocks on its first rocalRun() with README-documented usage;"
  echo "   see the top-of-file comment in this script for details)."
  echo "---------------------------------------------------------------"

  echo
  echo "---------------------------------------------------------------"
  echo "[${BACKEND} Jenkins-gap 2/5] image_augmentation (AMD-tinyDataSet, 416x416)"
  echo "---------------------------------------------------------------"
  # NOTE: image_augmentation.cpp's processing_device CLI arg defaults to 1
  # (GPU) when omitted - confirmed via smoke-test that calling it without
  # an explicit device arg against the CPU-only install still "succeeds" on
  # GPU, because the OpenVX vx_rpp kernel library loaded at runtime is the
  # system-wide (HIP-capable) MIVisionX install, independent of rocAL's own
  # BACKEND=CPU/HIP build flag. Always pass DEVICE_ARG explicitly so the
  # CPU-install pass genuinely exercises rocAL's CPU code paths, matching
  # every other program in this script.
  IMG_AUG_BIN="$(build_test image_augmentation)"
  export LLVM_PROFILE_FILE="${NEW_PROFRAW_DIR}/image_augmentation_%p.profraw"
  ( cd "$(dirname "${IMG_AUG_BIN}")" && "${IMG_AUG_BIN}" "${INSTALL_DIR}/share/rocal/test/data/images/AMD-tinyDataSet" "${DEVICE_ARG}" ) \
    >"${WORK}/image_augmentation-${backend_lc}.log" 2>&1 || echo "NOTE: image_augmentation reported an issue (see image_augmentation-${backend_lc}.log)" >&2

  echo
  echo "---------------------------------------------------------------"
  echo "[${BACKEND} Jenkins-gap 3/5] multiple_dataloaders_test (numpy dataset)"
  echo "---------------------------------------------------------------"
  MDL_BIN="$(build_test multiple_dataloaders_test)"
  export LLVM_PROFILE_FILE="${NEW_PROFRAW_DIR}/multiple_dataloaders_%p.profraw"
  ( cd "$(dirname "${MDL_BIN}")" && "${MDL_BIN}" "${NUMPY_DATA}" "${WORK}/multiple_dataloaders_out_${backend_lc}" "${DEVICE_ARG}" 0 ) \
    >"${WORK}/multiple_dataloaders-${backend_lc}.log" 2>&1 || echo "NOTE: multiple_dataloaders_test reported an issue (see multiple_dataloaders-${backend_lc}.log)" >&2

  echo
  echo "---------------------------------------------------------------"
  echo "[${BACKEND} Jenkins-gap 4/5] video_tests full reader_case/flag matrix"
  echo "---------------------------------------------------------------"
  # librocal_video_plugin.so is a separate runtime plugin (FFmpeg, +rocDecode
  # for HIP) that librocal.so dlopen()s - it's not guaranteed to already be
  # in every reused install (confirmed this session: the CPU install from
  # 20261211_081941 never got one, because FFmpeg wasn't detected during
  # that particular configure run, even though it's present on this box).
  # Self-heal by building+installing it standalone against whichever install
  # we're using, rather than failing the whole video_tests section.
  if [ ! -e "${INSTALL_DIR}/lib/librocal_video_plugin.so" ]; then
    echo "  librocal_video_plugin.so missing from ${INSTALL_DIR}/lib - building it standalone..."
    VIDEO_PLUGIN_BUILD="${WORK}/build-video_plugin-${backend_lc}"
    mkdir -p "${VIDEO_PLUGIN_BUILD}"
    {
      cmake -S "${SRC_ROOT}/plugins/video" -B "${VIDEO_PLUGIN_BUILD}" \
        -DROCM_PATH="${ROCM_PATH}" -DCMAKE_INSTALL_PREFIX="${INSTALL_DIR}"
      cmake --build "${VIDEO_PLUGIN_BUILD}" -j"$(nproc)"
      cmake --install "${VIDEO_PLUGIN_BUILD}"
    } >"${WORK}/build-video_plugin-${backend_lc}.log" 2>&1 \
      || echo "WARNING: failed to build rocal_video_plugin for ${BACKEND} - video_tests below will likely fail to add augmentation nodes (see build-video_plugin-${backend_lc}.log)" >&2
  fi
  VIDEO_BIN="$(build_test video_tests)"
  export LLVM_PROFILE_FILE="${NEW_PROFRAW_DIR}/video_tests_%p.profraw"
  run_video() {
    # name source_path reader_case decoder_type batch seq_len step stride rgb save shuffle rw rh framenum metadata framenumber timestamps rearrange
    local vname="$1"; shift
    ( cd "$(dirname "${VIDEO_BIN}")" && "${VIDEO_BIN}" "$@" ) \
      >"${WORK}/video_${vname}-${backend_lc}.log" 2>&1 \
      || echo "NOTE: video_tests[${vname}] reported an issue (see video_${vname}-${backend_lc}.log)" >&2
  }
  # 1 - labelled videos (testScript.sh default args, reader_case 1)
  run_video labelled_videos "${VIDEO_LABELLED}" 1 "${DEVICE_ARG}" 0 1 3 3 1 1 1 0 1280 720 1 0 0 0 0
  # 2 - one labelled folder only
  run_video labelled_folder "${VIDEO_LABELLED_ONE_FOLDER}" 1 "${DEVICE_ARG}" 0 1 3 3 1 1 1 0 1280 720 1 0 0 0 0
  # 3 - sequence folder / sequence reader
  run_video sequence_reader "${VIDEO_SEQUENCE}" 3 "${DEVICE_ARG}" 1 3 3 1 1 1 1 0 1280 720 1 0 0 0 0
  # 4 - sequence reader, batch 6
  run_video sequence_batch6 "${VIDEO_SEQUENCE}" 3 "${DEVICE_ARG}" 1 6 3 1 1 1 1 0 1280 720 1 0 0 0 0
  # 5 - metadata enabled
  run_video metadata "${VIDEO_LABELLED}" 1 "${DEVICE_ARG}" 0 1 3 3 1 1 1 0 1280 720 1 1 0 0 0
  # 6 - frame numbers enabled (text-file input with frame numbers)
  run_video frame_numbers "${VIDEO_FRAMENUM}" 1 "${DEVICE_ARG}" 0 1 3 3 1 1 1 0 1280 720 1 0 1 0 0
  # 7 - timestamps enabled
  run_video timestamps "${VIDEO_TIMESTAMPS}" 1 "${DEVICE_ARG}" 0 1 3 3 1 1 1 0 1280 720 1 0 0 1 0
  # 8 - reader case 5
  run_video reader_case5 "${VIDEO_LABELLED}" 5 "${DEVICE_ARG}" 0 1 3 3 1 1 1 0 1280 720 1 0 0 0 0
  # 9 - reader case 6
  run_video reader_case6 "${VIDEO_LABELLED}" 6 "${DEVICE_ARG}" 0 1 3 3 1 1 1 0 1280 720 1 0 0 0 0
  if [ "${BACKEND}" = "HIP" ]; then
    # 10 - GPU resize with hardware decode (reader_case 2 = VideoReaderResize, decoder_type 1 = rocDecode)
    run_video gpu_resize_hwdecode "${VIDEO_LABELLED}" 2 1 1 1 3 3 1 1 1 0 1280 720 1 0 0 0 0
    # 11 - hardware decode (reader_case 1, decoder_type 1)
    run_video hwdecode "${VIDEO_LABELLED}" 1 1 1 1 3 3 1 1 1 0 1280 720 1 0 0 0 0
  fi

  echo
  echo "---------------------------------------------------------------"
  echo "[${BACKEND} Jenkins-gap 5/5] Standalone Python readers (numpy)"
  echo "  SKIPPING external_source_reader.py (confirmed broken - same"
  echo "  deadlock as the C++ external_source) and prefetch_queue_depth.py"
  echo "  (confirmed open-ended/unbounded benchmark loop). See the"
  echo "  top-of-file comment in this script for details."
  echo "---------------------------------------------------------------"
  export PYTHONPATH="${INSTALL_DIR}/lib:${PYTHONPATH:-}"
  export LLVM_PROFILE_FILE="${NEW_PROFRAW_DIR}/python_readers_%p.profraw"
  # LD_PRELOAD: confirmed needed on the HIP install this session - without
  # it, Python dlopen()ing rocal_pybind.so (which transitively pulls in
  # librocal.so.2, HIP runtime, etc.) fails with "cannot allocate memory in
  # static TLS block" because by the time Python lazily dlopen()s it,
  # glibc's static TLS surplus is already exhausted by earlier-loaded
  # libraries. Preloading librocal.so up front reserves its TLS first and
  # avoids this. Harmless no-op on the CPU install (smoke-tested working
  # fine either way there).
  export LD_PRELOAD="${INSTALL_DIR}/lib/librocal.so"
  (
    cd "${SRC_ROOT}/tests/python_api"
    python3 numpy_reader.py --image-dataset-path "${NUMPY_DATA}" --reader-type numpy --batch-size 2 $( [ "${BACKEND}" = "HIP" ] && echo "--rocal-gpu" )
  ) >"${WORK}/python_readers-${backend_lc}.log" 2>&1 || echo "NOTE: Python readers reported an issue (see python_readers-${backend_lc}.log)" >&2
  unset LD_PRELOAD

  echo
  echo "[${BACKEND}] Merge NEW profraw with ORIGINAL ctest profraw -> coverage-${backend_lc}-jenkins.profdata"
  : > "${WORK}/profraw_list_${backend_lc}_jenkins.txt"
  find "${NEW_PROFRAW_DIR}" -name '*.profraw' -type f >> "${WORK}/profraw_list_${backend_lc}_jenkins.txt"
  if [ -d "${PROFRAW_DIR_ORIG}" ]; then
    find "${PROFRAW_DIR_ORIG}" -name '*.profraw' -type f >> "${WORK}/profraw_list_${backend_lc}_jenkins.txt"
  fi
  local n
  n=$(wc -l < "${WORK}/profraw_list_${backend_lc}_jenkins.txt")
  echo "  ${n} profraw files found (new + original combined)"
  if [ "${n}" -eq 0 ]; then
    echo "WARNING: no profraw files for ${BACKEND} - skipping report." >&2
    return 1
  fi
  "${LLVM_PROFDATA}" merge -sparse --failure-mode=all \
    -f "${WORK}/profraw_list_${backend_lc}_jenkins.txt" \
    -o "${WORK}/coverage-${backend_lc}-jenkins.profdata"

  echo "[${BACKEND}] llvm-cov report/export"
  local COV_OBJECTS=("${INSTALL_DIR}/lib/librocal.so")
  local PYBIND_SO
  PYBIND_SO="$(find "${INSTALL_DIR}/lib" -iname 'rocal_pybind*.so' 2>/dev/null | head -1 || true)"
  [ -n "${PYBIND_SO}" ] && COV_OBJECTS+=(-object "${PYBIND_SO}")

  "${LLVM_COV}" report "${COV_OBJECTS[@]}" \
    -instr-profile="${WORK}/coverage-${backend_lc}-jenkins.profdata" \
    -ignore-filename-regex='(test|conformance)' \
    | tee "${WORK}/coverage_report-${backend_lc}-jenkins.txt"

  "${LLVM_COV}" export "${COV_OBJECTS[@]}" \
    -instr-profile="${WORK}/coverage-${backend_lc}-jenkins.profdata" \
    -format=text -ignore-filename-regex='(test|conformance)' \
    > "${WORK}/coverage-${backend_lc}-jenkins.json"

  "${LLVM_COV}" export "${COV_OBJECTS[@]}" \
    -instr-profile="${WORK}/coverage-${backend_lc}-jenkins.profdata" \
    -format=lcov -ignore-filename-regex='(test|conformance)' \
    > "${WORK}/coverage-${backend_lc}-jenkins.lcov"

  echo "[${BACKEND}] Writing summary -> ${REPORT_DIR}/coverage-${backend_lc}-jenkins.md"
  python3 "${SCRIPT_DIR}/generate_report.py" \
    --json "${WORK}/coverage-${backend_lc}-jenkins.json" \
    --title "rocAL Code Coverage Report (${BACKEND}, with Jenkins-equivalent suites)" \
    --strip-prefix "rocAL/" \
    --out "${REPORT_DIR}/coverage-${backend_lc}-jenkins.md"

  cp "${WORK}/coverage-${backend_lc}-jenkins.profdata" "${REPORT_DIR}/coverage-${backend_lc}-jenkins.profdata"
  cp "${WORK}/coverage-${backend_lc}-jenkins.lcov" "${REPORT_DIR}/coverage-${backend_lc}-jenkins.lcov"

  unset LD_LIBRARY_PATH LLVM_PROFILE_FILE PYTHONPATH
}

FAILED=()
for b in "${BACKENDS[@]}"; do
  if ! run_backend "${b}"; then
    FAILED+=("${b}")
  fi
done

echo
echo "================================================================="
echo "Done. Jenkins-gap reports written under: ${REPORT_DIR}"
echo "  coverage-{cpu,hip}-jenkins.{md,lcov,profdata}"
echo "These are ADDITIVE to (merged with) each backend's original ctest"
echo "profraw - they are not a replacement for coverage-{cpu,hip}.{lcov,md}."
if [ "${#FAILED[@]}" -gt 0 ]; then
  echo
  echo "WARNING: backend(s) with no report produced: ${FAILED[*]}"
fi
echo "================================================================="
