#!/usr/bin/env bash
#
# Local-only code+functional coverage runner for MIVisionX. Not committed,
# not pushed.
#
# Two halves, matching the exact recipe MIVisionX's own CI already defines
# across .github/workflows/conformance.yml (CPU) and conformance-hip.yml
# (HIP) - this project's CI is the ORIGINAL template the rocCV/rocPyDecode
# coverage tooling (elsewhere in this workspace) was modeled on, so nothing
# new had to be invented here; this script just ports both CI recipes to run
# locally, back to back, on this box's real GPU (gfx950).
#
#   PART 1 - CODE COVERAGE, run once per backend (run_code_coverage_backend
#   below mirrors build[-hip]-debug + baseline[-hip]/graph[-hip]/
#   data-objects[-hip]/image-ops[-hip]/vision-*[-hip]/pipelining[-hip]/
#   streaming[-hip]/api-tests[-hip]/gdf-tests[-hip]/vision-tests[-hip] +
#   coverage-summary[-hip] jobs):
#     CPU backend (-DGPU_SUPPORT=OFF): every suite runs with
#       AGO_DEFAULT_TARGET=CPU / --backend_type CPU only - there is no GPU
#       code path compiled into this build to exercise.
#     HIP backend (-DBACKEND=HIP -DGPU_TARGETS=gfx950): the HIP build
#       compiles and instruments BOTH the CPU HAF kernels and the real HIP
#       kernels, so conformance-hip.yml (and this script) runs every suite
#       TWICE - once with AGO_DEFAULT_TARGET/--backend_type/--hardware_mode
#       set to CPU and once set to GPU/HIP - to exercise both code paths
#       compiled into the one HIP binary. Both passes' profraw merge into one
#       coverage-hip.md/.lcov, same as CI's single coverage-summary-hip job.
#     Each backend pass:
#       1. configure+build (+CODE_COVERAGE=ON, Debug)
#       2. build the 16 openvx_api_tests/* binaries against that install
#          (HIP needs an extra -lamdhip64 on CMAKE_*_STANDARD_LIBRARIES -
#          see build_api_tests() - libopenvx.so's HIP backend has unresolved
#          HIP runtime symbols these standalone test CMake projects don't
#          otherwise pick up; found failing on a real run, same fix CI uses)
#       3. clone (once, shared) + build (per backend, same extra
#          STANDARD_LIBRARIES fix for HIP) the Khronos OpenVX CTS
#          (openvx_1.3.2)
#       4. run all 13 conformance filter-groups + api-tests + gdf-tests +
#          vision-tests (3 size sweeps), each with its own LLVM_PROFILE_FILE,
#          looped over both AGO targets for the HIP pass
#       5. merge .profraw -> llvm-profdata -> llvm-cov report/export
#          (text/json/lcov) against libopenvx.so + libvxu.so (+ libvx_rpp.so
#          tracked separately - see amd_rpp note below)
#       6. generate_report.py -> coverage-<backend>.md
#
#   PART 2 - FUNCTIONAL COVERAGE (mirrors the benchmark job's cross-impl
#   numerical-verification step only - no timing/speedup runs, since that's
#   not what "functional coverage" means in this effort). Runs once, against
#   the CPU backend install - functional coverage here cares about output
#   correctness (AMD OpenVX vs OpenCV), not which compute backend produced
#   it, so there is no need to redo this per-backend:
#     1. clone kiritigowda/openvx-mark (third-party repo - NOT part of this
#        repo; this is the one case in this whole effort where the
#        comparator/reference-impl lives outside the library being measured)
#     2. apt-get install libopencv-dev (one-time, needs sudo - you will be
#        prompted) so the parent CMake auto-includes opencv-mark/
#     3. build openvx-mark + opencv-mark against the CPU backend install from
#        part 1 (reused as-is - no need for CI's separate Release build here)
#     4. --dump-outputs sentinel-kernel dump on both binaries
#     5. scripts/cross_verify_outputs.py compares the two dumps
#     6. generate_functional_report.py -> functional-coverage.md
#
# Usage:
#   ./coverage/run_coverage.sh [cpu|hip|both]      (default: both)
#
# Required env (optional overrides):
#   ROCM_PATH      - ROCm install with clang/clang++/amdclang/amdclang++/
#                    llvm-profdata/llvm-cov (defaults to
#                    /home/lms/rocm/therock-10.3 on this box, same default used
#                    by rocAL/rocCV/rocPyDecode's coverage scripts)
#   GPU_TARGETS    - defaults to gfx950 (this box's GPU). CI builds a handful of
#                    runner-matched archs; a single-arch build is all a local
#                    coverage run on this device needs and keeps the HIP build
#                    fast.
#   RPP_INSTALL_DIR - optional; a prefix containing lib/cmake/rpp/rpp-config.cmake
#                    (what `coverage/rpp/run_coverage.sh` produces under
#                    output/rpp/work/<ts>/install). Auto-detected as the latest
#                    such run if unset. Needed so amd_openvx_extensions'
#                    find_package(rpp 3.1.0 QUIET) succeeds and amd_rpp/vx_rpp
#                    gets built - without it, vx_rpp is silently excluded and
#                    rocAL's FindMIVisionX.cmake then fails downstream (it
#                    requires libvx_rpp.so, not just libopenvx.so).
#
# This script does not push/commit anything. It builds, runs tests, and
# writes report files under coverage/report/ and coverage/work/. The one
# system-level side effect is `sudo apt-get install -y libopencv-dev` in
# part 2 (you will be prompted for that when it runs).

