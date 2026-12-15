#!/usr/bin/env bash
#
# LLVM source-based code coverage + functional coverage for RPP (ROCm Performance
# Primitives), local-only (never commit/push coverage/work or coverage/report).
#
# Architecture notes (read before changing this script):
#
# - Unlike every other repo this tooling has been built for so far, RPP already ships
#   its OWN LLVM-coverage CMake option: `CODE_COVERAGE` (top-level CMakeLists.txt).
#   It's smarter than the plain `add_compile_options(-fprofile-instr-generate
#   -fcoverage-mapping)` pattern used elsewhere: it applies `-Xarch_host
#   -fprofile-instr-generate -Xarch_host -fcoverage-mapping` to the `modules` target
#   only, keeping instrumentation OFF the HIP *device* compile passes (which otherwise
#   fail to link on `__llvm_profile_instrument_gpu` - HIP device code has no profiling
#   runtime). So this script just turns RPP's own option on; it does not add a new one.
#
# - `BACKEND=HIP` (the default) builds BOTH the HOST and HIP code paths into ONE
#   librpp.so - "a HIP-built library...serves both paths from one binary; the HIP
#   branches are compiled behind #ifdef GPU_SUPPORT" (CLAUDE.md). This is a single
#   build, like rocCV, not a two-full-builds split like rocAL/MIVisionX. The HOST and
#   HIP kernels also live in genuinely separate source directories
#   (src/modules/tensor/cpu/ vs src/modules/tensor/hip/), unlike rocCV's in-function
#   switch(device) dispatch - so the dashboard's CPU/GPU split for this library uses
#   the simpler "path-prefix" BACKEND_SPLIT type (same one rocDecode's src/rocdecode-host
#   vs src/rocdecode split added), not a dispatch-branch line-range scan.
#
# - Functional coverage here needs no separate MD5/capability-probe re-run (unlike
#   rocJPEG/rocDecode): utilities/test ("rpp_tests", the GoogleTest suite) already
#   compares every op against an independent, host-computed reference model
#   (src/reference/<op>_ref.hpp) within a numeric tolerance (src/framework/compare.hpp)
#   - so the SAME ctest run that drives code coverage also IS the fidelity signal.
#   generate_functional_report.py parses the custom console reporter's own one-line-
#   per-suite summary (src/framework/reporter.hpp) straight out of the captured ctest
#   log - see that script's docstring for the exact line shape.
#
# - KNOWN, HONEST COVERAGE GAP (documented transparently, not hidden): the "single-image
#   fast path" (8 ops - brightness, blend, flip, resize, crop, box_filter, median_filter,
#   gaussian_filter - each with its own *_single_image() HOST/HIP kernel family,
#   declared in host_tensor_executors.hpp/hip_tensor_executors.hpp) is dispatched only
#   when srcDesc->n==1 && dstDesc->n==1, and CLAUDE.md is explicit that "The QA suite
#   exercises it through separate Tensor_single_image_{host,hip} binaries selected by
#   --single_image 1" - i.e. the GoogleTest suite (utilities/test, what this script
#   runs) does NOT exercise it at all; only the legacy QA suite
#   (utilities/test_suite/, not built in-tree, Python-runner driven) does, via a flag
#   this script does not pass. So those 8 ops' *_single_image() kernel bodies are
#   expected to show near-zero coverage here even though the library builds them fine -
#   that's a real gap in what ctest alone covers, not a tooling bug. Closing it would
#   mean a second, legacy-QA-suite coverage pass (same shape as rocAL's "with Jenkins"
#   gap-closing script) - not done here; revisit if asked for Jenkins-equivalent gaps.
#
# - Known defects are skipped, not left red (glob patterns in
#   src/framework/skip_list.hpp); generate_functional_report.py reports skipped cases
#   separately and explicitly rather than folding them into "passed".
#
# - TWO ctest PASSES, same build, different RPP_TEST_NO_SKIP_LIST env var, merged into
#   ONE profraw pool - this is deliberate, not redundant:
#     1. Default (skip list ON): this is the pass whose log feeds
#        generate_functional_report.py. It's the "is RPP's supported, intended
#        behaviour green" signal - skip-listed cases are known-bad and excluded so a
#        clean run stays green unless something NEW breaks.
#     2. RPP_TEST_NO_SKIP_LIST=1 (skip list OFF): every skip-listed case actually runs
#        its real kernel instead of being GTEST_SKIP()'d before the call - this is
#        CODE coverage's pass, not functional's. Code coverage only measures which
#        lines execute; a skipped case's kernel body never runs at all under pass 1,
#        so without this second pass those lines would misleadingly read as uncovered
#        even though the kernel exists and is only gated by a known-defect list, not by
#        missing test intent. Its ctest log is intentionally NOT fed to
#        generate_functional_report.py - it is expected to show many real failures
#        (that's the whole point: skip_list.hpp's entries are real, reproducible kernel
#        defects, so forcing them to run is expected to fail, not a regression) and
#        presenting that as "functional coverage" would misrepresent supported
#        behaviour. Only its profraw is used, merged with pass 1's into one pool before
#        the final llvm-cov report/export - sparse profdata merge takes the max per
#        counter across inputs, so merging is strictly additive: it can only raise
#        coverage, never lower it, and pass 1's cases are already a subset of what
#        pass 2 exercises.
#
# - GPU_TARGETS is pinned to this box's actual arch (gfx950, MI350X) instead of RPP's
#   broad multi-arch default list, to keep the HIP compile fast - CLAUDE.md's own
#   recommendation.
#
# - In-tree build only: utilities/test's CMakeLists.txt reuses the in-tree `rpp` CMake
#   target directly (`if(NOT TARGET rpp) ... else() set(RPP_TEST_LINK_LIB rpp)`) when
#   added via the top-level build's `add_subdirectory(utilities/test)` - so, unlike
#   every rocm-systems repo this tooling has covered so far, there is no separate
#   install-then-point-samples-at-it step: ctest runs directly out of the build tree.
#
# - ctest here means literally `rpp_tests --gtest_filter=<suite>.*`, one test per
#   GTest suite / operator (utilities/test/cmake/grouped_tests.cmake); this script runs
#   it serially (no -j) since many suites launch HIP kernels on the one physical GPU on
#   this box, and contention across concurrent ctest-spawned processes is an unknown
#   risk not worth taking on this first run.
#
# - KNOWN BUG WORKED AROUND (this toolchain, not an RPP bug): CODE_COVERAGE's
#   `-fprofile-instr-generate` (compile, host-scoped; link, unscoped) makes this box's
#   amdclang++/lld (TheRock's bundled LLVM 24) auto-link the generic
#   `libclang_rt.profile.a` into librpp.so, whose AMD-added `__prof_rocm::*` HSA-buffer-
#   draining hooks (isVerboseMode/ensureHipLoaded/etc.) are themselves only forward-
#   declared there, not defined - the object that actually defines
#   drainDevicesViaHsa/hsaRuntimeAvailable/profRecordDrainedBounds lives in a SEPARATE
#   archive, `libclang_rt.profile_rocm.a`, that nothing on the link line asks for.
#   `libclang_rt.profile.a`/`profile_rocm.a` also both leave `__sanitizer_internal_mem*`
#   undefined (from AMD's own csan/profiling-interception additions), defined in
#   `libclang_rt.csan.so`. librpp.so's own link step tolerates all of this (shared libs
#   don't eagerly resolve their own undefined refs), but rpp_tests (an executable,
#   linked with --no-allow-shlib-undefined) then fails because none of those symbols are
#   anywhere on ITS link line either. Fixed below by adding both pieces to
#   CMAKE_SHARED_LINKER_FLAGS globally at configure time - no CMakeLists.txt edits
#   needed. Must go on the SHARED linker flags (librpp.so's own link), not the
#   executable's: `__interception::*` (pulled in from profile_rocm.a's
#   interception_linux.cpp.o) has hidden ELF visibility, and lld refuses to resolve a
#   DSO's undefined reference to a hidden symbol defined only in the *executable*
#   linking against it, even with -rdynamic/--export-dynamic (hidden visibility is
#   enforced at link time regardless of dynamic-export flags - this is not a dynamic-
#   symbol-table-export problem, it's a "this symbol isn't externally visible at all"
#   one). Resolving everything inside librpp.so's own link unit sidesteps that boundary
#   entirely, and rpp_tests then needs no extra flags of its own: librpp.so simply has
#   no remaining undefined non-dynamic-loader-resolved symbols for it to complain about.
#   (Linking profile_rocm.a's archive alongside the driver's own auto-added profile.a is
#   safe: ar/ld only pulls in profile_rocm.a's *second* object member, the one that
#   resolves the three still-missing symbols - its first member duplicates profile.a's
#   own content, but static-archive resolution only pulls a member if it's still needed,
#   so it's simply skipped, never producing a duplicate-definition error.)

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIBS_COVERAGE_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
SRC_ROOT="${SRC_ROOT:-${LIBS_COVERAGE_ROOT}/libs/rocm-libraries/projects/rpp}"
OUT_ROOT="${OUT_ROOT:-${LIBS_COVERAGE_ROOT}/output/rpp}"
if [[ ! -d "${SRC_ROOT}" ]]; then
    echo "FATAL: SRC_ROOT (${SRC_ROOT}) not found - run 'git submodule update --init" >&2
    echo "       libs/rocm-libraries' first." >&2
    exit 1
