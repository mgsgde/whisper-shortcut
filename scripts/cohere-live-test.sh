#!/bin/bash
# Opt-in live test: Cohere Transcribe 2 and Nano through SpeechService on the practice
# dictations. Writes build/cohere-live/config.json, runs the test, deletes the config.
#
#   bash scripts/cohere-live-test.sh
#
# The wavs live in the private repo, outside this checkout. They are copied into
# build/cohere-live/audio/ because the sandboxed test host can only read inside the checkout
# (same reason as scripts/dictation-benchmark.sh). build/ is gitignored, so the copies and the
# config are never committed. The test writes transcripts to the output directory below when
# the sandbox allows it. When it does not, it writes to its temp directory and prints
# COHERE-LIVE<TAB>out<TAB>fallback<TAB><path>. This script copies that directory here.
#
# Why a config file and no environment variable: neither a shell export nor the TEST_RUNNER_
# prefix reaches the sandboxed macOS test host (see OfflineWhisperBenchmarkTests). The test
# runs only while build/cohere-live/config.json is younger than six hours. The trap removes it
# on exit, so a later run-tests.sh does not start the download.
#
# Does not take the build lock itself: scripts/run-tests.sh takes it, and the lock is not
# reentrant. That script stops the Dev app (meeting-guard refuses while a meeting is recording)
# and relaunches it. The installed /Applications release is not killed.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 1

SRC="/Users/mgsgde/whisper-shortcut-private/business/pilot-praxis/benchmark-audio/longform"
OUT="/Users/mgsgde/whisper-shortcut-private/business/pilot-praxis/benchmark-audio/outputs/cohere-app-live"
NAMES=(
  lf-free-schulter.wav
  lf-free-parkinson.wav
  lf-free-brustkrebs.wav
  lf-free-lunge.wav
  lf-diabetes.wav
  lf-gesamt-gdb.wav
)

LIVE="$ROOT/build/cohere-live"
AUDIO_DIR="$LIVE/audio"
CONFIG="$LIVE/config.json"
XCODE_LOG="$LIVE/xcodebuild.log"
mkdir -p "$AUDIO_DIR" "$OUT"
rm -f "$AUDIO_DIR"/*.wav
trap 'rm -f "$CONFIG"' EXIT

for name in "${NAMES[@]}"; do
  if [ ! -f "$SRC/$name" ]; then
    echo "missing $SRC/$name" >&2
    exit 2
  fi
  cp -p "$SRC/$name" "$AUDIO_DIR/$name"
done

NAMES_FILE="$(printf '%s\n' "${NAMES[@]}")"
AUDIO_DIR="$AUDIO_DIR" OUT="$OUT" CONFIG="$CONFIG" NAMES="$NAMES_FILE" python3 - <<'PY'
import json, os
names = [n for n in os.environ["NAMES"].split("\n") if n]
audio = [os.path.join(os.environ["AUDIO_DIR"], n) for n in names]
json.dump(
    {
        "models": ["cohere-transcribe-2", "cohere-transcribe-2-nano"],
        "audio": audio,
        "out": os.environ["OUT"],
    },
    open(os.environ["CONFIG"], "w"),
    indent=2,
)
open(os.environ["CONFIG"], "a").write("\n")
PY

echo "Cohere live: ${#NAMES[@]} recordings, config $CONFIG"

# Wait out another session's build. Do not bypass the lock.
export BUILD_LOCK_WAIT_SECONDS="${BUILD_LOCK_WAIT_SECONDS:-7200}"
export BUILD_LOCK_SLOT_WAIT_SECONDS="${BUILD_LOCK_SLOT_WAIT_SECONDS:-7200}"

status=0
bash scripts/run-tests.sh --live --only WhisperShortcutTests/CohereLiveTranscriptionTests > "$XCODE_LOG" 2>&1 || status=$?
cat "$XCODE_LOG"

# The sandbox often cannot write $OUT. The test then prints the temp directory it used.
LOG="$XCODE_LOG" OUT="$OUT" python3 - <<'PY'
import os, shutil, sys
log_path, out = os.environ["LOG"], os.environ["OUT"]
fallback = None
marker = "\tfallback\t"
for line in open(log_path, errors="replace"):
    if "COHERE-LIVE" in line and marker in line:
        fallback = line.split(marker, 1)[1].strip().split()[0]
if not fallback:
    sys.exit(0)
if not os.path.isdir(fallback):
    print(f"transcript fallback missing: {fallback}", file=sys.stderr)
    sys.exit(1)
os.makedirs(out, exist_ok=True)
for root, _dirs, files in os.walk(fallback):
    rel = os.path.relpath(root, fallback)
    dest_root = out if rel == "." else os.path.join(out, rel)
    os.makedirs(dest_root, exist_ok=True)
    for name in files:
        if name.startswith("."):
            continue
        shutil.copy2(os.path.join(root, name), os.path.join(dest_root, name))
print(f"Copied transcripts from {fallback} to {out}")
PY
copy_status=$?
if [ "$status" -eq 0 ] && [ "$copy_status" -ne 0 ]; then
  status=$copy_status
fi

exit "$status"