set -uo pipefail
# Deliberately not `-e`: most test-running steps below are "run the suite,
# keep going on failure" by design (mirrors CI's continue-on-error: true on
# almost every conformance/test job) - a crashing test category should not
# prevent the rest of the suite (and the coverage report) from running.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIBS_COVERAGE_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
SRC_ROOT="${SRC_ROOT:-${LIBS_COVERAGE_ROOT}/libs/MIVisionX}"
OUT_ROOT="${OUT_ROOT:-${LIBS_COVERAGE_ROOT}/output/mivisionx}"
if [[ ! -d "${SRC_ROOT}" ]]; then
  echo "FATAL: SRC_ROOT (${SRC_ROOT}) not found - run 'git submodule update --init libs/MIVisionX' first." >&2
  exit 1
fi
cd "${SRC_ROOT}"

source "${SCRIPT_DIR}/../common/detect-gpu-target.sh"
source "${SCRIPT_DIR}/../common/detect-rocm-path.sh"

LLVM_BIN="${ROCM_PATH}/lib/llvm/bin"
CLANG="${LLVM_BIN}/clang"
CLANGXX="${LLVM_BIN}/clang++"
AMDCLANG="${LLVM_BIN}/../../../bin/amdclang"
AMDCLANGXX="${LLVM_BIN}/../../../bin/amdclang++"
LLVM_PROFDATA="${LLVM_BIN}/llvm-profdata"
LLVM_COV="${LLVM_BIN}/llvm-cov"

for bin in "${CLANG}" "${CLANGXX}" "${LLVM_PROFDATA}" "${LLVM_COV}"; do
  if [ ! -x "${bin}" ]; then
    echo "ERROR: ${bin} not found/executable." >&2
    echo "       Set ROCM_PATH to a ROCm install that ships clang/clang++/llvm-profdata/llvm-cov." >&2
    exit 1
  fi
done

TS="$(date +%Y%m%d_%H%M%S)"
WORK="${OUT_ROOT}/work/${TS}"
REPORT_DIR="${OUT_ROOT}/report"
CTS_SRC_DIR="${WORK}/OpenVX-cts-src"
mkdir -p "${WORK}" "${REPORT_DIR}"

# RPP, for the amd_rpp / vx_rpp OpenVX extension (amd_openvx_extensions/CMakeLists.txt
# does `find_package(rpp 3.1.0 QUIET)`; without it finding a real install, amd_rpp is
# silently excluded from the build on BOTH backends - this is also what rocAL's
# FindMIVisionX.cmake needs later, since it treats VXRPP_LIBRARIES as REQUIRED, not
# optional). coverage/rpp/run_coverage.sh installs into output/rpp/work/<ts>/install
# (generating lib/cmake/rpp/rpp-config.cmake) - auto-detect the latest one unless an
# explicit RPP_INSTALL_DIR override is given.
if [ -z "${RPP_INSTALL_DIR:-}" ]; then
  RPP_INSTALL_DIR="$(find "${LIBS_COVERAGE_ROOT}/output/rpp/work" -mindepth 1 -maxdepth 1 -type d 2>/dev/null \
    | sort | tail -1)"
  [ -n "${RPP_INSTALL_DIR}" ] && RPP_INSTALL_DIR="${RPP_INSTALL_DIR}/install"
fi
RPP_CMAKE_ARGS=()
if [ -n "${RPP_INSTALL_DIR:-}" ] && [ -f "${RPP_INSTALL_DIR}/lib/cmake/rpp/rpp-config.cmake" ]; then
  RPP_CMAKE_ARGS=(-Drpp_DIR="${RPP_INSTALL_DIR}/lib/cmake/rpp")
  echo "Found RPP install: ${RPP_INSTALL_DIR} (amd_rpp/vx_rpp will be built)"
