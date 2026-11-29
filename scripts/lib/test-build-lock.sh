#!/usr/bin/env bash
# Self-test for build-lock.sh — no Xcode involved.
#
#     bash scripts/lib/test-build-lock.sh
#
# A fake machine-slot on PATH appends its argv to $WORK/calls and exits with the code in
# $WORK/rc (default 0). Each case sources the helper in its own subshell.
set -uo pipefail
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$(mktemp -d /tmp/build-lock-test.XXXXXX)" || exit 1
trap 'rm -rf "$WORK"' EXIT

mkdir -p "$WORK/bin"
cat > "$WORK/bin/machine-slot" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$WORK/calls"
if [[ -f "$WORK/rc" ]]; then
  exit "\$(cat "$WORK/rc")"
fi
exit 0
EOF
chmod +x "$WORK/bin/machine-slot"

# Isolate from a real /tmp lock and from any machine-slot knobs in the environment.
# WAIT_SECONDS=0 so a leaked repo lock fails the next case at once instead of queueing.
unset MACHINE_SLOT BUILD_LOCK_SLOT_WAIT_SECONDS BUILD_LOCK_SLOT_WEIGHT || true
export BUILD_LOCK_DIR="$WORK/lock"
export BUILD_LOCK_MIN_FREE_GB=0
export BUILD_LOCK_WAIT_SECONDS=0
export PATH="$WORK/bin:${PATH:-/usr/bin:/bin}"

FAILED=0
check() { # check <name> <expected> <actual>
  if [[ "$2" == "$3" ]]; then echo "ok    $1 (=$3)"; else echo "FAIL  $1: expected $2, got $3"; FAILED=1; fi
}
calls_have() { grep -q -F -- "$1" "$WORK/calls" 2>/dev/null; }
call_count() { grep -c "^$1 " "$WORK/calls" 2>/dev/null || true; }
reset_calls() { : > "$WORK/calls"; rm -rf "$BUILD_LOCK_DIR"; }

# (a) slot granted: weight 2, pool heavy, a pid, then release removes the repo lock.
reset_calls
echo 0 > "$WORK/rc"
(
  source "$LIB_DIR/build-lock.sh"
  rc=0
  acquire_build_lock >"$WORK/a.out" 2>"$WORK/a.err" || rc=$?
  echo "$rc" > "$WORK/a.rc"
  if [[ -d "$BUILD_LOCK_DIR" ]]; then echo yes; else echo no; fi > "$WORK/a.held"
  release_build_lock
)
check "a acquire rc" 0 "$(cat "$WORK/a.rc")"
check "a one acquire" 1 "$(call_count acquire)"
if calls_have '--weight 2 --pool heavy'; then check "a weight and pool" 0 0; else check "a weight and pool" 0 1; fi
if calls_have '--pid '; then check "a pid present" 0 0; else check "a pid present" 0 1; fi
check "a lock held before release" yes "$(cat "$WORK/a.held")"
check "a one release" 1 "$(call_count release)"
if [[ -d "$BUILD_LOCK_DIR" ]]; then check "a lock gone" 0 1; else check "a lock gone" 0 0; fi

# (b) pool stayed busy: acquire returns 75 and the repo lock is dropped.
reset_calls
echo 75 > "$WORK/rc"
(
  source "$LIB_DIR/build-lock.sh"
  rc=0
  acquire_build_lock >"$WORK/b.out" 2>"$WORK/b.err" || rc=$?
  echo "$rc" > "$WORK/b.rc"
)
check "b acquire rc" 75 "$(cat "$WORK/b.rc")"
if [[ -d "$BUILD_LOCK_DIR" ]]; then check "b lock absent" 0 1; else check "b lock absent" 0 0; fi
if grep -q -F "The machine's heavy-job slots stayed busy for 1800s" "$WORK/b.err"; then
  check "b busy message" 0 0
else
  check "b busy message" 0 1
fi

