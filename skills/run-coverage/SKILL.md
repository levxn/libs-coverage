# Running coverage for rocAL / rocCV / rocPyDecode / RPP / MIVisionX / rocDecode / rocJPEG

This is a plain, tool-agnostic set of instructions for capturing LLVM
source-based code coverage + functional coverage across the 7 ROCm vision/
media libraries tracked by this repo, and producing one self-contained HTML
dashboard. It is written as ordered shell steps so it can be followed by
hand, or carried out by any AI coding agent capable of running shell
commands - there is nothing Cursor-specific in here.

It is **not** a rigid "always run everything" script. Someone picking this
up is just as likely to be improving a single library's tests as doing a
full fresh capture, so **which libraries to run is always asked first,
before anything executes.**

---

## Step 0 - One-time setup (first run only)

```bash
cd ~/libs-coverage   # or wherever this repo was cloned
git submodule update --init --recursive
```

The two monorepo submodules (`libs/rocm-libraries`, `libs/rocm-systems`)
use a sparse, partial clone limited to just the project(s) this repo
actually needs (`projects/rpp`, and `projects/rocjpeg` + `projects/rocdecode`
respectively) - `git submodule update --init` respects the sparse-checkout
patterns already committed for them, so this does not pull down either
monorepo in full.

## Step 1 - Ask which libraries to run

Before doing anything else, determine the scope of this run. Options:

- **All 7 libraries** - a full, fresh capture across everything.
- **A specific subset** - e.g. "just rocCV and rocAL" while iterating on
  one or two libraries' tests.
- **A single library** - e.g. "just rocCV" while actively improving its
  coverage.

If a human is driving this, ask them directly which of the above they want.
If an AI agent is driving this on a human's behalf, this is exactly the
kind of consequential, easily-wrong-by-assumption choice that should be
confirmed with the user rather than guessed - do not default to "run
everything" without asking.

## Step 2 - Resolve the run order from the selection

The master order is fixed and is **never** reordered by the caller's
selection - it exists because of the dependency chain in Step 3:

```
RPP -> MIVisionX -> rocAL -> rocCV -> rocDecode -> rocJPEG -> rocPyDecode
```

Filter this fixed list down to whatever was selected in Step 1. Examples:
- Selected `[rocCV, rocAL]` -> run order is `rocAL, rocCV` (rocAL comes
  first in the master order, regardless of the order the caller named them
  in).
- Selected `[rocCV]` alone -> run order is just `rocCV`.
- Selected "all" -> run order is the full master list above.

## Step 3 - Cross-library dependency check

Some libraries' coverage numbers only mean something if a dependency's
instrumented build already exists under `output/<dep>/`:

| Library     | Depends on (for a meaningful run)                          |
|-------------|--------------------------------------------------------------|
| MIVisionX   | RPP (its `amd_rpp` / `vx_rpp` extension links against RPP)  |
| rocAL       | RPP (rocAL's OpenVX node layer runs through MIVisionX/RPP)  |
| rocPyDecode | rocDecode **and** rocJPEG (it wraps both as Python bindings) |
| RPP         | none                                                           |
| rocCV       | none                                                           |
| rocDecode   | none                                                           |
| rocJPEG     | none                                                           |

For each library in the resolved run order that has a dependency:
1. Check whether that dependency is *also* in this run's selection, **or**
   whether `output/<dep>/report/` already exists from a prior run on this
   machine.
2. If neither is true, flag it explicitly and ask the caller (human or,
   if an AI agent is unattended, make the safer choice and explain it
   afterward) to choose one of:
   - (a) add the missing dependency to this run, or
   - (b) proceed anyway, understanding that the dependency's contribution
     to the dependent library's coverage will read as missing/stale rather
     than producing a misleading "looks complete" number.

Libraries with no dependency (rocCV, RPP, rocDecode, rocJPEG by themselves)
skip this check entirely.

## Step 4 - Preflight

Run once per session, before the first library in the resolved order:

```bash
source coverage/common/detect-gpu-target.sh   # exports GPU_TARGETS
source coverage/common/detect-rocm-path.sh     # exports ROCM_PATH
echo "GPU_TARGETS=${GPU_TARGETS}  ROCM_PATH=${ROCM_PATH}"
```

Print the resolved values and sanity-check them before proceeding - if
either script errors out (no GPU detected, no ROCm install with LLVM
coverage tools found, or multiple distinct GPU architectures present), stop
and resolve that first; every per-library `run_coverage.sh` sources these
same two scripts itself, so a failure here means every library's run would
fail at this exact step anyway.

Also confirm the submodules needed for this run are initialized (if Step 0
was skipped or is stale):

```bash
git submodule status
# re-run `git submodule update --init --recursive` if any are missing
```

rocAL additionally needs `ROCAL_DATA_PATH` set explicitly (a MIVisionX-data
checkout holding golden reference outputs - this is test data, not a
toolchain path, so there is no portable auto-detection for it):

```bash
export ROCAL_DATA_PATH=/path/to/your/MIVisionX-data/checkout
```

## Step 5 - Run each library in the resolved order

For each library in the order resolved in Step 2, run its coverage script
as a **blocking** step - do not start the next library until the current
one finishes:

```bash
coverage/rpp/run_coverage.sh
coverage/mivisionx/run_coverage.sh          # [cpu|hip|both], default both
coverage/rocal/run_coverage.sh              # [cpu|hip|both], default both
coverage/roccv/run_coverage.sh
coverage/rocdecode/run_coverage.sh
coverage/rocjpeg/run_coverage.sh
coverage/rocpydecode/run_coverage.sh
```

(rocAL also has `coverage/rocal/run_coverage_jenkins_gaps.sh` - an optional,
additive pass covering test suites that exist in-tree but aren't wired into
`ctest`. It reuses an already-built install from a normal `run_coverage.sh`
pass rather than rebuilding; run it after `coverage/rocal/run_coverage.sh`
if you want that extra coverage, not instead of it.)

Every script writes its build/work trees and reports under
`output/<lib>/` (outside every submodule, gitignored) - never into
`libs/<submodule>/` itself.

**If a library's script fails:** stop. Do not silently continue to the next
library in the list - report which library failed and point at
`coverage/<lib>/run_coverage.sh` plus its latest `output/<lib>/work/<timestamp>/`
logs for debugging. Continuing past a failure would make the dashboard
regenerated in Step 6 look complete when part of it silently isn't.

## Step 6 - Regenerate the dashboard

After the libraries selected in Step 1 have all completed (or after
stopping on a failure, to at least refresh what did succeed):

```bash
python3 dashboard/gen_dashboard.py
```

This always regenerates the *entire* dashboard from whatever is currently
sitting under `output/`, for all libraries - not just the ones that ran
this time. A single-library run just refreshes that one library's card/tab
in place; every other library's existing numbers are untouched (they come
from whatever `output/<other-lib>/report/` already has on disk from a prior
run). The output is written to `~/libs-coverage/coverage_dashboard.html`.

## Step 7 - Report results

Report, scoped to whichever libraries were actually run this time:
- Which libraries ran, and their pass/fail outcome.
- The path to the regenerated dashboard HTML.
- Any dependency caveats flagged and how they were resolved (Step 3).
- Any libraries skipped due to failure, and where to look to debug them.
