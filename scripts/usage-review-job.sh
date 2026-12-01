#!/bin/bash

# Usage-review staging for WhisperShortcut.
#
# Stages the review window (default 31 days) from the release and Dev containers into
# build/usage-review-staging/ and counts it. The Claude Desktop scheduled task
# `whispershortcut-nutzungs-review` (first Tuesday 11:25, 13:25 catch-up) runs this script and then
# judges in the same session, following .cursor/commands/review-usage.md. Since 2026-12-01 there is
# no launchd job, no headless Claude pass and no mail; scripts/merge-train/stale-prs.sh warns after
# 40 days without a run.
#
# It runs locally because the data only exists here: the JSONL lives in the sandboxed container
# under ~/Library/Containers, is never committed and never leaves the machine.
#
# The copy exists because of macOS TCC: bash has the Full Disk Access grant, a sandboxed reader
# does not, and a read it is not allowed to make hangs instead of failing. So bash copies, and the
# reading side only ever touches the copy. See section 1.

# Usage: usage-review-job.sh [--days N]
#   --days N    review window in days (default 31)

set -uo pipefail
export PATH="$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin"

DAYS=31
while [ $# -gt 0 ]; do
  case "$1" in
    --days) shift; DAYS="${1:-31}" ;;
    *) echo "unknown flag: $1"; exit 2 ;;
  esac
  shift
done

REPO="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO" || exit 1

# Overridable so the permission-denied path can be exercised against a fixture without waiting for
# a real TCC denial — that path is the one that must never fail silently, so it must be testable.
CONTEXT_DIR="${REVIEW_CONTEXT_DIR:-$HOME/Library/Containers/com.magnusgoedde.whispershortcut/Data/Library/Application Support/WhisperShortcut/UserContext}"
# The daily instance is the Dev build, not the release. Since 2026-11-18 the release container
# held ~13 % of real use (run 14). `-` not `:-`: an empty REVIEW_DEV_CONTEXT_DIR disables it
# (fixtures and a single-container run). A missing Dev directory is normal for other users and CI.
DEV_CONTEXT_DIR="${REVIEW_DEV_CONTEXT_DIR-$HOME/Library/Containers/com.magnusgoedde.whispershortcut.dev/Data/Library/Application Support/WhisperShortcut/UserContext}"
# The reading side never touches either container itself — bash copies the window here first. See section 1.
STAGING="$REPO/build/usage-review-staging"
STAMP="$(date +%Y-%m-%d)"
# Digests quote real transcript fragments — private parent repo only, never the public app repo.
BUSINESS_DIR="${WS_BUSINESS_DIR:-$REPO/../business}"
REVIEW_DIR="$BUSINESS_DIR/usage-reviews"
DIGEST="$REVIEW_DIR/$STAMP-review.md"
if [ ! -d "$BUSINESS_DIR" ]; then
  echo "ERROR: no private business dir at $BUSINESS_DIR — usage digests quote real transcripts"
  echo "and must never land in the public app repo. Aborting."
  exit 1
fi
mkdir -p "$REVIEW_DIR"

# Reporting helpers are defined up here, not next to their first use, because the earliest thing
# that can go wrong (an unreadable container) has to be able to report loudly too.
notify() {
  osascript -e "display notification \"$(printf '%s' "$2" | sed 's/"/\\"/g')\" with title \"$1\"" \
    >/dev/null 2>&1 || true
}

# fail_out <verdict line> <extra line ...> - report a broken run on stdout, notify, exit non-zero.
fail_out() {
  local verdict="$1"; shift
  echo "VERDICT: $verdict"
  local line
  for line in "$@"; do echo "$line"; done
  notify "WhisperShortcut usage review FAILED" "$verdict"
  exit 1
}