# (c) tool broken: fail open, and release does not call machine-slot release.
reset_calls
echo 3 > "$WORK/rc"
(
  source "$LIB_DIR/build-lock.sh"
  rc=0
  acquire_build_lock >"$WORK/c.out" 2>"$WORK/c.err" || rc=$?
  echo "$rc" > "$WORK/c.rc"
  release_build_lock
)
check "c acquire rc" 0 "$(cat "$WORK/c.rc")"
check "c no release call" 0 "$(call_count release)"
if grep -q -F "machine-slot failed (exit 3)" "$WORK/c.err"; then
  check "c warning" 0 0
else
  check "c warning" 0 1
fi
if [[ -d "$BUILD_LOCK_DIR" ]]; then check "c repo lock released" 0 1; else check "c repo lock released" 0 0; fi

# (d) MACHINE_SLOT=off: repo lock only, no acquire call.
reset_calls
echo 99 > "$WORK/rc"
(
  source "$LIB_DIR/build-lock.sh"
  MACHINE_SLOT=off
  rc=0
  acquire_build_lock >"$WORK/d.out" 2>"$WORK/d.err" || rc=$?
  echo "$rc" > "$WORK/d.rc"
  if [[ -d "$BUILD_LOCK_DIR" ]]; then echo yes; else echo no; fi > "$WORK/d.held"
  release_build_lock
)
check "d acquire rc" 0 "$(cat "$WORK/d.rc")"
check "d no acquire call" 0 "$(call_count acquire)"
check "d repo lock taken" yes "$(cat "$WORK/d.held")"

# (e) no machine-slot on PATH: same as a missing binary, acquire still returns 0.
reset_calls
(
  export PATH="/usr/bin:/bin"
  if command -v machine-slot >/dev/null 2>&1; then
    echo 98 > "$WORK/e.rc"
    exit 0
  fi
  source "$LIB_DIR/build-lock.sh"
  rc=0
  acquire_build_lock >"$WORK/e.out" 2>"$WORK/e.err" || rc=$?
  echo "$rc" > "$WORK/e.rc"
  release_build_lock
)
check "e acquire rc" 0 "$(cat "$WORK/e.rc")"
check "e no acquire call" 0 "$(call_count acquire)"

# (f) BUILD_LOCK_SLOT_WEIGHT=1 is passed through.
reset_calls
echo 0 > "$WORK/rc"
(
  source "$LIB_DIR/build-lock.sh"
  BUILD_LOCK_SLOT_WEIGHT=1
  rc=0
  acquire_build_lock >"$WORK/f.out" 2>"$WORK/f.err" || rc=$?
  echo "$rc" > "$WORK/f.rc"
  release_build_lock
)
check "f acquire rc" 0 "$(cat "$WORK/f.rc")"
if calls_have '--weight 1'; then check "f weight 1" 0 0; else check "f weight 1" 0 1; fi
if calls_have '--weight 2'; then check "f not weight 2" 0 1; else check "f not weight 2" 0 0; fi

# (g) BUILD_LOCK_SLOT_WAIT_SECONDS=0 must reach machine-slot as --timeout 1 (0 means forever there).
reset_calls
echo 0 > "$WORK/rc"
(
  source "$LIB_DIR/build-lock.sh"
  BUILD_LOCK_SLOT_WAIT_SECONDS=0
  rc=0
  acquire_build_lock >"$WORK/g.out" 2>"$WORK/g.err" || rc=$?
  echo "$rc" > "$WORK/g.rc"
  release_build_lock
)
check "g acquire rc" 0 "$(cat "$WORK/g.rc")"
if calls_have '--timeout 1'; then check "g timeout 1" 0 0; else check "g timeout 1" 0 1; fi
if calls_have '--timeout 0'; then check "g not timeout 0" 0 1; else check "g not timeout 0" 0 0; fi

if (( FAILED == 0 )); then
  echo "all ok"
else
  echo "SOME CHECKS FAILED"
  exit 1
fi