fi

source "${SCRIPT_DIR}/../common/detect-gpu-target.sh"
source "${SCRIPT_DIR}/../common/detect-rocm-path.sh"

LLVM_PROFDATA="${ROCM_PATH}/lib/llvm/bin/llvm-profdata"
LLVM_COV="${ROCM_PATH}/lib/llvm/bin/llvm-cov"

if [[ ! -x "${LLVM_PROFDATA}" || ! -x "${LLVM_COV}" ]]; then
    echo "FATAL: llvm-profdata/llvm-cov not found under ${ROCM_PATH}/lib/llvm/bin" >&2
    exit 1
fi

TS="$(date +%Y%m%d_%H%M%S)"
WORK="${OUT_ROOT}/work/${TS}"
BUILD_DIR="${WORK}/build"
PROFRAW_DIR="${WORK}/profraw"
REPORT_DIR="${OUT_ROOT}/report"
mkdir -p "${BUILD_DIR}" "${PROFRAW_DIR}" "${REPORT_DIR}"

echo "================================================================="
echo "RPP coverage run: ${TS}"
echo "  SRC_ROOT=${SRC_ROOT}"
echo "  OUT_ROOT=${OUT_ROOT}"
echo "  ROCM_PATH=${ROCM_PATH}"
echo "  GPU_TARGETS=${GPU_TARGETS}"
echo "  WORK=${WORK}"
echo "================================================================="