# Stamp for stale-prs.sh, written once staging succeeded. A write failure is only a warning.
write_stamp() {
  local dir="${USAGE_REVIEW_STATE:-$HOME/.local/state/whispershortcut-usage-review}"
  if mkdir -p "$dir" 2>/dev/null && date +%Y-%m-%d > "$dir/last-run" 2>/dev/null; then
    return 0
  fi
  echo "WARN: could not write the state stamp $dir/last-run"
}

echo "=== Usage review started: $(date '+%Y-%m-%d %H:%M:%S') (window: ${DAYS}d) ==="

# Abort only when neither container exists. A missing Dev dir is fine (other users, CI, or
# REVIEW_DEV_CONTEXT_DIR set empty).
RELEASE_PRESENT=0
DEV_PRESENT=0
[ -d "$CONTEXT_DIR" ] && RELEASE_PRESENT=1
if [ -n "$DEV_CONTEXT_DIR" ] && [ -d "$DEV_CONTEXT_DIR" ]; then
  DEV_PRESENT=1
fi
if [ "$RELEASE_PRESENT" -eq 0 ] && [ "$DEV_PRESENT" -eq 0 ]; then
  echo "ERROR: no UserContext directory at $CONTEXT_DIR${DEV_CONTEXT_DIR:+ or $DEV_CONTEXT_DIR} — is 'Save usage data' off? Aborting."
  exit 1
fi

# ---------------------------------------------------------------- 0. can we actually read it?
# macOS TCC does not grant a launchd job the file access your Terminal has. When it denies this
# directory, `opendir` fails, the globs below expand to nothing, the count comes out zero, and the
# job exits reporting a quiet week — which is the exact failure this whole design is supposed to
# prevent.
#
# This is measured, not assumed. A throwaway LaunchAgent probing this directory on 2026-08-02
# reported `list: DENIED`, `read: DENIED`, `interaction files visible: 0` — and after granting
# /bin/bash Full Disk Access, `OK / OK / 15`, with `python3` and `wc` children inheriting the grant
# (which is what matters: claude and python3 do the actual reading, not bash).
#
# The grant is in place, so this probe should pass. It stays because a revoked grant would
# otherwise show up as a zero count and be reported as a quiet week — the one failure this whole
# design exists to rule out. Treat "cannot read" as loud failure, never as "no data".
# Fix when it fires: System Settings → Privacy & Security → Full Disk Access → add /bin/bash.
#
# Probing as bash is the right test since 2026-08-17, because bash is now the ONLY thing that
# touches the container — see section 1 for why it did not used to be.
# Each container that exists is probed on its own. One unreadable dir fails the run by name;
# a dir that is not there is skipped (the existence check above already required one of them).
probe_context_dir() {
  local dir="$1"
  ls "$dir" >/dev/null 2>&1 || { TCC_OK=0; TCC_BAD_DIR="$dir"; return; }
  local probe
  for probe in "$dir"/interactions-*.jsonl; do
    [ -f "$probe" ] || continue
    head -c 1 "$probe" >/dev/null 2>&1 || { TCC_OK=0; TCC_BAD_DIR="$dir"; return; }
    break
  done
}

TCC_OK=1
TCC_BAD_DIR=""
[ "$RELEASE_PRESENT" -eq 1 ] && probe_context_dir "$CONTEXT_DIR"
if [ "$TCC_OK" -eq 1 ] && [ "$DEV_PRESENT" -eq 1 ]; then
  probe_context_dir "$DEV_CONTEXT_DIR"
fi

if [ "$TCC_OK" -eq 0 ]; then
  fail_out "usage review BLOCKED — cannot read the app's data directory (macOS permissions)." \
    "The directory exists but is unreadable from this job, so a zero count here would be a lie," \
    "not a quiet week: $TCC_BAD_DIR" \
    "" \
    "Fix: System Settings > Privacy & Security > Full Disk Access > add /bin/bash." \
    "Then re-run with: bash scripts/usage-review-job.sh"
fi

