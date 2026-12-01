#!/bin/bash

# Provider model-ID check for WhisperShortcut.
#
# Called by the monthly model-audit scheduled task (Claude Desktop, task name
# `whispershortcut-modell-audit`). That task runs this script, appends candidates
# worth measuring to scripts/model-candidates.txt, runs scripts/model-audit-job.sh,
# and judges once. This script only lists new ids. It does not mail and does not judge.
#
# What counts as "new": an ID the provider lists now that (a) was not in the list at
# the last run and (b) is not already referenced anywhere in the app's Swift sources.
#
# Sources:
#   Gemini    GET generativelanguage.googleapis.com/v1beta/models   (GEMINI_API_KEY from .env)
#   xAI       GET api.x.ai/v1/models                                (XAI_API_KEY)
#   OpenAI    GET api.openai.com/v1/models                          (OPENAI_API_KEY)
#   Anthropic model IDs scraped from the public models overview page — there is deliberately no
#             ANTHROPIC_API_KEY on this machine (scheduled jobs run on the subscription).
#   hf-*      Offline models on HuggingFace (MLX LLMs for Dictate Prompt, WhisperKit variants,
#             FluidAudio/Parakeet ASR) via scripts/hf-offline-lineup.py — filtered to what the
#             pinned packages can load. Added 2026-09-30: no loop watched offline models, so
#             Parakeet Ultra and Qwen3.5 were only found by hand.
#
# State lives in build/model-lineup/ (gitignored): one seen-<provider>.txt per provider,
# written as a union so a model the provider briefly hides does not reappear as new when
# it returns, plus a last-run date stamp. A provider without a seen file (a newly added
# source) seeds itself quietly on its first run instead of listing its whole catalogue.
# Delete the directory to re-seed.
#
# Prints the report to stdout: new IDs per provider, with notes, and any fetch failures.
# Exits 0 unless every provider failed to fetch.
#
# Usage: model-lineup-check.sh [--seed]
#   --seed   record the current lists as seen and do not report them as new
set -uo pipefail
export PATH="/usr/local/bin:/usr/bin:/bin"

SEED=0
for arg in "$@"; do
  case "$arg" in
    --seed) SEED=1 ;;
    *) echo "unknown flag: $arg"; exit 2 ;;
  esac
done

REPO="$(cd "$(dirname "$0")/.." && pwd)"
cd "$REPO" || exit 1
STATE_DIR="$REPO/build/model-lineup"
mkdir -p "$STATE_DIR"
STAMP="$(date +%Y-%m-%d)"

echo "=== Model lineup check started: $(date '+%Y-%m-%d %H:%M:%S') ==="

if [ -f "$REPO/.env" ]; then
  set -a; source "$REPO/.env"; set +a
fi

# ------------------------------------------------------------------ 1. fetch current IDs
# Each fetcher prints one ID per line, filtered to the families the app could ever offer
# (chat / speech / TTS), so embeddings, image-only and dated snapshots don't page anyone.
fetch_gemini() {
  [ -n "${GEMINI_API_KEY:-}" ] || return 1
  curl -sf --max-time 30 \
    "https://generativelanguage.googleapis.com/v1beta/models?pageSize=1000&key=$GEMINI_API_KEY" |
    python3 -c '
import json, sys
for m in json.load(sys.stdin)["models"]:
    i = m["name"].removeprefix("models/")
    if i.startswith("gemini-") and "embedding" not in i:
        print(i)'
}

fetch_xai() {
  [ -n "${XAI_API_KEY:-}" ] || return 1
  curl -sf --max-time 30 https://api.x.ai/v1/models -H "Authorization: Bearer $XAI_API_KEY" |
    python3 -c '
import json, sys
# The app has no image/video generation for xAI, so skip ids like grok-imagine-video-1.5-lite.
for m in json.load(sys.stdin)["data"]:
    if "imagine" not in m["id"]:
        print(m["id"])'
}

