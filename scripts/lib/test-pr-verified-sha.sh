#!/usr/bin/env bash
# Self-test for pr_verified_sha: no network. Builds throwaway repos under mktemp.
#     bash scripts/lib/test-pr-verified-sha.sh
set -uo pipefail
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=daily-app.sh
source "$LIB_DIR/daily-app.sh"
WORK="$(cd "$(mktemp -d /tmp/pr-verified-sha-test.XXXXXX)" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT
FAILED=0
check() { if [[ "$2" == "$3" ]]; then echo "ok    $1 (=$3)"; else echo "FAIL  $1: expected '$2', got '$3'"; FAILED=1; fi; }
G=(git -c user.email=t@t -c user.name=t -c init.defaultBranch=main)

# Stub gh: answers from files under $WORK, counts calls, never talks to the network.
mkdir -p "$WORK/bin" "$WORK/home/.local/bin"
cat > "$WORK/bin/gh" <<'EOF'
#!/bin/bash
count_file="${GH_STUB_COUNT:?}"
n=0
[[ -f "$count_file" ]] && n=$(cat "$count_file")
echo $((n + 1)) > "$count_file"
[[ -n "${GH_STUB_LOG:-}" ]] && printf '%s\n' "$*" >> "$GH_STUB_LOG"
if [[ -f "${GH_STUB_FAIL:-}" ]]; then
  exit 1
fi
if [[ "${1:-}" == repo && "${2:-}" == view ]]; then
  echo "owner/repo"
  exit 0
fi
event="" commit="" status="" prev=""
for arg in "$@"; do
  case "$prev" in
    --event) event="$arg" ;;
    --commit) commit="$arg" ;;
    --status) status="$arg" ;;
  esac
  prev="$arg"
done
if [[ "$event" == pull_request ]]; then
  if grep -qx "$commit" "${GH_STUB_PR_GREEN:-/dev/null}" 2>/dev/null; then
    echo 1
  else
    echo 0
  fi
  exit 0
fi
if [[ "$event" == push && -z "$commit" && "$status" == success ]]; then
  if [[ -f "${GH_STUB_PUSH_GREEN:-}" ]]; then
    cat "$GH_STUB_PUSH_GREEN"
  fi
  exit 0
fi
if [[ "$event" == push ]]; then
  conc=""
  if [[ -f "${GH_STUB_PUSH:-}" ]]; then
    conc=$(awk -v c="$commit" '$1==c {print $2; exit}' "$GH_STUB_PUSH")
  fi
  echo "$conc"
  exit 0
fi
exit 0
EOF
chmod +x "$WORK/bin/gh"
cp "$WORK/bin/gh" "$WORK/home/.local/bin/gh"
export PATH="$WORK/bin:${PATH:-/usr/bin:/bin}"
export GH_STUB_COUNT="$WORK/gh-calls"
export GH_STUB_PR_GREEN="$WORK/pr-green"
export GH_STUB_PUSH="$WORK/push-conc"
export GH_STUB_FAIL="$WORK/gh-fail"
export GH_STUB_PUSH_GREEN="$WORK/push-green-sha"
export GH_STUB_LOG="$WORK/gh-log"
REPO_SLUG="owner/repo"

gh_calls() { local n=0; [[ -f "$GH_STUB_COUNT" ]] && n=$(cat "$GH_STUB_COUNT"); echo "$n"; }
reset_gh() {
  echo 0 > "$GH_STUB_COUNT"
  : > "$GH_STUB_PR_GREEN"
  : > "$GH_STUB_PUSH"
  : > "$GH_STUB_PUSH_GREEN"
  : > "$GH_STUB_LOG"
  rm -f "$GH_STUB_FAIL"
}
probe() {
  local out rc
  out="$(pr_verified_sha "$1" "$REPO_SLUG" "$2")"
  rc=$?
  echo "$rc ${out}"
}

# Fresh repo: empty init commit A on main, origin/main -> A.
new_repo() {
  local dir="$1"
  rm -rf "$dir"
  mkdir -p "$dir"
  "${G[@]}" -C "$dir" init -q
  "${G[@]}" -C "$dir" commit -q --allow-empty -m A
  "${G[@]}" -C "$dir" update-ref refs/remotes/origin/main HEAD
}