# ------------------------------------------------- 1. stage the window, then count what we staged
# Everything the review pass reads is copied out of the container first, and the pass is pointed at
# the copy. That is not tidiness — it is the fix for the 2026-08-17 failure.
#
# /bin/bash has Full Disk Access, so the loop below reads the container fine. The `claude` child
# does NOT inherit that: its Bash tool runs commands in a sandboxed zsh, and from a launchd job
# there is nobody to answer the resulting TCC prompt, so `opendir` stalls and eventually returns
# "Interrupted system call" instead of a clean denial. The pass cannot tell that apart from a slow
# disk, so it retried — for 19 hours, spending its entire $3 budget and running out one tool call
# short of writing its digest.
#
# So: bash copies (it can), claude reads the copy (no TCC in the path at all).
#
# The staging copy holds real transcripts. It is wiped at the start of every run and lives under
# build/, which is gitignored — same machine, never committed, never uploaded.
rm -rf "$STAGING"
mkdir -p "$STAGING" || fail_out "usage review FAILED — could not create the staging dir $STAGING."

# Counting as we copy is what keeps this cheap. A week where the user barely touched the app has
# nothing to say, and spending a Claude session to discover that — every Monday — is how a good
# habit turns into noise the user mutes.
#
# errors-*.log is staged too: a failure that aborts before an interaction record exists (e.g.
# noSpeechDetected) appears nowhere else, and run 2 found a real pattern there.
#
# Each container is copied into its own raw subdir first, verified, then merged by basename.
# interactions/signals dedupe on ts + kind + mode (release first, so a shared key keeps the
# release line). errors dedupe identical lines. Dedupe key: ts + kind + mode. The same record
# appears in both containers, and the app sometimes wrote one signal twice in the same
# millisecond with a different key order (e.g. noSpeechDetected 2026-11-08 to 11-11), so
# whole-line dedupe would miss both cases. Two different kinds in the same millisecond stay separate.
stage_container() {
  local src="$1" dest="$2" label="$3"
  local f src_lines=0 staged_lines=0
  [ -d "$src" ] || return 0
  mkdir -p "$dest" || fail_out "usage review FAILED — could not create the staging dir $dest."
  for f in "$src"/interactions-*.jsonl "$src"/signals-*.jsonl "$src"/errors-*.log; do
    [ -f "$f" ] || continue
    [ -z "$(find "$f" -mtime "-${DAYS}" 2>/dev/null)" ] && continue
    cp "$f" "$dest/" || fail_out "usage review FAILED — could not stage $f into $dest."
    case "$(basename "$f")" in
      interactions-*) src_lines=$((src_lines + $(wc -l < "$f"))) ;;
    esac
  done
  # A short copy would understate the week just as quietly as a TCC denial did, so verify it
  # per source rather than trusting cp's exit status alone.
  for f in "$dest"/interactions-*.jsonl; do
    [ -f "$f" ] || continue
    staged_lines=$((staged_lines + $(wc -l < "$f")))
  done
  if [ "$staged_lines" -ne "$src_lines" ]; then
    fail_out "usage review FAILED — staged copy is short: $staged_lines of $src_lines lines." \
      "Source ($label): $src" \
      "Staging: $dest" \
      "The app may have been writing mid-copy. Re-run with: bash scripts/usage-review-job.sh"
  fi
  if [ "$label" = "release" ]; then
    RELEASE_INTERACTIONS=$src_lines
  else
    DEV_INTERACTIONS=$src_lines
  fi
}

