#!/bin/bash
# Migration candidates shared by the provider test scripts.
#
# scripts/model-candidates.txt holds lines of `<provider> <kind> <model-id>`.
# model_candidates <provider> <kind> prints the matching ids, one per line.
# A missing file prints nothing. MODEL_CANDIDATES_FILE overrides the path.
# model_candidates_append <array> <provider> <kind> appends those ids to a
# bash array, skipping any id the array already holds. Safe under `set -u`
# when the array is empty (macOS bash 3.2: no mapfile, no associative arrays).

model_candidates() {
  local provider="${1:-}" kind="${2:-}" file line p k id
  if [[ -n "${MODEL_CANDIDATES_FILE:-}" ]]; then
    file="$MODEL_CANDIDATES_FILE"
  else
    file="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../model-candidates.txt"
  fi
  [[ -f "$file" ]] || return 0
  while IFS= read -r line || [[ -n "${line:-}" ]]; do
    line="${line%%#*}"
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    if [[ -z "$line" ]]; then
      continue
    fi
    read -r p k id _ <<< "$line"
    if [[ "${p:-}" == "$provider" && "${k:-}" == "$kind" && -n "${id:-}" ]]; then
      printf '%s\n' "$id"
    fi
  done < "$file"
  return 0
}

model_candidates_append() {
  local name="$1" provider="$2" kind="$3" id existing quoted _mc_e
  while IFS= read -r id || [[ -n "${id:-}" ]]; do
    if [[ -z "$id" ]]; then
      continue
    fi
    existing=0
    # ${arr[@]:+...} is the bash 3.2 empty-array guard: an empty array must not
    # expand under `set -u`, and must not become one empty word.
    # if/fi, not `[[ ]] && ... && break`: a failed test must never become the
    # status of the eval, which would abort callers running under `set -e`.
    eval "for _mc_e in \"\${${name}[@]:+\${${name}[@]}}\"; do
      if [[ \"\$_mc_e\" == $(printf '%q' "$id") ]]; then
        existing=1
        break
      fi
    done"
    if [[ "$existing" -eq 1 ]]; then
      continue
    fi
    printf -v quoted '%q' "$id"
    eval "${name}+=($quoted)"
  done < <(model_candidates "$provider" "$kind")
  return 0
}
