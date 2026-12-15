#!/usr/bin/env bash
# sync-submodules.sh
#
# Safely initializes/updates this repo's 6 git submodules. Replaces a bare
# `git submodule update --init --recursive` call, which is NOT sufficient
# here for two reasons:
#
# 1. Sparse-checkout + partial-clone-filter for the two monorepo
#    submodules (libs/rocm-libraries -> projects/rpp only; libs/rocm-systems
#    -> projects/rocjpeg + projects/rocdecode only) is PURE LOCAL git state
#    (.git/info/sparse-checkout, remote.origin.partialclonefilter) - git has
#    no way to transmit either via .gitmodules or any other tracked file.
#    A bare `git submodule update --init` on a fresh clone/machine does a
#    full, non-sparse clone of both monorepos instead. This script
#    reconstructs that local sparse config itself, on whichever machine
#    it's run, so a fresh clone behaves the same as the machine this was
#    first set up on.
#
# 2. `git submodule update` (no --merge/--rebase) always hard-checks-out
#    whatever commit SHA is pinned in the superproject's index, in detached
#    HEAD. If a submodule is currently checked out on a DIFFERENT branch
#    (e.g. someone created a feature branch inside libs/rocCV to add more
#    tests and improve coverage) or has uncommitted changes, blindly
#    running `update` either fails (uncommitted changes - the safer
#    failure) or silently detaches HEAD, abandoning that branch's checked-
#    out state without asking (nothing is deleted, but the submodule no
#    longer reflects the work in progress). This script checks each
#    submodule's actual state FIRST:
#      - not yet cloned           -> clone it (sparse, for the 2 monorepos)
#      - on `develop`, clean      -> fast-forward to latest origin/develop
#      - on any OTHER branch,
#        or has uncommitted changes -> LEFT ALONE, reported, not touched
#    This intentionally does not compare against the superproject's pinned
#    SHA - these submodules are meant to track `develop` as a living
#    checkout (per this project's own setup), not a frozen snapshot, so a
#    clean `develop` checkout being ahead of the pinned SHA is expected and
#    fine to fast-forward; a non-develop branch is the real signal that
#    someone is intentionally mid-work and must not be touched.
#
# Usage:
#   coverage/common/sync-submodules.sh                 # all 6 submodules
#   coverage/common/sync-submodules.sh rpp rocal        # just these libraries
#   coverage/common/sync-submodules.sh libs/rocCV       # raw submodule path also accepted
#
# Safe to re-run any time; idempotent; never force-overwrites local work.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
cd "${REPO_ROOT}"

# path -> remote URL (must match .gitmodules)
declare -A SUBMODULE_URL=(
  [libs/MIVisionX]="https://github.com/ROCm/MIVisionX.git"
  [libs/rocAL]="https://github.com/ROCm/rocAL.git"
  [libs/rocCV]="https://github.com/ROCm/rocCV.git"
  [libs/rocPyDecode]="https://github.com/ROCm/rocPyDecode.git"
  [libs/rocm-libraries]="https://github.com/ROCm/rocm-libraries.git"
  [libs/rocm-systems]="https://github.com/ROCm/rocm-systems.git"
)

# path -> non-cone sparse-checkout pattern. Only the 2 monorepo submodules
# need this; absent from this map means "full checkout".
declare -A SPARSE_PATTERN=(
  [libs/rocm-libraries]=$'/*\n!/*/\n/projects/\n!/projects/*/\n/projects/rpp/'
  [libs/rocm-systems]=$'/*\n!/*/\n/projects/\n!/projects/*/\n/projects/rocdecode/\n/projects/rocjpeg/'
)

ALL_PATHS=(libs/MIVisionX libs/rocAL libs/rocCV libs/rocPyDecode libs/rocm-libraries libs/rocm-systems)

# Library-key (as used in skills/run-coverage/SKILL.md and dashboard/
# gen_dashboard.py) -> submodule path. rocjpeg and rocdecode share one
# submodule (rocm-systems), so requesting either (or both) resolves to the
# same path once, deduplicated below.
declare -A KEY_TO_PATH=(
  [rpp]="libs/rocm-libraries"
  [mivisionx]="libs/MIVisionX"
  [rocal]="libs/rocAL"
  [roccv]="libs/rocCV"
  [rocjpeg]="libs/rocm-systems"
  [rocdecode]="libs/rocm-systems"
  [rocpydecode]="libs/rocPyDecode"
)