CLANGXX="${ROCM_PATH}/lib/llvm/bin/amdclang++"
CRT_LIBDIR="$("${CLANGXX}" -print-resource-dir)/lib/x86_64-unknown-linux-gnu"
PROFILE_ROCM_A="${CRT_LIBDIR}/libclang_rt.profile_rocm.a"
if [[ ! -f "${CRT_LIBDIR}/libclang_rt.csan.so" || ! -f "${PROFILE_ROCM_A}" ]]; then
    echo "FATAL: libclang_rt.csan.so / libclang_rt.profile_rocm.a not found under" >&2
    echo "       ${CRT_LIBDIR} - see this script's header comment on the" >&2
    echo "       CODE_COVERAGE+lld workaround" >&2
    exit 1
fi
EXTRA_SHARED_LINKER_FLAGS="-L${CRT_LIBDIR} -Wl,-rpath,${CRT_LIBDIR} -lclang_rt.csan ${PROFILE_ROCM_A}"

echo
echo "---------------------------------------------------------------"
echo "Configure (BACKEND=HIP, CODE_COVERAGE=ON, Debug, GPU_TARGETS=${GPU_TARGETS})"
echo "---------------------------------------------------------------"
cmake -S "${SRC_ROOT}" -B "${BUILD_DIR}" \
    -DROCM_PATH="${ROCM_PATH}" \
    -DCMAKE_BUILD_TYPE=Debug \
    -DBACKEND=HIP \
    -DCODE_COVERAGE=ON \
    -DGPU_TARGETS="${GPU_TARGETS}" \
    -DBUILD_TESTING=ON \
    -DCMAKE_SHARED_LINKER_FLAGS="${EXTRA_SHARED_LINKER_FLAGS}"