# Dedupe key: ts + kind + mode. The same record appears in both containers, and the app
# sometimes wrote one signal twice in the same millisecond with a different key order (e.g.
# noSpeechDetected 2026-11-08 to 11-11), so whole-line dedupe would miss both cases. Two
# different kinds in the same millisecond stay separate. Whole line when a record has no ts.
merge_jsonl_into() {
  local out="$1"; shift
  awk '
    {
      key = $0
      if (match($0, /"ts":"[^"]*"/)) {
        ts = substr($0, RSTART + 6, RLENGTH - 7)
        kind = ""; mode = ""
        if (match($0, /"kind":"[^"]*"/)) kind = substr($0, RSTART + 8, RLENGTH - 9)
        if (match($0, /"mode":"[^"]*"/)) mode = substr($0, RSTART + 8, RLENGTH - 9)
        key = ts "|" kind "|" mode
      }
      if (seen[key]++) next
      print
    }
  ' "$@" > "$out"
}

merge_errors_into() {
  local out="$1"; shift
  awk '!seen[$0]++' "$@" > "$out"
}

merge_basename() {
  local name="$1"
  local rel="$STAGING/.raw-release/$name"
  local dev="$STAGING/.raw-dev/$name"
  local out="$STAGING/$name"
  local kind="jsonl"
  case "$name" in
    errors-*.log) kind="errors" ;;
  esac
  if [ -f "$rel" ] && [ -f "$dev" ]; then
    if [ "$kind" = "errors" ]; then
      merge_errors_into "$out" "$rel" "$dev"
    else
      merge_jsonl_into "$out" "$rel" "$dev"
    fi
  elif [ -f "$rel" ]; then
    if [ "$kind" = "errors" ]; then
      merge_errors_into "$out" "$rel"
    else
      merge_jsonl_into "$out" "$rel"
    fi
  elif [ -f "$dev" ]; then
    if [ "$kind" = "errors" ]; then
      merge_errors_into "$out" "$dev"
    else
      merge_jsonl_into "$out" "$dev"
    fi
  fi
}

RELEASE_INTERACTIONS=0
DEV_INTERACTIONS=0
[ "$RELEASE_PRESENT" -eq 1 ] && stage_container "$CONTEXT_DIR" "$STAGING/.raw-release" release
[ "$DEV_PRESENT" -eq 1 ] && stage_container "$DEV_CONTEXT_DIR" "$STAGING/.raw-dev" dev

NAMES_FILE="$(mktemp -t wsreviewnames)"
{
  if [ -d "$STAGING/.raw-release" ]; then
    find "$STAGING/.raw-release" -type f -exec basename {} \;
  fi
  if [ -d "$STAGING/.raw-dev" ]; then
    find "$STAGING/.raw-dev" -type f -exec basename {} \;
  fi
} | sort -u > "$NAMES_FILE"
while read -r name; do
  [ -n "$name" ] || continue
  merge_basename "$name"
done < "$NAMES_FILE"
rm -f "$NAMES_FILE"
rm -rf "$STAGING/.raw-release" "$STAGING/.raw-dev"

# Floor check and the summary use the merged files, so a record in both containers counts once.
INTERACTIONS=0
SIGNALS=0
for f in "$STAGING"/interactions-*.jsonl; do
  [ -f "$f" ] || continue
  INTERACTIONS=$((INTERACTIONS + $(wc -l < "$f")))
done
for f in "$STAGING"/signals-*.jsonl; do
  [ -f "$f" ] || continue
  SIGNALS=$((SIGNALS + $(wc -l < "$f")))
done

echo "release: $RELEASE_INTERACTIONS interactions, dev: $DEV_INTERACTIONS interactions, merged (deduped by ts+kind+mode): $INTERACTIONS"
echo "In the last ${DAYS} days: $INTERACTIONS interactions, $SIGNALS outcome signals."
echo "Staged to $STAGING."

MIN_INTERACTIONS="${REVIEW_MIN_INTERACTIONS:-40}"
if [ "$INTERACTIONS" -lt "$MIN_INTERACTIONS" ]; then
  echo "Below the $MIN_INTERACTIONS-interaction floor — nothing worth reviewing. Exiting quietly."
  write_stamp
  echo "=== Usage review finished (skipped): $(date '+%H:%M:%S') ==="
  exit 0
fi

write_stamp
echo "STAGING=$STAGING"
echo "INTERACTIONS=$INTERACTIONS"
echo "SIGNALS=$SIGNALS"
echo "DIGEST=$DIGEST"
echo "=== Usage review staged: $(date '+%H:%M:%S') ==="
exit 0
