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
coverage/common/sync-submodules.sh
```

Do **not** use a bare `git submodule update --init --recursive` for this -
the two monorepo submodules (`libs/rocm-libraries`, `libs/rocm-systems`)
need a sparse, partial clone limited to just the project(s) this repo
actually needs (`projects/rpp`, and `projects/rocjpeg` + `projects/rocdecode`
respectively). That sparse-checkout configuration is pure local git state
(`.git/info/sparse-checkout`, a partial-clone filter) - it is **not**
stored in `.gitmodules` or any committed file, so it never travels with a
clone/push/pull. A bare `git submodule update --init` on a fresh machine
would silently pull down both monorepos in full instead of respecting any
sparse pattern. `coverage/common/sync-submodules.sh` reconstructs this
local sparse config itself on whichever machine it's run, and also folds
each submodule's gitdir into `.git/modules/` (`git submodule
absorbgitdirs`) so it matches the structure of a normally-added submodule.

This same script is also what Step 4 re-runs for already-initialized
submodules - see Step 4 for why it's safe to re-run at any point, including
when a submodule is mid-work on its own branch.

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
| rocAL       | MIVisionX (its `find_package(MIVisionX)`), which in turn needs RPP (see MIVisionX's row) |
| rocPyDecode | rocDecode **and** rocJPEG (it wraps both as Python bindings) |
| RPP         | none                                                           |
| rocCV       | none                                                           |
| rocDecode   | none                                                           |
| rocJPEG     | none                                                           |

**RPP -> MIVisionX -> rocAL is auto-wired, not just flagged.** Unlike the
generic "flag and ask" handling below, this specific chain is wired at
*build* time, not just checked: `coverage/rpp/run_coverage.sh` installs RPP
to `output/rpp/work/<ts>/install` (generating `rpp-config.cmake`);
`coverage/mivisionx/run_coverage.sh` auto-detects the latest such install and
passes `-Drpp_DIR=...` so `amd_rpp`/`vx_rpp` actually gets built (without this,
`vx_rpp` is silently excluded and rocAL's `find_package(MIVisionX)` fails
later, since its own `cmake/FindMIVisionX.cmake` module - not a MIVisionX-
exported Config package; MIVisionX has none - treats `libvx_rpp.so` as
required); `coverage/rocal/run_coverage.sh` then auto-detects the latest
*matching-backend* (`install-cpu` for its CPU pass, `install-hip` for its HIP
pass) MIVisionX install and passes `-DMIVisionX_PATH=...`. So running RPP then
MIVisionX then rocAL, in that order, with no extra setup, just works. Override
with `RPP_INSTALL_DIR` / `MIVISIONX_INSTALL_DIR` env vars if you need to point
at something other than "the latest run on this machine" (e.g. comparing
against an older install).

For every *other* dependency in the table above (not part of that chain):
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

Also confirm the submodules needed for this run are initialized and
up to date (if Step 0 was skipped, or it's been a while):

```bash
coverage/common/sync-submodules.sh                # all submodules, or:
coverage/common/sync-submodules.sh rocal roccv     # just the libraries in this run
```

This is safe to re-run at any point, including repeatedly across many
sessions - it does **not** blindly reset submodules to whatever commit the
superproject happens to have pinned. For each submodule it checks the
*actual current state* first:

- **Not yet cloned** - clones it (sparse, for the two monorepo
  submodules).
- **Clean working tree, on `develop`** - fetches and fast-forwards to the
  latest `origin/develop`. This is the expected common case.
- **Uncommitted changes, or checked out on any branch other than
  `develop`** (including detached HEAD) - **left completely untouched**,
  with a message explaining why. This is the case where someone has
  checked out a feature branch inside a submodule to add more tests or
  improve coverage - e.g. `git -C libs/rocCV checkout -b
  more-line-coverage`. Running this script (or the skill in general) must
  never silently detach HEAD away from that branch or discard that work;
  the coverage run will simply build/test against whatever is currently
  checked out, which is correct.

If you need to see *why* a submodule was skipped, `git -C libs/<name>
status` and `git -C libs/<name> branch --show-current` show exactly what
the script saw.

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