else
  echo "NOTE: no RPP install found (looked for a latest 'output/rpp/work/*/install' or" >&2
  echo "      \$RPP_INSTALL_DIR) - amd_rpp/vx_rpp extension will be excluded from this" >&2
  echo "      build, and rocAL's FindMIVisionX.cmake will then fail to find MIVisionX" >&2
  echo "      (it requires libvx_rpp.so). Run 'coverage/rpp/run_coverage.sh' first, or" >&2
  echo "      set RPP_INSTALL_DIR to an existing RPP install prefix, to fix this." >&2
fi

echo "== MIVisionX coverage run ${TS} =="
echo "   ROCM_PATH=${ROCM_PATH}"
echo "   RPP_INSTALL_DIR=${RPP_INSTALL_DIR:-<none - amd_rpp will be excluded>}"
echo "   work dir: ${WORK}"

NPROC="$(nproc)"

requested="${1:-both}"
case "${requested}" in
  cpu)  BACKENDS=(CPU) ;;
  hip)  BACKENDS=(HIP) ;;
  both) BACKENDS=(CPU HIP) ;;
  *) echo "ERROR: usage: $0 [cpu|hip|both]" >&2; exit 1 ;;
esac

# ===================================================================
# PART 1: CODE COVERAGE
# ===================================================================

clone_cts_once() {
  if [ ! -d "${CTS_SRC_DIR}" ]; then
    echo "-- cloning Khronos OpenVX CTS (openvx_1.3.2, shared across backends)"
    git clone --depth 1 -b openvx_1.3.2 https://github.com/KhronosGroup/OpenVX-cts.git "${CTS_SRC_DIR}" \
      2>&1 | tee "${WORK}/cts_clone.log"
  fi
}