cfg_rc=$?
if [[ $cfg_rc -ne 0 ]]; then
    echo "FATAL: cmake configure failed (exit ${cfg_rc})" >&2
    exit 1
fi

echo
echo "---------------------------------------------------------------"
echo "Build"
echo "---------------------------------------------------------------"
cmake --build "${BUILD_DIR}" --parallel "$(nproc)"
build_rc=$?
if [[ $build_rc -ne 0 ]]; then
    echo "FATAL: build failed (exit ${build_rc})" >&2
    exit 1
fi

LIBRPP="$(find "${BUILD_DIR}/lib" -maxdepth 1 -name 'librpp.so*' -type f | sort | head -1)"
if [[ -z "${LIBRPP}" || ! -f "${LIBRPP}" ]]; then
    echo "FATAL: librpp.so not found under ${BUILD_DIR}/lib after build" >&2
    exit 1
fi
echo "librpp.so built: ${LIBRPP}"

echo
echo "---------------------------------------------------------------"
echo "Install (generates rpp-config.cmake under lib/cmake/rpp/ - this is"
echo "what lets MIVisionX's amd_rpp extension, and in turn rocAL's"
echo "FindMIVisionX.cmake, find this RPP build via find_package(rpp ...)."
echo "Installed under OUT_ROOT, not ROCM_PATH - no sudo needed.)"
echo "---------------------------------------------------------------"
INSTALL_DIR="${WORK}/install"
mkdir -p "${INSTALL_DIR}"
if cmake --install "${BUILD_DIR}" --prefix "${INSTALL_DIR}"; then
    echo "Installed to: ${INSTALL_DIR}"
    echo "  (rpp-config.cmake expected at: ${INSTALL_DIR}/lib/cmake/rpp/rpp-config.cmake)"
else
    echo "WARNING: cmake --install failed - rpp-config.cmake will not be available for" >&2
    echo "         MIVisionX's amd_rpp extension to find. Code coverage continues anyway" >&2
    echo "         since it only needs the BUILD tree, not the install." >&2
fi

# Top-level CMakeLists.txt sets CMAKE_RUNTIME_OUTPUT_DIRECTORY to ${CMAKE_BINARY_DIR}/bin
# for the whole build, so rpp_tests lands there, not under utilities/test/ itself.
RPP_TESTS_BIN="${BUILD_DIR}/bin/rpp_tests"
if [[ ! -x "${RPP_TESTS_BIN}" ]]; then
    echo "FATAL: rpp_tests binary not found at ${RPP_TESTS_BIN}" >&2
    exit 1
fi

echo
echo "---------------------------------------------------------------"
echo "ctest (one test per GTest suite / operator - see this script's"
echo "header comment on why this also IS the functional-coverage signal)."
echo "-V captures every suite's own one-line summary (not just failures),"
echo "needed for generate_functional_report.py; 'tee' keeps it live too."
echo "---------------------------------------------------------------"
CTEST_LOG="${WORK}/ctest.log"
EXPECTED_SUITES="$("${RPP_TESTS_BIN}" --gtest_list_tests 2>/dev/null | grep -c '\.$')"
echo "Expecting ${EXPECTED_SUITES} GTest suites (ctest tests)."
# (generate_functional_report.py cross-checks completeness itself, by name, from
# ctest's own per-test status lines - this count is just an informational echo here.)

(
    cd "${BUILD_DIR}"
    export LLVM_PROFILE_FILE="${PROFRAW_DIR}/ctest_%p.profraw"
    ctest -V 2>&1 | tee "${CTEST_LOG}"
    exit "${PIPESTATUS[0]}"
)
ctest_rc=$?
echo "ctest exit code: ${ctest_rc} (continuing regardless - functional report below shows exactly what passed/failed/skipped)"

echo
echo "---------------------------------------------------------------"
echo "Functional coverage: parsing ctest's per-suite reporter lines"
echo "---------------------------------------------------------------"
python3 "${SCRIPT_DIR}/generate_functional_report.py" \
    --log "${CTEST_LOG}" \
    --out "${WORK}/functional-coverage.md"

