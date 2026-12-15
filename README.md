# libs-coverage

Portable LLVM source-based code coverage + functional coverage tooling for 7
ROCm vision/media libraries, producing one self-contained HTML dashboard.
Clone this repo on any ROCm-equipped machine, run the setup steps once, and
capture coverage for one library, a subset, or all seven - without touching
any machine-specific paths or GPU architecture by hand.

Covers: **RPP**, **MIVisionX**, **rocAL**, **rocCV**, **rocDecode**,
**rocJPEG**, **rocPyDecode**.

## Quick start

```bash
git clone <this-repo-url> libs-coverage
cd libs-coverage
coverage/common/sync-submodules.sh
```

Don't use `--recurse-submodules` on the clone, or a bare `git submodule
update --init --recursive` afterwards - the two monorepo submodules
(`rocm-libraries`, `rocm-systems`) need a sparse, partial clone that only
those commands don't know how to set up (see
[`coverage/common/sync-submodules.sh`](coverage/common/sync-submodules.sh)'s
header comment for why). This script is also safe to re-run any time later
to pick up upstream `develop` updates - submodules with local
branches/uncommitted changes are left untouched, never reset.

Then follow [`skills/run-coverage/SKILL.md`](skills/run-coverage/SKILL.md) -
plain, tool-agnostic step-by-step instructions (followable by hand or by any
AI agent) that ask which libraries you want to run, check cross-library
dependencies, run each library's coverage capture, and regenerate the
dashboard.

Minimal manual version, if you just want one library:

```bash
source coverage/common/detect-gpu-target.sh   # exports GPU_TARGETS
source coverage/common/detect-rocm-path.sh    # exports ROCM_PATH
coverage/roccv/run_coverage.sh                # pick any coverage/<lib>/run_coverage.sh
python3 dashboard/gen_dashboard.py            # regenerates ~/libs-coverage/coverage_dashboard.html
```

## Code structure

```
libs-coverage/
├── libs/                           # git submodules - library SOURCE, never written to by coverage scripts
│   ├── MIVisionX/                  # full checkout, ROCm/MIVisionX, branch develop
│   ├── rocAL/                      # full checkout, ROCm/rocAL, branch develop
│   ├── rocCV/                      # full checkout, ROCm/rocCV, branch develop
│   ├── rocPyDecode/                # full checkout, ROCm/rocPyDecode, branch develop
│   ├── rocm-libraries/             # sparse checkout, ROCm/rocm-libraries -> projects/rpp only
│   │   └── projects/rpp/
│   └── rocm-systems/               # sparse checkout, ROCm/rocm-systems -> 2 projects only
│       └── projects/
│           ├── rocdecode/
│           └── rocjpeg/
│
├── coverage/                       # coverage-capture scripts, one folder per library
│   ├── common/
│   │   ├── detect-gpu-target.sh    # exports GPU_TARGETS (offload-arch -> rocm_agent_enumerator -> rocminfo)
│   │   ├── detect-rocm-path.sh     # exports ROCM_PATH (/opt/rocm -> ~/rocm/* -> which hipcc)
│   │   └── sync-submodules.sh      # safe init/update for all 6 submodules (sparse clone + branch-aware sync)
│   ├── rpp/
│   │   ├── run_coverage.sh
│   │   ├── generate_report.py
│   │   └── generate_functional_report.py
│   ├── mivisionx/
│   │   ├── run_coverage.sh         # usage: [cpu|hip|both], default both
│   │   ├── generate_report.py
│   │   └── generate_functional_report.py
│   ├── rocal/
│   │   ├── run_coverage.sh         # usage: [cpu|hip|both], default both
│   │   ├── run_coverage_jenkins_gaps.sh   # optional, additive; reuses a prior run's install
│   │   └── generate_report.py
│   ├── roccv/
│   │   ├── run_coverage.sh
│   │   ├── generate_report.py
│   │   ├── generate_functional_report.py
│   │   └── coverage-gaps.md        # hand-written test/functionality gap analysis
│   ├── rocjpeg/
│   │   ├── run_coverage.sh
│   │   ├── generate_report.py
│   │   ├── generate_functional_report.py
│   │   └── capability_probe/       # live rocJpegGetDecoderCaps() probe, built fresh each run
│   ├── rocdecode/
│   │   ├── run_coverage.sh
│   │   ├── generate_report.py
│   │   ├── generate_functional_report.py
│   │   └── capability_probe/       # live rocDecGetDecoderCaps() probe, built fresh each run
│   └── rocpydecode/
│       ├── run_coverage.sh
│       ├── generate_report.py
│       ├── generate_functional_report.py
│       ├── codec_capability_matrix.py
│       └── coverage-gaps.md        # hand-written test/functionality gap analysis
│
├── dashboard/
│   ├── gen_dashboard.py             # builds coverage_dashboard.html from output/<lib>/report/
│   └── gen_multi_machine_dashboard.py  # one-off: adds a machine-switcher dropdown over a
│                                        #  specific prior cross-machine comparison capture
│                                        #  (not general-purpose - see its own docstring)
│
├── skills/
│   └── run-coverage/
│       └── SKILL.md                 # tool-agnostic, step-by-step capture + dependency-check guide
│
├── output/                          # gitignored - all build/report artifacts land here, OUTSIDE libs/
│   └── <lib>/
│       ├── work/<timestamp>/        # build trees, profraw/profdata - disposable
│       └── report/                  # coverage.md / .lcov / .profdata, functional-coverage.md, etc.
│
├── coverage_dashboard.html          # gitignored - generated output, regenerate with dashboard/gen_dashboard.py
├── .gitmodules
├── .gitignore
└── LICENSE
```

### How it fits together

1. **`libs/`** holds only *source* - git submodules pinned against canonical
   `ROCm/*` upstream repos (not personal forks), on `develop`. The two
   monorepos (`rocm-libraries`, `rocm-systems`) are sparse-checked-out so
   only the relevant project directories are pulled down - that sparse
   config is set up (and re-settable on any machine) by
   `coverage/common/sync-submodules.sh`, since it's local git state that
   doesn't travel with the repo itself. That same script is also what
   safely re-syncs already-initialized submodules later: it only
   fast-forwards a submodule that's clean and on `develop`, and leaves any
   submodule with uncommitted changes or a different checked-out branch
   (e.g. an in-progress coverage-improvement branch) completely alone.
   Nothing under `coverage/` or `dashboard/` ever writes into `libs/`.

2. **`coverage/<lib>/run_coverage.sh`** builds that library with LLVM
   coverage instrumentation (`-fprofile-instr-generate -fcoverage-mapping`,
   or each repo's own `CODE_COVERAGE`/`ENABLE_CODE_COVERAGE` CMake option),
   runs its test suite(s), merges the resulting `.profraw` into one
   `.profdata`, and exports `llvm-cov` reports (text/json/lcov) plus a
   markdown summary - everything landing under `output/<lib>/`. Several
   libraries also produce a *functional* coverage report (did the result
   match a reference/golden output, not just "did the line execute") and/or
   a live hardware capability matrix (rocJPEG/rocDecode's decoder-caps
   probes, rocPyDecode's codec matrix).

3. **`coverage/common/detect-gpu-target.sh`** / **`detect-rocm-path.sh`**
   are sourced by every `run_coverage.sh` so `GPU_TARGETS` and `ROCM_PATH`
   are auto-detected per machine instead of hardcoded. Each respects an
   already-exported value first, so manual overrides always work.

4. **`dashboard/gen_dashboard.py`** reads every `output/<lib>/report/*.lcov`
   (plus the functional-coverage/capability markdown files), and writes one
   self-contained `coverage_dashboard.html` - file-tree coverage browser,
   CPU/GPU backend-split view per library, and a functional-coverage tab.
   It can be re-run any time to refresh the dashboard from whatever is
   currently in `output/`, without re-running any capture.

5. **`skills/run-coverage/SKILL.md`** is the driver: asks which
   libraries to run, resolves the fixed build order
   (`RPP -> MIVisionX -> rocAL -> rocCV -> rocDecode -> rocJPEG -> rocPyDecode`),
   flags cross-library dependencies (RPP for MIVisionX/rocAL; rocDecode +
   rocJPEG for rocPyDecode), preflights via the two detect scripts, runs the
   selection, and regenerates the dashboard.

## Requirements

- A ROCm install with `amdclang`/`amdclang++`/`clang`/`clang++` and LLVM's
  `llvm-profdata`/`llvm-cov` under `<ROCM_PATH>/lib/llvm/bin/`.
- A supported AMD GPU (auto-detected; `rocDecode`/`rocJPEG` additionally
  need VA-API/`libdrm_amdgpu`, which ships as part of most ROCm installs).
- Per-library extras: `rocAL` needs a `MIVisionX-data` checkout
  (`ROCAL_DATA_PATH`, no portable default - this is test data, not a
  toolchain path); `rocPyDecode` needs Python `coverage`, `numpy`, and `av`
  (PyAV); `genhtml`/`lcov` are optional (used for an extra local HTML report
  per library, independent of the main dashboard).

## Notes

- Everything under `output/` and the generated `coverage_dashboard.html` are
  gitignored - fully regenerable from a fresh capture, never committed.
- Coverage captures are multi-hour build+test passes; nothing in this repo
  runs them automatically or on a schedule - they're triggered explicitly
  via the skill or a library's own `run_coverage.sh`.