run_code_coverage_backend() {
  local BACKEND="$1"        # CPU or HIP
  local backend_lc="$2"     # cpu or hip
  local IS_HIP="$3"         # 1 or 0

  local BUILD_DIR="${WORK}/build-${backend_lc}"
  local INSTALL_DIR="${WORK}/install-${backend_lc}"
  local PROFRAW_DIR="${WORK}/profraw-${backend_lc}"
  local API_TESTS_DIR="${WORK}/api_tests-${backend_lc}"
  local CTS_BUILD_DIR="${WORK}/OpenVX-cts-${backend_lc}/build"
  mkdir -p "${BUILD_DIR}" "${INSTALL_DIR}" "${PROFRAW_DIR}" "${API_TESTS_DIR}" "${CTS_BUILD_DIR}"

  # Record this backend's install dir for PART 2 (functional coverage always
  # uses the CPU one).
  if [ "${backend_lc}" = "cpu" ]; then
    echo "${INSTALL_DIR}" > "${WORK}/.cpu_install_dir"
  fi

  echo
  echo "================================================================="
  echo "PART 1 (${BACKEND}): CODE COVERAGE"
  echo "================================================================="

  echo
  echo "---------------------------------------------------------------"
  echo "[${BACKEND} 1/9] Configure + build AMD OpenVX (Debug + Coverage)"
  echo "---------------------------------------------------------------"
  local BACKEND_ARGS=(-DGPU_SUPPORT=OFF)
  if [ "${IS_HIP}" = "1" ]; then
    BACKEND_ARGS=(-DBACKEND=HIP -DGPU_TARGETS="${GPU_TARGETS}")
  fi
  cmake -S "${SRC_ROOT}" -B "${BUILD_DIR}" \
    -DROCM_PATH="${ROCM_PATH}" \
    "${BACKEND_ARGS[@]}" \
    "${RPP_CMAKE_ARGS[@]}" \
    -DCODE_COVERAGE=ON \
    -DCMAKE_BUILD_TYPE=Debug \
    -DCMAKE_C_COMPILER="${CLANG}" \
    -DCMAKE_CXX_COMPILER="${CLANGXX}" \
    -DCMAKE_INSTALL_PREFIX="${INSTALL_DIR}" \
    2>&1 | tee "${WORK}/configure-${backend_lc}.log"
  cmake --build "${BUILD_DIR}" --parallel "${NPROC}" 2>&1 | tee "${WORK}/build-${backend_lc}.log"
  cmake --install "${BUILD_DIR}" 2>&1 | tee "${WORK}/install-${backend_lc}.log"

  local LIBOPENVX
  LIBOPENVX="$(find "${INSTALL_DIR}" -iname 'libopenvx.so' | head -1 || true)"
  if [ -z "${LIBOPENVX}" ]; then
    echo "ERROR: libopenvx.so not found under ${INSTALL_DIR} after install - ${BACKEND} build failed." >&2
    return 1
  fi
  chmod +x "${INSTALL_DIR}/bin/runvx" 2>/dev/null || true

  echo
  echo "---------------------------------------------------------------"
  echo "[${BACKEND} 2/9] Build the 16 openvx_api_tests binaries"
  echo "---------------------------------------------------------------"
  # dir:executable - names don't map 1:1 (e.g. accumulate -> openvx_accum),
  # copied verbatim from conformance[-hip].yml's API_EXECUTABLES list.
  API_EXECUTABLES=(
    "canny:openvx_canny"
    "channel_extract:openvx_channel_extract"
    "color_convert:openvx_color_convert"
    "accumulate:openvx_accum"
    "graph:openvx_graph"
    "graph_api:openvx_graph_api"
    "tensor_api:openvx_tensor_api"
    "data_objects:openvx_data_objects_api"
    "user_kernel:openvx_user_kernel_api"
    "tensor_advanced:openvx_tensor_advanced_api"
    "threshold_query:openvx_threshold_query_api"
    "graph_import:openvx_graph_import_api"
    "vxu_api:openvx_vxu_api"
    "coverage_boost:openvx_coverage_boost"
    "vision_coverage:openvx_vision_coverage"
    "pipelining_api:openvx_pipelining_api"
  )
  # libopenvx.so (HIP backend) has unresolved HIP runtime symbols (e.g.
  # hipSetDevice) that must be satisfied by libamdhip64.so from this ROCm
  # install - these standalone per-test CMake projects only link `openvx`
  # and don't otherwise pick that up. Append it via *_STANDARD_LIBRARIES,
  # which lands at the END of the link line (after libopenvx) where
  # single-pass ld can resolve from it - found failing on a real HIP run,
  # same fix MIVisionX's own conformance-hip.yml CI uses.
  local HIP_LINK_ARGS=()
  if [ "${IS_HIP}" = "1" ]; then
    HIP_LINK_ARGS=(
      -DCMAKE_C_STANDARD_LIBRARIES="-L${ROCM_PATH}/lib -lamdhip64"
      -DCMAKE_CXX_STANDARD_LIBRARIES="-L${ROCM_PATH}/lib -lamdhip64"
    )
  fi
  : > "${WORK}/api_tests_build-${backend_lc}.log"
  for entry in "${API_EXECUTABLES[@]}"; do
    dir="${entry%%:*}"
    echo "-- building ${dir}"
    {
      cmake -S "tests/openvx_api_tests/${dir}" \
            -B "${API_TESTS_DIR}/${dir}" \
            -DROCM_PATH="${INSTALL_DIR}" \
            "${HIP_LINK_ARGS[@]}" \
        && cmake --build "${API_TESTS_DIR}/${dir}" --parallel "${NPROC}"
    } >> "${WORK}/api_tests_build-${backend_lc}.log" 2>&1 || echo "WARNING: ${dir} failed to build (see api_tests_build-${backend_lc}.log)" >&2
  done

  echo
  echo "---------------------------------------------------------------"
  echo "[${BACKEND} 3/9] Build the Khronos OpenVX CTS (openvx_1.3.2) against this install"
  echo "---------------------------------------------------------------"
  clone_cts_once
  cmake -S "${CTS_SRC_DIR}" -B "${CTS_BUILD_DIR}" \
    -DCMAKE_BUILD_TYPE=Debug \
    -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
    -DCMAKE_C_COMPILER="${CLANG}" \
    -DCMAKE_CXX_COMPILER="${CLANGXX}" \
    -DOPENVX_INCLUDES="${SRC_ROOT}/amd_openvx/openvx/include" \
    -DOPENVX_LIBRARIES="${INSTALL_DIR}/lib/libopenvx.so;${INSTALL_DIR}/lib/libvxu.so;pthread;dl;m;rt" \
    -DOPENVX_CONFORMANCE_VISION=ON \
    -DOPENVX_USE_PIPELINING=ON \
    -DOPENVX_USE_STREAMING=ON \
    "${HIP_LINK_ARGS[@]}" \
    $( [ "${IS_HIP}" = "1" ] && echo "-DCMAKE_EXE_LINKER_FLAGS=-Wl,-rpath-link,${ROCM_PATH}/lib" ) \
    2>&1 | tee "${WORK}/cts_configure-${backend_lc}.log"
  cmake --build "${CTS_BUILD_DIR}" --parallel "${NPROC}" 2>&1 | tee "${WORK}/cts_build-${backend_lc}.log"

  local VX_TEST_CONFORMANCE="${CTS_BUILD_DIR}/bin/vx_test_conformance"
  if [ ! -f "${VX_TEST_CONFORMANCE}" ]; then
    echo "ERROR: vx_test_conformance not found at ${VX_TEST_CONFORMANCE} - ${BACKEND} CTS build failed." >&2
    echo "       Conformance categories will be skipped; api-tests/gdf-tests/vision-tests still run." >&2
  fi
  chmod +x "${VX_TEST_CONFORMANCE}" 2>/dev/null || true

  echo
  echo "---------------------------------------------------------------"
  echo "[${BACKEND} 4/9] Run conformance categories (13 filter-groups)"
  echo "---------------------------------------------------------------"
  # CPU backend only has a CPU code path to exercise. The HIP backend
  # compiles+instruments BOTH the CPU HAF kernels and the real HIP kernels,
  # so (matching conformance-hip.yml) run every category on both AGO targets
  # to cover both code paths rather than understating HIP coverage by only
  # exercising GPU.
  local TARGETS=(CPU)
  [ "${IS_HIP}" = "1" ] && TARGETS=(CPU GPU)

  run_conformance() {
    local name="$1" filter="$2" timeout_s="$3"
    if [ ! -x "${VX_TEST_CONFORMANCE}" ]; then
      echo "-- skipping ${name} (no vx_test_conformance binary)"
      return
    fi
    for target in "${TARGETS[@]}"; do
      echo "-- ${name} (AGO_DEFAULT_TARGET=${target}, timeout ${timeout_s}s)"
      (
        cd "${CTS_BUILD_DIR}"
        export LD_LIBRARY_PATH="${INSTALL_DIR}/lib:${ROCM_PATH}/lib:${CTS_BUILD_DIR}/lib"
        export VX_TEST_DATA_PATH="${CTS_SRC_DIR}/test_data/"
        export HIP_VISIBLE_DEVICES=0
        export AGO_DEFAULT_TARGET="${target}"
        export LLVM_PROFILE_FILE="${PROFRAW_DIR}/${name}_${target}_%p.profraw"
        timeout "${timeout_s}" ./bin/vx_test_conformance --filter="${filter}"
      ) > "${WORK}/conformance_${name}_${target}-${backend_lc}.log" 2>&1
      echo "   -> ${WORK}/conformance_${name}_${target}-${backend_lc}.log (exit $?)"
    done
  }
  run_conformance baseline          "GraphBase.*:Logging.*:SmokeTestBase.*:SmokeTest.*:TargetBase.*:Target.*" 300
  run_conformance graph             "Graph.*:GraphCallback.*:GraphDelay.*:GraphROI.*:UserNode.*" 600
  run_conformance data_objects      "Scalar.*:Array.*:ObjectArray.*:Matrix.*:Convolution.*:Distribution.*:LUT.*:Histogram.*" 300
  run_conformance image_ops         "Image.*:vxCopyImagePatch.*:vxMapImagePatch.*:vxCreateImageFromChannel.*:vxCopyRemapPatch.*:vxMapRemapPatch.*" 600
  run_conformance vision_color      "ColorConvert.*:ChannelExtract.*:ChannelCombine.*:vxConvertDepth.*:vxuConvertDepth.*" 300
  run_conformance vision_filters    "Box3x3.*:Gaussian3x3.*:Median3x3.*:Dilate3x3.*:Erode3x3.*:Sobel3x3.*:Magnitude.*:Phase.*:NonLinearFilter.*:Convolve.*:EqualizeHistogram.*" 600
  run_conformance vision_arithmetic "vxAddSub.*:vxuAddSub.*:vxMultiply.*:vxuMultiply.*:vxBinOp8u.*:vxuBinOp8u.*:vxBinOp16s.*:vxuBinOp16s.*:vxBinOp1u.*:vxuBinOp1u.*:vxNot.*:vxuNot.*:WeightedAverage.*:Threshold.*" 600
  run_conformance vision_geometric  "Scale.*:WarpAffine.*:WarpPerspective.*:Remap.*:HalfScaleGaussian.*" 600
  run_conformance vision_features   "HarrisCorners.*:FastCorners.*:vxCanny.*:vxuCanny.*" 600
  run_conformance vision_statistics "MeanStdDev.*:MinMaxLoc.*:Integral.*" 300
  run_conformance vision_pyramid    "GaussianPyramid.*:LaplacianPyramid.*:LaplacianReconstruct.*:OptFlowPyrLK.*" 300
  run_conformance pipelining        "GraphPipeline.*" 1800
  run_conformance streaming         "GraphStreaming.*" 900

  echo
  echo "---------------------------------------------------------------"
  echo "[${BACKEND} 5/9] Run API tests (16 binaries)"
  echo "---------------------------------------------------------------"
  FAILED_API_TESTS=()
  for target in "${TARGETS[@]}"; do
    export LD_LIBRARY_PATH="${INSTALL_DIR}/lib:${ROCM_PATH}/lib"
    export HIP_VISIBLE_DEVICES=0
    export AGO_DEFAULT_TARGET="${target}"
    export LLVM_PROFILE_FILE="${PROFRAW_DIR}/api_${target}_%p.profraw"
    : >> "${WORK}/api_tests_run-${backend_lc}.log"
    for entry in "${API_EXECUTABLES[@]}"; do
      dir="${entry%%:*}"
      exe="${entry##*:}"
      exe_path="${API_TESTS_DIR}/${dir}/${exe}"
      if [ ! -x "${exe_path}" ]; then
        echo "-- ${exe} (target=${target}): not built, skipping" | tee -a "${WORK}/api_tests_run-${backend_lc}.log"
        FAILED_API_TESTS+=("${exe}[${target}] (not built)")
        continue
      fi
      echo "-- running ${exe} (target=${target})"
      if ! "${exe_path}" >> "${WORK}/api_tests_run-${backend_lc}.log" 2>&1; then
        FAILED_API_TESTS+=("${exe}[${target}]")
      fi
    done
  done
  if [ ${#FAILED_API_TESTS[@]} -ne 0 ]; then
    echo "NOTE: API tests with issues: ${FAILED_API_TESTS[*]} (see api_tests_run-${backend_lc}.log)" >&2
  fi

  echo
  echo "---------------------------------------------------------------"
  echo "[${BACKEND} 6/9] Run GDF tests"
  echo "---------------------------------------------------------------"
  (
    export LD_LIBRARY_PATH="${INSTALL_DIR}/lib:${ROCM_PATH}/lib"
    export HIP_VISIBLE_DEVICES=0
    export LLVM_PROFILE_FILE="${PROFRAW_DIR}/gdf_%p.profraw"
    # runOpenVX.py sets runvx -affinity from --backend_type (CPU->CPU,
    # HIP->GPU), so no AGO_DEFAULT_TARGET override is needed here.
    python3 tests/amd_openvx_gdfs/runOpenVX.py \
      --runvx_directory "${INSTALL_DIR}/bin" \
      --num_frames 10 \
      --backend_type CPU \
      --hidden no
    if [ "${IS_HIP}" = "1" ]; then
      python3 tests/amd_openvx_gdfs/runOpenVX.py \
        --runvx_directory "${INSTALL_DIR}/bin" \
        --num_frames 10 \
        --backend_type HIP \
        --hidden no
    fi
  ) > "${WORK}/gdf_tests-${backend_lc}.log" 2>&1 || echo "NOTE: gdf-tests reported an issue (see gdf_tests-${backend_lc}.log)" >&2

  echo
  echo "---------------------------------------------------------------"
  echo "[${BACKEND} 7/9] Run vision node tests (3 size sweeps)"
  echo "---------------------------------------------------------------"
  (
    export LD_LIBRARY_PATH="${INSTALL_DIR}/lib:${ROCM_PATH}/lib"
    export HIP_VISIBLE_DEVICES=0
    export LLVM_PROFILE_FILE="${PROFRAW_DIR}/vision_%p.profraw"
    run_vision() {
      local hw="$1" be="$2"; shift 2
      python3 tests/vision_tests/runVisionTests.py \
        --runvx_directory "${INSTALL_DIR}/bin" --hardware_mode "${hw}" --backend_type "${be}" --num_frames 10 "$@"
    }
    run_vision CPU CPU
    run_vision CPU CPU --width 5 --height 3
    run_vision CPU CPU --width 10 --height 10
    if [ "${IS_HIP}" = "1" ]; then
      run_vision GPU HIP
      run_vision GPU HIP --width 5 --height 3
      run_vision GPU HIP --width 10 --height 10
    fi
  ) > "${WORK}/vision_tests-${backend_lc}.log" 2>&1 || echo "NOTE: vision-tests reported an issue (see vision_tests-${backend_lc}.log)" >&2

  echo
  echo "---------------------------------------------------------------"
  echo "[${BACKEND} 8/9] Merge profraw, generate llvm-cov report/export"
  echo "---------------------------------------------------------------"
  find "${PROFRAW_DIR}" -name '*.profraw' -type f > "${WORK}/profraw_list-${backend_lc}.txt"
  local N
  N="$(wc -l < "${WORK}/profraw_list-${backend_lc}.txt")"
  echo "  ${N} profraw files found"
  if [ "${N}" -eq 0 ]; then
    echo "ERROR: no profraw files produced for ${BACKEND} - nothing ran, or the build wasn't instrumented." >&2
    return 1
  fi
  "${LLVM_PROFDATA}" merge -sparse --failure-mode=all \
    -f "${WORK}/profraw_list-${backend_lc}.txt" \
    -o "${WORK}/coverage-${backend_lc}.profdata"

  # libvx_rpp.so is tracked SEPARATELY from the main report (see 9b below):
  # none of the test suites this script runs exercise any RPP-extension
  # kernel (that needs tests/vx_rpp_tests, which neither this script nor
  # MIVisionX's own CI runs), so its near-0% drags the headline number down
  # for a "no coverage here yet" reason rather than a real gap in what IS
  # being tested - same reasoning as the CPU pass, now applied to HIP too.
  local COV_OBJECTS=("${LIBOPENVX}")
  local LIBVXU
  LIBVXU="$(find "${INSTALL_DIR}" -iname 'libvxu.so' | head -1 || true)"
  [ -n "${LIBVXU}" ] && COV_OBJECTS+=(-object "${LIBVXU}")
  local LIBVXRPP
  LIBVXRPP="$(find "${INSTALL_DIR}" -iname 'libvx_rpp.so' | head -1 || true)"
  echo "  coverage objects (main): ${COV_OBJECTS[*]}"
  [ -n "${LIBVXRPP}" ] && echo "  coverage objects (amd_rpp, separate report): -object ${LIBVXRPP}"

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
      --branch-coverage --title "MIVisionX Code Coverage (${BACKEND})" \
      --ignore-errors source 2>&1 || echo "WARNING: genhtml had errors" >&2
  else
    echo "NOTE: genhtml/lcov not installed - skipping HTML report (llvm-cov numbers are unaffected)."
  fi

  echo
  echo "[${BACKEND} 9/9] Writing summary -> ${REPORT_DIR}/coverage-${backend_lc}.md"
  python3 "${SCRIPT_DIR}/generate_report.py" \
    --json "${WORK}/coverage-${backend_lc}.json" \
    --title "MIVisionX Code Coverage Report (AMD OpenVX, ${BACKEND} backend)" \
    --strip-prefix "MIVisionX/" \
    --out "${REPORT_DIR}/coverage-${backend_lc}.md"

  cp "${WORK}/coverage-${backend_lc}.profdata" "${REPORT_DIR}/coverage-${backend_lc}.profdata"
  cp "${WORK}/coverage-${backend_lc}.lcov" "${REPORT_DIR}/coverage-${backend_lc}.lcov"

  if [ -n "${LIBVXRPP}" ]; then
    echo
    echo "---------------------------------------------------------------"
    echo "[${BACKEND} 9b/9] amd_rpp (vx_rpp extension): separate report, not in the main one"
    echo "---------------------------------------------------------------"
    "${LLVM_COV}" export -object "${LIBVXRPP}" \
      -instr-profile="${WORK}/coverage-${backend_lc}.profdata" \
      -format=text -ignore-filename-regex='(test|conformance)' \
      > "${WORK}/coverage-${backend_lc}-amd_rpp.json"
    "${LLVM_COV}" export -object "${LIBVXRPP}" \
      -instr-profile="${WORK}/coverage-${backend_lc}.profdata" \
      -format=lcov -ignore-filename-regex='(test|conformance)' \
      > "${WORK}/coverage-${backend_lc}-amd_rpp.lcov"
    python3 "${SCRIPT_DIR}/generate_report.py" \
      --json "${WORK}/coverage-${backend_lc}-amd_rpp.json" \
      --title "MIVisionX Code Coverage Report (amd_rpp / vx_rpp extension, ${BACKEND} - tracked separately)" \
      --strip-prefix "MIVisionX/" \
      --out "${REPORT_DIR}/coverage-${backend_lc}-amd_rpp.md"
    cp "${WORK}/coverage-${backend_lc}-amd_rpp.lcov" "${REPORT_DIR}/coverage-${backend_lc}-amd_rpp.lcov"
    echo "NOTE: amd_rpp has no dedicated test suite in this script (or in MIVisionX's own CI -" >&2
    echo "      that would be tests/vx_rpp_tests), so this report will show ~0% until that's added." >&2
    echo "      Kept out of coverage-${backend_lc}.md/.lcov (and out of the dashboard) for that reason -" >&2
    echo "      see coverage-${backend_lc}-amd_rpp.md/.lcov if/when you want to look at it." >&2
  fi

  echo
  echo "================================================================="
  echo "PART 1 (${BACKEND}) done. Code coverage report written under: ${REPORT_DIR}"
  echo "================================================================="
}

FAILED_BACKENDS=()
for b in "${BACKENDS[@]}"; do
  b_lc="$(echo "${b}" | tr '[:upper:]' '[:lower:]')"
  is_hip=0
  [ "${b}" = "HIP" ] && is_hip=1
  if ! run_code_coverage_backend "${b}" "${b_lc}" "${is_hip}"; then
    FAILED_BACKENDS+=("${b}")
  fi
done

# ===================================================================
# PART 2: FUNCTIONAL COVERAGE (CPU vs OpenCV numeric cross-check)
# ===================================================================
echo
echo "================================================================="
echo "PART 2: FUNCTIONAL COVERAGE"
echo "================================================================="

if [ ! -f "${WORK}/.cpu_install_dir" ]; then
  echo "ERROR: no CPU backend install available (CPU pass was not requested or failed) -" >&2
  echo "       functional coverage needs it and will be skipped." >&2
else
  INSTALL_DIR="$(cat "${WORK}/.cpu_install_dir")"
  OPENVX_MARK_DIR="${WORK}/openvx-mark"

  echo
  echo "---------------------------------------------------------------"
  echo "[1/6] Clone kiritigowda/openvx-mark"
  echo "---------------------------------------------------------------"
  git clone --depth 1 https://github.com/kiritigowda/openvx-mark.git "${OPENVX_MARK_DIR}" \
    2>&1 | tee "${WORK}/openvx_mark_clone.log"

  echo
  echo "---------------------------------------------------------------"
  echo "[2/6] Ensure libopencv-dev is installed (needed for opencv-mark)"
  echo "---------------------------------------------------------------"
  if ! dpkg -s libopencv-dev >/dev/null 2>&1; then
    echo "libopencv-dev not installed - installing (sudo, one-time)..."
    sudo apt-get update
    sudo apt-get install -y libopencv-dev
  else
    echo "libopencv-dev already installed."
  fi

  echo
  echo "---------------------------------------------------------------"
  echo "[3/6] Build openvx-mark + opencv-mark against the CPU backend install"
  echo "---------------------------------------------------------------"
  mkdir -p "${OPENVX_MARK_DIR}/build"
  cmake -S "${OPENVX_MARK_DIR}" -B "${OPENVX_MARK_DIR}/build" \
    -DCMAKE_BUILD_TYPE=Release \
    -DOPENVX_INCLUDES="${SRC_ROOT}/amd_openvx/openvx/include" \
    -DOPENVX_LIB_DIR="${INSTALL_DIR}/lib" \
    2>&1 | tee "${WORK}/openvx_mark_configure.log"
  cmake --build "${OPENVX_MARK_DIR}/build" --parallel "${NPROC}" 2>&1 | tee "${WORK}/openvx_mark_build.log"

  OPENVX_MARK_BIN="${OPENVX_MARK_DIR}/build/openvx-mark"
  OPENCV_MARK_BIN="${OPENVX_MARK_DIR}/build/opencv-mark/opencv-mark"
  if [ ! -x "${OPENVX_MARK_BIN}" ] || [ ! -x "${OPENCV_MARK_BIN}" ]; then
    echo "ERROR: openvx-mark and/or opencv-mark did not build - see openvx_mark_build.log." >&2
    echo "       Functional coverage cannot be generated this run." >&2
    exit 1
  fi

  echo
  echo "---------------------------------------------------------------"
  echo "[4/6] Sentinel-kernel dumps (--dump-outputs, no timing)"
  echo "---------------------------------------------------------------"
  (
    cd "${OPENVX_MARK_DIR}/build"
    export LD_LIBRARY_PATH="${INSTALL_DIR}/lib"
    ./openvx-mark --dump-outputs dump-mivisionx --seed 42
    ./opencv-mark/opencv-mark --dump-outputs dump-opencv --seed 42
  ) 2>&1 | tee "${WORK}/dump_outputs.log"

  echo
  echo "---------------------------------------------------------------"
  echo "[5/6] Cross-impl numerical verification (OpenCV vs MIVisionX)"
  echo "---------------------------------------------------------------"
  CROSS_VERIFY_JSON="${WORK}/cross-verify.json"
  (
    cd "${OPENVX_MARK_DIR}"
    python3 scripts/cross_verify_outputs.py \
      build/dump-opencv build/dump-mivisionx \
      --left-label "OpenCV" --right-label "MIVisionX" \
      --json "${CROSS_VERIFY_JSON}"
  ) 2>&1 | tee "${WORK}/cross_verify.log"

  echo
  echo "[6/6] Writing functional-coverage summary -> ${REPORT_DIR}/functional-coverage.md"
  python3 "${SCRIPT_DIR}/generate_functional_report.py" \
    --json "${CROSS_VERIFY_JSON}" \
    --log "${WORK}/cross_verify.log" \
    --out "${REPORT_DIR}/functional-coverage.md"
fi

echo
echo "================================================================="
echo "Done. Reports written under: ${REPORT_DIR}"
for b in "${BACKENDS[@]}"; do
  b_lc="$(echo "${b}" | tr '[:upper:]' '[:lower:]')"
  echo "  - coverage-${b_lc}.md      (code coverage, AMD OpenVX ${b} backend)"
done
echo "  - functional-coverage.md  (MIVisionX vs OpenCV numeric cross-check)"
if [ ${#FAILED_BACKENDS[@]} -gt 0 ]; then
  echo
  echo "WARNING: backend(s) with no report produced: ${FAILED_BACKENDS[*]}"
fi
echo "================================================================="
