#!/bin/bash

# Measure the model lineup for WhisperShortcut. Judging is not this script's job.
#
# The Claude Desktop scheduled task `whispershortcut-modell-audit` (first Tuesday of
# each month) runs the lineup check, appends candidates, runs this script, and judges
# once. It then writes plans/model-audits/<date>-audit.md. This script only measures:
# the test scripts and the transcription / Dictate Prompt benchmarks run unattended,
# and their raw output is saved. That needs local API keys, macOS `say`, and the app's
# own prompt and glossary. It does not change code. A run takes about 30 minutes and
# costs well under $1 in API calls.
#
# On success it writes today's date to
# ${MODEL_AUDIT_STATE:-$HOME/.local/state/whispershortcut-model-audit}/last-run.
# scripts/merge-train/stale-prs.sh warns when that stamp is missing or older than 40 days.
#
# Usage: model-audit-job.sh [--measure-only] [--quick]
#   --measure-only  accepted, no effect (this script only measures)
#   --quick         fewer benchmark rounds (smoke test that the plumbing works, not a real audit)
set -uo pipefail
# Homebrew's ffmpeg is needed by the silence benchmark (2026-12-01 run crashed without it).
export PATH="$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"

BENCH_ARGS=()
for arg in "$@"; do
  case "$arg" in
    --measure-only) ;;
    --quick) BENCH_ARGS+=(--rounds 1) ;;
    *) echo "unknown flag: $arg"; exit 2 ;;
  esac
done

REPO="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO" || exit 1

STAMP="$(date +%Y-%m-%d)"
REPORT_DIR="$REPO/plans/model-audits"
RAW="$REPORT_DIR/$STAMP-measurements.txt"
mkdir -p "$REPORT_DIR"

echo "=== Model audit started: $(date '+%Y-%m-%d %H:%M:%S') ==="

if [ ! -f "$REPO/.env" ]; then
  echo "ERROR: no .env at repo root — cannot run live checks. Aborting."
  exit 1
fi

# ---------------------------------------------------------------- 1. measure
{
  echo "# Measurements — $STAMP"
  echo
  echo "## Model availability (test scripts)"
  for s in test-gemini-models.sh test-openai-models.sh test-grok-models.sh; do
    echo; echo "### $s"
    bash "$REPO/scripts/$s" 2>&1 || echo "(script exited non-zero — see lines above)"
  done
  echo
  echo "## Transcription benchmark"
  # -u: stdout is a pipe here, so Python would buffer ~8 KB and the log would stay empty for the
  # whole 20-minute benchmark. For a cron job whose only diagnostic is this file, a log that
  # only materialises at the end is the difference between "still working" and "wedged".
  python3 -u "$REPO/scripts/benchmark-transcription.py" "${BENCH_ARGS[@]+"${BENCH_ARGS[@]}"}" 2>&1 \
    || echo "(benchmark exited non-zero — see lines above)"
  echo
  echo "## Dictate Prompt benchmark"
  # Dictate Prompt is a separate code path (chat completions + inline input_audio) that the
  # transcription benchmark cannot see, and it is where audio-chat model changes actually land.
  # Scores rule compliance — does the model apply the spoken instruction rather than append it,
  # keep the register, leave facts alone — post-processing, i.e. what reaches the clipboard.
  python3 -u "$REPO/scripts/benchmark-dictate-prompt.py" "${BENCH_ARGS[@]+"${BENCH_ARGS[@]}"}" 2>&1 \
    || echo "(dictate-prompt benchmark exited non-zero — see lines above)"
} | tee "$RAW"

echo "Measurements written to $RAW"

STATE_DIR="${MODEL_AUDIT_STATE:-$HOME/.local/state/whispershortcut-model-audit}"
mkdir -p "$STATE_DIR" || exit 1
date +%Y-%m-%d >"$STATE_DIR/last-run" || exit 1
echo "Recorded $STATE_DIR/last-run"
echo "=== Model audit measurements finished: $(date '+%Y-%m-%d %H:%M:%S') ==="
