#!/usr/bin/env bash
# detect-gpu-target.sh
#
# Determines the GPU_TARGETS value (e.g. "gfx950", "gfx1100") to pass to
# CMake for a HIP-backed coverage build, instead of hardcoding one box's
# architecture. Meant to be `source`d from a per-library run_coverage.sh:
#
#   source "$(dirname "${BASH_SOURCE[0]}")/../common/detect-gpu-target.sh"
#
# On success, exports GPU_TARGETS and returns/exits 0. Fallback chain:
#   1. An already-exported GPU_TARGETS (manual override escape hatch).
#   2. `offload-arch` (ships with ROCm, returns one gfxNNN per GPU/GCD,
#      no text-parsing required).
#   3. `rocm_agent_enumerator` (also ships with ROCm, same clean output).
#   4. Raw `rocminfo` parse, matching only the top-level agent field
#      `  Name:  gfxNNN`, not the deeper ISA line
#      (`amdgcn-amd-amdhsa--gfxNNN:...`).
#
# In all cases the result is deduplicated with `sort -u`. If more than one
# distinct architecture is found (a genuinely heterogeneous multi-GPU box),
# this script refuses to silently pick one - it prints every architecture
# found and asks the caller to set GPU_TARGETS manually.
#
# Safe to source multiple times / from multiple scripts in one run.

detect_gpu_target() {
  # 1. Manual override already set - respect it as-is.
  if [ -n "${GPU_TARGETS:-}" ]; then
    echo "[detect-gpu-target] Using pre-set GPU_TARGETS=${GPU_TARGETS}" >&2
    return 0
  fi

  local archs=""

  # 2. offload-arch
  if command -v offload-arch >/dev/null 2>&1; then
    archs="$(offload-arch 2>/dev/null | grep -E '^gfx[0-9a-fA-F]+' | sort -u)"
    if [ -n "${archs}" ]; then
      echo "[detect-gpu-target] Detected via offload-arch" >&2
    fi
  fi

  # 3. rocm_agent_enumerator
  if [ -z "${archs}" ] && command -v rocm_agent_enumerator >/dev/null 2>&1; then
    archs="$(rocm_agent_enumerator 2>/dev/null | grep -E '^gfx[0-9a-fA-F]+' | sort -u)"
    if [ -n "${archs}" ]; then
      echo "[detect-gpu-target] Detected via rocm_agent_enumerator" >&2
    fi
  fi

  # 4. Raw rocminfo parse - top-level "  Name:  gfxNNN" agent field only.
  if [ -z "${archs}" ] && command -v rocminfo >/dev/null 2>&1; then
    archs="$(rocminfo 2>/dev/null \
      | awk '/^[[:space:]]*Name:[[:space:]]*gfx[0-9a-fA-F]+[[:space:]]*$/ {print $2}' \
      | sort -u)"
    if [ -n "${archs}" ]; then
      echo "[detect-gpu-target] Detected via rocminfo (raw parse fallback)" >&2
    fi
  fi

  if [ -z "${archs}" ]; then
    echo "[detect-gpu-target] ERROR: could not auto-detect a GPU architecture." >&2
    echo "                    None of offload-arch, rocm_agent_enumerator, or rocminfo" >&2
    echo "                    produced a usable gfxNNN value. Set GPU_TARGETS manually," >&2
    echo "                    e.g.: export GPU_TARGETS=gfx950" >&2
    return 1
  fi

  local n_archs
  n_archs="$(echo "${archs}" | wc -l)"
  if [ "${n_archs}" -gt 1 ]; then
    echo "[detect-gpu-target] ERROR: multiple distinct GPU architectures detected on" >&2
    echo "                    this machine:" >&2
    echo "${archs}" | sed 's/^/                      - /' >&2
    echo "                    Refusing to silently pick one. Set GPU_TARGETS manually" >&2
    echo "                    to whichever architecture you want this coverage run to" >&2
    echo "                    target, e.g.: export GPU_TARGETS=gfx950" >&2
    return 1
  fi

  GPU_TARGETS="${archs}"
  export GPU_TARGETS
  echo "[detect-gpu-target] GPU_TARGETS=${GPU_TARGETS}" >&2
  return 0
}

detect_gpu_target || exit 1
