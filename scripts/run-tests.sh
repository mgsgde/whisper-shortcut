#!/bin/bash

# WhisperShortcut Test Runner
# Default is the hermetic (offline) test plan. Pass --live for live LLM and transcription roundtrips.
#
# Usage:
#   bash scripts/run-tests.sh              # hermetic (offline) plan — the default
#   bash scripts/run-tests.sh --live       # full plan incl. live, billable provider roundtrips (.env keys)
#   bash scripts/run-tests.sh --only ...   # filter; repeatable (works with or without --live)

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=lib/daily-app.sh
source "$SCRIPT_DIR/lib/daily-app.sh"
# shellcheck source=lib/build-lock.sh
source "$SCRIPT_DIR/lib/build-lock.sh"

# Children (xcodebuild, compilers) inherit this, so a local test run yields to the app
# the user is dictating with.
if [[ "${CI:-}" != true ]]; then
  renice -n 10 -p $$ >/dev/null 2>&1 || true
fi

# Hermetic (offline) is the default. --live opts into billable provider roundtrips.
# --hermetic is still accepted (now a no-op unless it follows --live; last flag wins).
HERMETIC_RUN=true
# One test is a legitimate thing to run. Without this option agents call xcodebuild directly for
# it and walk past the build lock, which is how two runs got around it on 2026-11-10. A --only run
# is a normal run with a filter, so it takes the lock like any other.
ONLY_TESTING=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --hermetic) HERMETIC_RUN=true ;;
    --live) HERMETIC_RUN=false ;;
    --only)
      if [[ $# -lt 2 || "$2" == -* ]]; then
        echo "--only needs a test identifier (Target, Target/Class or Target/Class/method)" >&2
        exit 1
      fi
      ONLY_TESTING+=("-only-testing:$2")
      shift
      ;;
    *)
      echo "Unknown argument: $1" >&2
      echo "  bash scripts/run-tests.sh              # hermetic (offline) plan — the default" >&2
      echo "  bash scripts/run-tests.sh --live       # full plan incl. live, billable provider roundtrips (.env keys)" >&2
      echo "  bash scripts/run-tests.sh --only ...   # filter; repeatable (works with or without --live)" >&2
      exit 1
      ;;
  esac
  shift
done

# Provider API keys come from the gitignored .env at repo root (same file the
# test-*-models.sh scripts use). Exporting them here means the xctest process
# inherits them, and KeychainManager's DEBUG env override picks them up — so the
# live roundtrip tests never touch the login Keychain (no macOS ACL prompt) and
# no secret ever lands in the committed .xctestplan. Tests for a provider whose
# key is absent simply skip.
#
# The default run is hermetic and skips this on purpose: CI has no .env, and live-network suites
# are filtered out of WhisperShortcut-Hermetic.xctestplan. Pass --live to load .env and run them.
# The test host is a new binary on every build, so a keychain read in it can never be trusted by
# the legacy item's ACL; KeychainManager makes such lookups fail instead of prompting. `.env` is
# gitignored, so a fresh git worktree starts without it, and KeychainManager.dotEnvValues reads the
# checkout's own `.env` (path from #filePath). Copy (never symlink) the main checkout's `.env`
# and refresh it when the main copy is newer, so a rotated key reaches every worktree
# (2026-11-30: the release worktree kept a revoked Google key and held the nightly release).
# Candidates: the git main worktree, and for a submodule inside a parent worktree (its own repo,
# so git names itself main) the parent's main-checkout `whisper-shortcut/.env`.
if [[ "$HERMETIC_RUN" != true && "${CI:-}" != true ]]; then
  MAIN_WT=$(git -C "$PROJECT_DIR" worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p')
  # In a submodule git lists its gitdir (.git/modules/...) as "main"; core.worktree (relative to
  # that gitdir) names the real checkout.
  CORE_WT=$(git -C "$MAIN_WT" config --get core.worktree 2>/dev/null || true)
  if [[ -n "$MAIN_WT" && -n "$CORE_WT" ]]; then
    MAIN_WT=$(cd "$MAIN_WT" && cd "$CORE_WT" && pwd) || true
  fi
  PARENT_ROOT="${PROJECT_DIR%%/.claude/worktrees/*}"
  CANDIDATES=("$MAIN_WT")
  [[ "$PARENT_ROOT" != "$PROJECT_DIR" ]] && CANDIDATES+=("$PARENT_ROOT/whisper-shortcut")
  for cand in "${CANDIDATES[@]}"; do
    if [[ -n "$cand" && "$cand" != "$PROJECT_DIR" && -f "$cand/.env" ]]; then
      if [[ ! -e "$PROJECT_DIR/.env" ]]; then
        cp -p "$cand/.env" "$PROJECT_DIR/.env"
        chmod 600 "$PROJECT_DIR/.env"
        echo "🔑 Copied .env from the main checkout so live tests find their keys without the keychain"
      elif ! cmp -s "$cand/.env" "$PROJECT_DIR/.env" && [[ "$cand/.env" -nt "$PROJECT_DIR/.env" ]]; then
        cp -p "$cand/.env" "$PROJECT_DIR/.env"
        chmod 600 "$PROJECT_DIR/.env"
        echo "🔑 Refreshed .env from the main checkout (the main copy is newer)"
      fi
      break
    fi
  done
fi

ENV_FILE="$PROJECT_DIR/.env"
if [[ "$HERMETIC_RUN" == true ]]; then
  export HERMETIC=1
  echo "ℹ️  Hermetic run — not loading .env; live-network tests are skipped."
  echo "ℹ️  Live provider roundtrips skipped — pass --live to run them (billable)."
elif [[ -f "$ENV_FILE" ]]; then
  # shellcheck disable=SC1090
  set -a; source "$ENV_FILE"; set +a
else
  echo "ℹ️  No .env at repo root — live tests that need keys will skip (test hosts never read the Keychain)."
fi

SCHEME="WhisperShortcut-AppStore"
if [[ "$HERMETIC_RUN" == true ]]; then
  TEST_PLAN="WhisperShortcut-Hermetic"
else
  TEST_PLAN="WhisperShortcut-AppStore"
fi
# Overridable so CI can pin a known path and upload the bundle as an artifact — a test-host
# crash puts its report inside here, and nowhere in the console output.
RESULT_BUNDLE="${RESULT_BUNDLE:-/tmp/WhisperShortcutTestResults-$(date +%s).xcresult}"

# Build into a derived-data directory of our own, inside this checkout.
#
# Without it, xcodebuild uses the shared ~/Library/Developer/Xcode/DerivedData, which every other
# checkout and every parallel agent session also builds into — and a build starting there cancels
# one already running: five consecutive runs died with "** BUILD INTERRUPTED **" on 2026-09-01
# while two other worktrees were building. It is not the app's derived data either
# (`build/DerivedData`, written by rebuild-and-restart.sh): sharing that would let a rebuild in
# THIS checkout interrupt a test run in the same way. Costs one cold build per checkout; `build/`
# is gitignored.
DERIVED_DATA="$PROJECT_DIR/build/DerivedData-tests"
DEFAULTS_DOMAIN="com.magnusgoedde.whispershortcut.dev"
DEFAULTS_SNAPSHOT=""
DEFAULTS_SNAPSHOTTED=0

# The app the user actually runs day-to-day is the default WhisperShortcut build
# produced by rebuild-and-restart.sh (fixed derivedData path). We relaunch it once
# tests finish so the user isn't left without a running app — see the EXIT trap below.
# Inside a .claude/worktrees/ checkout that is the MAIN checkout's build, never the
# worktree's: an app running from a worktree loses its binary (and its microphone —
# TCC can no longer resolve the process path) when the worktree is removed.
MAIN_ROOT="${PROJECT_DIR%%/.claude/worktrees/*}"
RELAUNCH_APP="$MAIN_ROOT/build/DerivedData/Build/Products/Debug/WhisperShortcut Dev.app"

echo "🧪 Running WhisperShortcut tests..."
echo "   Scheme:    $SCHEME"
echo "   Test plan: $TEST_PLAN"
echo ""

# Tests need the app stopped: a running instance can receive SIGTERM during XCTest
# bootstrap and exit before the test runner connects (FullApp's clean-shutdown handler).
# We relaunch it on EXIT regardless of whether the tests passed, so killing it here
# is non-destructive from the user's point of view. CI has no running app to restore.
# The installed /Applications release is never killed (kill_unprotected), so it needs no restore;
# only what was actually stopped comes back.
relaunch_app() {
  if [[ "${CI:-}" == "true" || "${KILLED_COUNT:-0}" -eq 0 ]]; then
    return 0
  fi
  # The bundle the user was running before we stopped it, if recorded; else the main build.
  local app; app="$(daily_app_or "$RELAUNCH_APP")"
  if [[ "$app" == /Applications/* ]] || pgrep -f "$app/Contents/MacOS" >/dev/null 2>&1; then
    return 0   # the release (never killed) or the target is already running
  fi
  if [[ -d "$app" ]]; then
    echo ""
    echo "🚀 Relaunching WhisperShortcut..."
    open -n "$app"
  else
    echo ""
    echo "ℹ️  No built app at $RELAUNCH_APP — run scripts/rebuild-and-restart.sh to build it. Skipping relaunch."
  fi
}

# Everything we know about a run that died *after* the tests, dumped to the console.
#
# The console is the only channel that survives this failure mode. When the test host will not
# exit, the run ends in "** BUILD INTERRUPTED **" and GitHub marks the step *cancelled* rather
# than failed — so `if: failure()` steps (crash reports, xcresult upload) are all skipped and the
# job carries no evidence at all. That cost several blind CI round-trips on 2026-09-06.
dump_teardown_evidence() {
  [[ "${CI:-}" == "true" ]] || return 0
  echo ""
  echo "──────── teardown evidence ────────"
  shopt -s nullglob
  local hangs=(
    "$HOME/Library/Containers/com.magnusgoedde.whispershortcut.dev/Data/Library/Logs/WhisperShortcut"/hang-*.txt
    "$HOME/Library/Containers/com.magnusgoedde.whispershortcut/Data/Library/Logs/WhisperShortcut"/hang-*.txt
    "$HOME/Library/Logs/WhisperShortcut"/hang-*.txt
  )
  if [[ ${#hangs[@]} -eq 0 ]]; then
    echo "No hang-*.txt captures — the main thread never missed a watchdog ping."
  else
    for f in "${hangs[@]}"; do
      echo "::group::$(basename "$f")"
      cat "$f"
      echo "::endgroup::"
    done
  fi
  echo "Test-host processes still alive:"
  pgrep -fl WhisperShortcut || echo "  none"
}

# Model-selection keys only. Called before relaunch so the Dev app reads the
# values from before the test host overwrote them. Must not abort the EXIT trap.
restore_dev_defaults() {
  if [[ "${DEFAULTS_SNAPSHOTTED:-0}" -eq 1 ]]; then
    python3 "$SCRIPT_DIR/lib/defaults-guard.py" restore "$DEFAULTS_DOMAIN" "$DEFAULTS_SNAPSHOT" || true
    rm -f "$DEFAULTS_SNAPSHOT" || true
  fi
}

on_exit() {
  # Lock first: a long relaunch or evidence dump must not keep the next run waiting.
  release_build_lock
  restore_dev_defaults || true
  dump_teardown_evidence
  relaunch_app
}
trap on_exit EXIT
# A cancelled step arrives as SIGINT/SIGTERM to the process group. Convert it into a normal exit
# so the EXIT trap above still runs and the evidence still lands in the log.
trap 'exit 130' INT
trap 'exit 143' TERM

# One Xcode run at a time on this Mac. The per-checkout DERIVED_DATA above stopped parallel runs
# from killing each other, but that was also the only thing limiting concurrency: on 2026-11-03
# seven runs were alive at once (load average 162 on 10 cores, swap 10.5 of 11 GB), and the oldest
# had 18 seconds of CPU after 14 minutes 48 seconds. The machine has room for exactly one run, so
# this is a real lock now. CI is skipped: a GitHub runner is one job on an isolated machine, there
# is nothing to serialize against and a lock could only wedge the run.
# Taken BEFORE the app is killed below: acquiring after would stop the user's app and then sit
# waiting for the lock with no app running. Exit 75 (EX_TEMPFAIL) is passed on unchanged so a
# caller can tell "another run holds the machine" from "tests failed"; nothing was stopped yet,
# so there is nothing to restore.
if [[ "${CI:-}" != "true" ]]; then
  lock_rc=0
  acquire_build_lock || lock_rc=$?
  [[ "$lock_rc" -eq 0 ]] || exit "$lock_rc"
fi

if [[ "${CI:-}" != "true" ]]; then
  # Never take a recording meeting down for a test run (2026-10-20 incident). Refusing here kills
  # nothing, so KILLED_COUNT stays 0 and the EXIT trap relaunches nothing.
  bash "$SCRIPT_DIR/meeting-guard.sh" --dev-only || exit 1
  # Exact process name, never a command-line match: `pkill -f WhisperShortcut` also matched a
  # concurrent xcodebuild in another worktree (its args contain the project path), so two
  # sessions testing at once SIGTERMed each other's build (queue #13, 2026-09-19).
  record_daily_app
  kill_unprotected -x "WhisperShortcut Dev"
  kill_unprotected -x "WhisperShortcut"
  sleep 1
fi

cd "$PROJECT_DIR"

# Serialize: Shortcut display calls TISCopyCurrentKeyboardLayoutInputSource,
# which HIToolbox aborts if two threads hit it at once.
XCODEBUILD_ARGS=(
  test
  -scheme "$SCHEME"
  -testPlan "$TEST_PLAN"
  -destination 'platform=macOS'
  -derivedDataPath "$DERIVED_DATA"
  -resultBundlePath "$RESULT_BUNDLE"
  -skipPackagePluginValidation
  -parallel-testing-enabled NO
)

if [[ "$HERMETIC_RUN" == true ]]; then
  # Pin check (same flag the release archive uses) plus ad-hoc sign so CI
  # does not need a Developer ID or any repository secret.
  XCODEBUILD_ARGS+=(
    -disableAutomaticPackageResolution
    CODE_SIGN_IDENTITY=-
    CODE_SIGNING_REQUIRED=NO
    DEVELOPMENT_TEAM=
  )
fi

if (( ${#ONLY_TESTING[@]} > 0 )); then
  XCODEBUILD_ARGS+=("${ONLY_TESTING[@]}")
fi

# The test host shares the UserDefaults domain of the daily "WhisperShortcut Dev"
# app (com.magnusgoedde.whispershortcut.dev). Tests write offline models through
# UserDefaults.standard because the host cannot read the keychain. On 2026-11-17
# a run at 13:20 switched a live meeting's chat to the offline model. The guarded
# key set is narrow on purpose, so a still-running protected Dev app's other
# state is never rolled back.
if [[ "${CI:-}" != "true" ]]; then
  DEFAULTS_SNAPSHOT=$(mktemp "${TMPDIR:-/tmp}/ws-test-defaults.XXXXXX")
  python3 "$SCRIPT_DIR/lib/defaults-guard.py" snapshot "$DEFAULTS_DOMAIN" "$DEFAULTS_SNAPSHOT" \
    && [[ -s "$DEFAULTS_SNAPSHOT" ]] && DEFAULTS_SNAPSHOTTED=1 || true
fi

xcodebuild "${XCODEBUILD_ARGS[@]}"

echo ""
echo "✅ All tests passed."
echo "   Results: $RESULT_BUNDLE"