fetch_openai() {
  [ -n "${OPENAI_API_KEY:-}" ] || return 1
  curl -sf --max-time 30 https://api.openai.com/v1/models -H "Authorization: Bearer $OPENAI_API_KEY" |
    python3 -c '
import json, re, sys
for m in json.load(sys.stdin)["data"]:
    i = m["id"]
    if re.match(r"^(gpt-|o[0-9])", i) and not re.search(r"-\d{4}-\d{2}-\d{2}$", i):
        print(i)'
}

fetch_anthropic() {
  curl -sfL --max-time 30 https://platform.claude.com/docs/en/about-claude/models/overview |
    grep -oE 'claude-(opus|sonnet|haiku|fable|mythos)-[0-9]+(-[0-9]+)*' |
    grep -vE -- '-[0-9]{8}$'
}

# Offline sources print `<id>\t<note>`; the note (size, example repo) goes into the report.
fetch_hf_mlx()        { python3 "$REPO/scripts/hf-offline-lineup.py" mlx; }
fetch_hf_whisperkit() { python3 "$REPO/scripts/hf-offline-lineup.py" whisperkit; }
fetch_hf_fluidaudio() { python3 "$REPO/scripts/hf-offline-lineup.py" fluidaudio; }

NEW_FILE="$(mktemp)"
FAIL_FILE="$(mktemp)"
trap 'rm -f "$NEW_FILE" "$FAIL_FILE"' EXIT
SWIFT_SOURCES="$REPO/WhisperShortcut"

PROVIDERS="gemini xai openai anthropic hf-mlx hf-whisperkit hf-fluidaudio"
n_providers=0
for provider in $PROVIDERS; do
  n_providers=$((n_providers + 1))
  current="$(mktemp)"
  if ! "fetch_${provider//-/_}" 2>/dev/null | sort -u >"$current" || [ ! -s "$current" ]; then
    echo "$provider" >>"$FAIL_FILE"
    echo "  $provider: FETCH FAILED"
    rm -f "$current"
    continue
  fi
  seen="$STATE_DIR/seen-$provider.txt"
  quiet="$SEED"
  if [ ! -f "$seen" ]; then
    quiet=1
    echo "  $provider: first run — seeding"
  fi
  touch "$seen"
  count=0
  while IFS=$'\t' read -r id note; do
    grep -qxF "$id" "$seen" && continue
    # Already wired into the app (any rawValue / string literal) → not news.
    grep -rqF "\"$id\"" "$SWIFT_SOURCES" --include='*.swift' && continue
    echo "    unseen: $id"
    [ "$quiet" -eq 1 ] || printf '%s\t%s\t%s\n' "$provider" "$id" "$note" >>"$NEW_FILE"
    count=$((count + 1))
  done <"$current"
  echo "  $provider: $(wc -l <"$current" | tr -d ' ') listed, $count unseen & not in app"
  # Union, not replace: a model the provider briefly hides must not re-alert when it returns.
  cut -f1 "$current" | sort -u - "$seen" -o "$seen"
  rm -f "$current"
done

echo "$STAMP" >"$STATE_DIR/last-run"

# ------------------------------------------------------------------ 2. report
NEW_COUNT="$(wc -l <"$NEW_FILE" | tr -d ' ')"
FAIL_COUNT="$(wc -l <"$FAIL_FILE" | tr -d ' ')"

if [ "$SEED" -eq 1 ]; then
  echo "Seeded $STATE_DIR."
fi

if [ "$FAIL_COUNT" -gt 0 ]; then
  echo "Could not fetch:"
  while IFS= read -r p; do echo "- $p"; done <"$FAIL_FILE"
fi

if [ "$SEED" -eq 0 ]; then
  if [ "$NEW_COUNT" -eq 0 ]; then
    echo "Nothing new."
  else
    echo "New model IDs (not seen on the last run, not referenced in the app):"
    while IFS=$'\t' read -r p id note; do
      echo "- ${p}: ${id}${note:+ ($note)}"
    done <"$NEW_FILE"
    echo "This is a list, not a verdict. Append ids worth measuring to scripts/model-candidates.txt."
  fi
fi

if [ "$FAIL_COUNT" -eq "$n_providers" ]; then
  echo "Every provider failed to fetch."
  exit 1
fi
exit 0