echo
echo "---------------------------------------------------------------"
echo "ctest pass 2/2: RPP_TEST_NO_SKIP_LIST=1 (skip list OFF)."
echo "This pass is for CODE COVERAGE ONLY - see this script's header comment."
echo "Many real failures are EXPECTED here (skip_list.hpp's entries are real,"
echo "reproducible kernel defects); its log is intentionally not fed to"
echo "generate_functional_report.py, only its profraw joins the merge pool below."
echo "---------------------------------------------------------------"
CTEST_LOG_NOSKIP="${WORK}/ctest_noskip.log"
(
    cd "${BUILD_DIR}"
    export LLVM_PROFILE_FILE="${PROFRAW_DIR}/ctest_noskip_%p.profraw"
    export RPP_TEST_NO_SKIP_LIST=1
    ctest -V 2>&1 | tee "${CTEST_LOG_NOSKIP}"
    exit "${PIPESTATUS[0]}"
)
noskip_rc=$?
echo "ctest (no-skip-list) exit code: ${noskip_rc} (expected non-zero - see above; raw log: ${CTEST_LOG_NOSKIP})"

echo
echo "---------------------------------------------------------------"
echo "Merge profraw (both passes)"
echo "---------------------------------------------------------------"
mapfile -t PROFRAW_FILES < <(find "${PROFRAW_DIR}" -name '*.profraw' -type f)
echo "${#PROFRAW_FILES[@]} profraw files found"
if [[ ${#PROFRAW_FILES[@]} -eq 0 ]]; then
    echo "FATAL: no profraw files produced - nothing to merge" >&2
    exit 1
fi
"${LLVM_PROFDATA}" merge -sparse --failure-mode=all \
    -o "${WORK}/coverage.profdata" "${PROFRAW_FILES[@]}"

echo
echo "---------------------------------------------------------------"
echo "llvm-cov report/export"
echo "---------------------------------------------------------------"
"${LLVM_COV}" report \
    -instr-profile="${WORK}/coverage.profdata" \
    -ignore-filename-regex='(utilities/test/|utilities/test_suite/|_deps/)' \
    "${LIBRPP}"

"${LLVM_COV}" export \
    -format=text \
    -instr-profile="${WORK}/coverage.profdata" \
    -ignore-filename-regex='(utilities/test/|utilities/test_suite/|_deps/)' \
    "${LIBRPP}" > "${WORK}/coverage.json"

"${LLVM_COV}" export \
    -format=lcov \
    -instr-profile="${WORK}/coverage.profdata" \
    -ignore-filename-regex='(utilities/test/|utilities/test_suite/|_deps/)' \
    "${LIBRPP}" > "${WORK}/coverage.lcov"

python3 "${SCRIPT_DIR}/generate_report.py" \
    --json "${WORK}/coverage.json" \
    --title "RPP Code Coverage Report" \
    --strip-prefix "rpp/" \
    --strip-prefix "rocm-libraries/projects/rpp/" \
    --out "${REPORT_DIR}/coverage.md"

cp "${WORK}/coverage.profdata" "${REPORT_DIR}/coverage.profdata"
cp "${WORK}/coverage.lcov" "${REPORT_DIR}/coverage.lcov"
cp "${WORK}/functional-coverage.md" "${REPORT_DIR}/functional-coverage.md"

echo
echo "================================================================="
echo "Done. Reports written under: ${REPORT_DIR}"
echo "Installed RPP (for MIVisionX's amd_rpp / rocAL's FindMIVisionX to find"
echo "via find_package(rpp ...)): ${INSTALL_DIR}"
echo
echo "This run covers CODE COVERAGE (coverage.md, HOST+HIP merged into one"
echo "report since BACKEND=HIP builds both into one librpp.so; profraw from"
echo "BOTH the skip-list-on and skip-list-off ctest passes is merged in) plus"
echo "FUNCTIONAL COVERAGE (functional-coverage.md: GoogleTest-vs-independent-"
echo "reference-model fidelity, by category and by operator, from the"
echo "skip-list-on pass only - see header comment on why)."
echo "Known gap: the single-image fast path (8 ops) is NOT exercised by this"
echo "script - see the header comment above."
echo "Raw ctest logs: ${CTEST_LOG} (functional signal), ${CTEST_LOG_NOSKIP} (code"
echo "coverage only, many expected failures)"
echo "================================================================="