# Up-to-date PR branch from current main, one commit, merge --no-ff. Sets MERGE_SHA PR_SHA BASE_SHA.
merge_up_to_date_pr() {
  local dir="$1"
  BASE_SHA=$("${G[@]}" -C "$dir" rev-parse HEAD)
  "${G[@]}" -C "$dir" checkout -q -b pr
  echo pr > "$dir/pr.txt"
  "${G[@]}" -C "$dir" add pr.txt
  "${G[@]}" -C "$dir" commit -q -m pr
  PR_SHA=$("${G[@]}" -C "$dir" rev-parse HEAD)
  "${G[@]}" -C "$dir" checkout -q main
  "${G[@]}" -C "$dir" merge -q --no-ff -m "Merge pull request" pr
  MERGE_SHA=$("${G[@]}" -C "$dir" rev-parse HEAD)
  "${G[@]}" -C "$dir" update-ref refs/remotes/origin/main HEAD
}

# --- 1. up-to-date PR merged with --no-ff, PR run green, push run pending -> M
reset_gh
new_repo "$WORK/r1"
merge_up_to_date_pr "$WORK/r1"
echo "$PR_SHA" > "$GH_STUB_PR_GREEN"
check "1 up-to-date PR, push pending" "0 $MERGE_SHA" "$(probe "$WORK/r1" "$BASE_SHA")"

# --- 2. same, push run conclusion failure -> empty
reset_gh
echo "$PR_SHA" > "$GH_STUB_PR_GREEN"
echo "$MERGE_SHA failure" > "$GH_STUB_PUSH"
check "2 push run failure" "0 " "$(probe "$WORK/r1" "$BASE_SHA")"

# --- 3. same, PR run not green -> empty
reset_gh
: > "$GH_STUB_PR_GREEN"
check "3 PR run not green" "0 " "$(probe "$WORK/r1" "$BASE_SHA")"

# --- 4. PR behind main (P1 not ancestor of P2) -> empty, zero gh calls
reset_gh
new_repo "$WORK/r4"
BASE_SHA=$("${G[@]}" -C "$WORK/r4" rev-parse HEAD)
"${G[@]}" -C "$WORK/r4" checkout -q -b pr
echo pr > "$WORK/r4/pr.txt"
"${G[@]}" -C "$WORK/r4" add pr.txt
"${G[@]}" -C "$WORK/r4" commit -q -m pr
PR_SHA=$("${G[@]}" -C "$WORK/r4" rev-parse HEAD)
"${G[@]}" -C "$WORK/r4" checkout -q main
echo main > "$WORK/r4/main.txt"
"${G[@]}" -C "$WORK/r4" add main.txt
"${G[@]}" -C "$WORK/r4" commit -q -m main-ahead
"${G[@]}" -C "$WORK/r4" merge -q --no-ff -m "Merge pull request" pr
"${G[@]}" -C "$WORK/r4" update-ref refs/remotes/origin/main HEAD
GREEN4=$("${G[@]}" -C "$WORK/r4" rev-parse HEAD^1)
echo "$PR_SHA" > "$GH_STUB_PR_GREEN"
check "4 PR behind main" "0 " "$(probe "$WORK/r4" "$GREEN4")"
check "4 zero gh calls" "0" "$(gh_calls)"

# --- 5. merge commit whose tree was altered (trees differ) -> empty, zero gh calls
reset_gh
new_repo "$WORK/r5"
merge_up_to_date_pr "$WORK/r5"
p1=$("${G[@]}" -C "$WORK/r5" rev-parse "$MERGE_SHA^1")
p2=$("${G[@]}" -C "$WORK/r5" rev-parse "$MERGE_SHA^2")
echo altered > "$WORK/r5/altered.txt"
"${G[@]}" -C "$WORK/r5" add altered.txt
tree=$("${G[@]}" -C "$WORK/r5" write-tree)
altered=$("${G[@]}" -C "$WORK/r5" commit-tree "$tree" -p "$p1" -p "$p2" -m "altered merge")
"${G[@]}" -C "$WORK/r5" reset -q --hard "$altered"
"${G[@]}" -C "$WORK/r5" update-ref refs/remotes/origin/main HEAD
echo "$PR_SHA" > "$GH_STUB_PR_GREEN"
check "5 altered merge tree" "0 " "$(probe "$WORK/r5" "$BASE_SHA")"
check "5 zero gh calls" "0" "$(gh_calls)"