resolve_one() {
  local arg="$1"
  case "${arg}" in
    libs/*) echo "${arg}" ;;
    *)
      local lc="${arg,,}"
      if [ -n "${KEY_TO_PATH[${lc}]:-}" ]; then
        echo "${KEY_TO_PATH[${lc}]}"
      else
        echo "libs/${arg}"
      fi
      ;;
  esac
}

if [ "$#" -eq 0 ]; then
  TARGET_PATHS=("${ALL_PATHS[@]}")
else
  declare -A seen=()
  TARGET_PATHS=()
  for arg in "$@"; do
    p="$(resolve_one "${arg}")"
    if [ -z "${seen[${p}]:-}" ]; then
      TARGET_PATHS+=("${p}")
      seen[${p}]=1
    fi
  done
fi

echo "git submodule init (registers URLs only - no clone/checkout yet)"
git submodule init -- "${TARGET_PATHS[@]}"
echo

FAILED=()
for path in "${TARGET_PATHS[@]}"; do
  echo "--- ${path} ---"
  url="${SUBMODULE_URL[${path}]:-}"
  if [ -z "${url}" ]; then
    echo "ERROR: ${path} is not a known submodule (check spelling / see .gitmodules)." >&2
    FAILED+=("${path}")
    continue
  fi

  if [ ! -e "${path}/.git" ]; then
    echo "Not yet cloned - cloning now."
    pattern="${SPARSE_PATTERN[${path}]:-}"
    rm -rf "${path}"
    mkdir -p "$(dirname "${path}")"

    # Find this submodule's registered name (used for .git/modules/<name>).
    # .gitmodules is inconsistent in this repo: some entries are keyed by
    # full path (e.g. "libs/rocAL"), others by bare name (e.g.
    # "rocm-systems") - so look it up by matching the `path =` value
    # instead of guessing from the path string.
    name="$(git config -f .gitmodules --get-regexp '^submodule\..*\.path$' \
            | awk -v p="${path}" '$2==p{print $1}' \
            | sed -E 's/^submodule\.(.*)\.path$/\1/')"

    # If the working-tree .git was just confirmed absent above, any
    # leftover .git/modules/<name> from a prior `git submodule deinit`
    # (deinit preserves the absorbed gitdir for reuse) is orphaned - clear
    # it so `absorbgitdirs` has a clean target instead of failing with
    # "Directory not empty".
    if [ -n "${name}" ] && [ -d ".git/modules/${name}" ]; then
      echo "Clearing stale .git/modules/${name} left over from a previous deinit."
      rm -rf ".git/modules/${name}"
    fi

    if [ -n "${pattern}" ]; then
      git clone --filter=blob:none --no-checkout "${url}" "${path}"
      (
        cd "${path}"
        git sparse-checkout init --no-cone
        printf '%s\n' "${pattern}" > .git/info/sparse-checkout
        git checkout develop
      )
    else
      git clone --branch develop "${url}" "${path}"
    fi
    # Fold this submodule's gitdir into the superproject's .git/modules/,
    # same as a normal `git submodule update` would, instead of leaving a
    # standalone .git/ inside the submodule path. Check the exit status
    # explicitly - absorbgitdirs can fail (e.g. target dir not empty) and
    # must not be silently reported as success.
    if git submodule absorbgitdirs -- "${path}"; then
      echo "Cloned and absorbed."
    else
      echo "WARNING: clone succeeded but absorbgitdirs failed - ${path} is" >&2
      echo "         functional but has a standalone .git/ dir instead of" >&2
      echo "         being folded into .git/modules/. Safe to use as-is;" >&2
      echo "         re-run this script, or run" >&2
      echo "         'git submodule absorbgitdirs -- ${path}' manually, to retry." >&2
      FAILED+=("${path}")
    fi
    continue
  fi

  branch="$(git -C "${path}" branch --show-current)"
  dirty="$(git -C "${path}" status --porcelain | wc -l)"

  if [ "${dirty}" -ne 0 ]; then
    echo "SKIPPED: has uncommitted changes - left exactly as-is."
    echo "         (run 'git -C ${path} status' to see what's pending)"
    continue
  fi
  if [ -z "${branch}" ]; then
    echo "SKIPPED: detached HEAD, no local changes - left as-is."
    echo "         (run 'git -C ${path} checkout develop' yourself if you want to re-sync)"
    continue
  fi
  if [ "${branch}" != "develop" ]; then
    echo "SKIPPED: checked out on branch '${branch}', not develop - left as-is."
    echo "         (assuming this is intentional work in progress; coverage will build"
    echo "         against whatever is currently checked out here, which is correct)"
    continue
  fi

  echo "On develop, clean - fetching + fast-forwarding to latest origin/develop."
  if git -C "${path}" fetch origin develop --quiet \
     && git -C "${path}" merge --ff-only origin/develop --quiet; then
    echo "Synced to $(git -C "${path}" rev-parse --short HEAD)."
  else
    echo "WARNING: fetch/fast-forward failed - left as-is, check manually." >&2
    FAILED+=("${path}")
  fi
done

echo
if [ "${#FAILED[@]}" -gt 0 ]; then
  echo "Done, with issues: ${FAILED[*]}" >&2
  exit 1
fi
echo "Done."
