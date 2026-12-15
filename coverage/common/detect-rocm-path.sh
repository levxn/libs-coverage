#!/usr/bin/env bash
# detect-rocm-path.sh
#
# Determines ROCM_PATH (a ROCm install that ships amdclang/amdclang++/
# clang/clang++/llvm-profdata/llvm-cov) instead of hardcoding one box's
# install location. Meant to be `source`d from a per-library
# run_coverage.sh:
#
#   source "$(dirname "${BASH_SOURCE[0]}")/../common/detect-rocm-path.sh"
#
# On success, exports ROCM_PATH and returns/exits 0. Fallback chain:
#   1. An already-exported ROCM_PATH (manual override escape hatch).
#   2. Common install locations, in order: /opt/rocm, then any ~/rocm/*
#      -style local installs (most recently modified first).
#   3. Derive from `which hipcc` / `which amdclang++`, resolving the
#      install root two directories up from the binary (<root>/bin/hipcc).
#
# Whatever candidate is chosen is verified to actually contain the LLVM
# tools coverage needs (llvm-profdata, llvm-cov under lib/llvm/bin) before
# being accepted; otherwise the next candidate in the chain is tried.
#
# Safe to source multiple times / from multiple scripts in one run.

_rocm_path_has_llvm_tools() {
  local candidate="$1"
  [ -n "${candidate}" ] || return 1
  [ -x "${candidate}/lib/llvm/bin/llvm-profdata" ] || return 1
  [ -x "${candidate}/lib/llvm/bin/llvm-cov" ] || return 1
  return 0
}

detect_rocm_path() {
  # 1. Manual override already set - respect it as-is (but still sanity
  #    check so a stale/wrong override fails loudly rather than way later
  #    inside a multi-hour build).
  if [ -n "${ROCM_PATH:-}" ]; then
    if _rocm_path_has_llvm_tools "${ROCM_PATH}"; then
      echo "[detect-rocm-path] Using pre-set ROCM_PATH=${ROCM_PATH}" >&2
      export ROCM_PATH
      return 0
    else
      echo "[detect-rocm-path] WARNING: pre-set ROCM_PATH=${ROCM_PATH} does not" >&2
      echo "                    contain lib/llvm/bin/{llvm-profdata,llvm-cov} -" >&2
      echo "                    falling back to auto-detection." >&2
    fi
  fi

  local candidate=""

  # 2a. /opt/rocm (the standard system-wide install location)
  if [ -z "${candidate}" ] && _rocm_path_has_llvm_tools "/opt/rocm"; then
    candidate="/opt/rocm"
    echo "[detect-rocm-path] Detected via /opt/rocm" >&2
  fi

  # 2b. ~/rocm/* -style local installs (e.g. this box's ~/rocm/therock-10.3)
  if [ -z "${candidate}" ] && [ -d "${HOME}/rocm" ]; then
    local dir
    # Most recently modified first, so a freshly-built/updated install wins
    # over stale sibling directories.
    for dir in $(ls -1dt "${HOME}"/rocm/*/ 2>/dev/null); do
      dir="${dir%/}"
      if _rocm_path_has_llvm_tools "${dir}"; then
        candidate="${dir}"
        echo "[detect-rocm-path] Detected via ${HOME}/rocm/* (${dir})" >&2
        break
      fi
    done
  fi

  # 3. Derive from `which hipcc` / `which amdclang++`, resolving two
  #    directories up from the binary (<root>/bin/<tool> -> <root>).
  if [ -z "${candidate}" ]; then
    local tool_bin tool_root
    for tool_bin in "$(command -v hipcc 2>/dev/null)" "$(command -v amdclang++ 2>/dev/null)"; do
      [ -n "${tool_bin}" ] || continue
      tool_bin="$(readlink -f "${tool_bin}" 2>/dev/null || echo "${tool_bin}")"
      tool_root="$(cd "$(dirname "${tool_bin}")/.." && pwd)"
      if _rocm_path_has_llvm_tools "${tool_root}"; then
        candidate="${tool_root}"
        echo "[detect-rocm-path] Derived from $(basename "${tool_bin}") -> ${candidate}" >&2
        break
      fi
    done
  fi

  if [ -z "${candidate}" ]; then
    echo "[detect-rocm-path] ERROR: could not auto-detect a ROCm install with" >&2
    echo "                    lib/llvm/bin/{llvm-profdata,llvm-cov}. Checked" >&2
    echo "                    /opt/rocm, ${HOME}/rocm/*, and which hipcc/amdclang++." >&2
    echo "                    Set ROCM_PATH manually, e.g.:" >&2
    echo "                      export ROCM_PATH=/opt/rocm" >&2
    return 1
  fi

  ROCM_PATH="${candidate}"
  export ROCM_PATH
  echo "[detect-rocm-path] ROCM_PATH=${ROCM_PATH}" >&2
  return 0
}

detect_rocm_path || exit 1