# --- 6. direct commit on main (one parent) on top of a qualifying M -> M
reset_gh
new_repo "$WORK/r6"
merge_up_to_date_pr "$WORK/r6"
echo "$PR_SHA" > "$GH_STUB_PR_GREEN"
echo direct > "$WORK/r6/direct.txt"
"${G[@]}" -C "$WORK/r6" add direct.txt
"${G[@]}" -C "$WORK/r6" commit -q -m direct
"${G[@]}" -C "$WORK/r6" update-ref refs/remotes/origin/main HEAD
check "6 direct commit on qualifying M" "0 $MERGE_SHA" "$(probe "$WORK/r6" "$BASE_SHA")"

# --- 7. GREEN_SHA equals origin/main -> empty, zero gh calls
reset_gh
new_repo "$WORK/r7"
merge_up_to_date_pr "$WORK/r7"
echo "$PR_SHA" > "$GH_STUB_PR_GREEN"
check "7 GREEN_SHA equals origin/main" "0 " "$(probe "$WORK/r7" "$MERGE_SHA")"
check "7 zero gh calls" "0" "$(gh_calls)"

# --- 8. gh failing (stub exits 1) -> empty, function returns 0
reset_gh
new_repo "$WORK/r8"
merge_up_to_date_pr "$WORK/r8"
echo "$PR_SHA" > "$GH_STUB_PR_GREEN"
touch "$GH_STUB_FAIL"
check "8 gh failing" "0 " "$(probe "$WORK/r8" "$BASE_SHA")"

# --- 9-11. end-to-end: real scripts/dev-daily.sh status against a throwaway repo.
# HOME is a scratch dir so the script's PATH re-export finds the gh stub at
# $HOME/.local/bin/gh. Compare the sha on the `green CI:` line.
E2E="$WORK/e2e"
new_repo "$E2E"
merge_up_to_date_pr "$E2E"
"${G[@]}" clone -q --bare "$E2E" "$WORK/e2e.git"
"${G[@]}" -C "$E2E" remote add origin "$WORK/e2e.git"
mkdir -p "$E2E/scripts/lib"
cp "$LIB_DIR/../dev-daily.sh" "$E2E/scripts/dev-daily.sh"
cp "$LIB_DIR/daily-app.sh" "$E2E/scripts/lib/daily-app.sh"

status_green() {
  local out
  out=$(HOME="$WORK/home" bash "$E2E/scripts/dev-daily.sh" status)
  printf '%s\n' "$out" | awk '/^green CI:/{print $3; exit}'
}

# --- 9. push green = base, PR run green -> merge sha
reset_gh
echo "$PR_SHA" > "$GH_STUB_PR_GREEN"
echo "$BASE_SHA" > "$GH_STUB_PUSH_GREEN"
check "9 e2e push green=base, PR green" "$MERGE_SHA" "$(status_green)"

# --- 10. same, with strict-ci-gate present -> base sha
reset_gh
echo "$PR_SHA" > "$GH_STUB_PR_GREEN"
echo "$BASE_SHA" > "$GH_STUB_PUSH_GREEN"
mkdir -p "$E2E/build/dev-daily"
touch "$E2E/build/dev-daily/strict-ci-gate"
check "10 e2e strict-ci-gate" "$BASE_SHA" "$(status_green)"
rm -f "$E2E/build/dev-daily/strict-ci-gate"

# --- 11. push green = merge sha -> merge sha, and no gh call with --event pull_request
reset_gh
echo "$PR_SHA" > "$GH_STUB_PR_GREEN"
echo "$MERGE_SHA" > "$GH_STUB_PUSH_GREEN"
check "11 e2e push green=merge" "$MERGE_SHA" "$(status_green)"
if grep -q -- '--event pull_request' "$GH_STUB_LOG"; then
  check "11 no pull_request gh call" "none" "called"
else
  check "11 no pull_request gh call" "none" "none"
fi

exit "$FAILED"
