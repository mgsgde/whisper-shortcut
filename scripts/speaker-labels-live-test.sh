#!/bin/bash
# Opt-in live test: two synthetic voices through the local speaker-label path
# (FluidAudio diarizer, registry, Parakeet alignment, rendering).
#
#   bash scripts/speaker-labels-live-test.sh
#
# Generates build/speaker-live/two-voices.wav and script.json, writes
# build/speaker-live/config.json, runs SpeakerLabelsLiveTests, and deletes the config.
# build/ is gitignored. The wav has to live inside the checkout: the sandboxed test host
# can only read there (same reason as scripts/cohere-live-test.sh).
#
# Why a config file and no environment variable: neither a shell export nor the TEST_RUNNER_
# prefix reaches the sandboxed macOS test host (see OfflineWhisperBenchmarkTests). The test
# runs only while build/speaker-live/config.json is younger than six hours. The trap removes
# it on exit, so a later run-tests.sh does not download the diarizer models.
#
# Does not take the build lock itself: scripts/run-tests.sh takes it, and the lock is not
# reentrant. That script stops the Dev app (meeting-guard refuses while a meeting is recording)
# and relaunches it. The installed /Applications release is not killed.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 1

LIVE="$ROOT/build/speaker-live"
CONFIG="$LIVE/config.json"
XCODE_LOG="$LIVE/xcodebuild.log"
mkdir -p "$LIVE"
trap 'rm -f "$CONFIG"' EXIT

if command -v sox >/dev/null 2>&1; then
  CONCAT=sox
elif command -v ffmpeg >/dev/null 2>&1; then
  CONCAT=ffmpeg
else
  CONCAT=python
fi
echo "Speaker live: concatenating turns with $CONCAT"

CONCAT="$CONCAT" LIVE="$LIVE" python3 -u - <<'PY'
import json, os, subprocess, sys, wave

live = os.environ["LIVE"]
concat = os.environ["CONCAT"]
rate = 16000
gap = 0.6

# say -v "Anna" resolves the de_DE Anna. Eddy needs the full name: "Eddy" is also en_US.
turns = [
    ("Anna", "Anna",
     "Guten Tag, Herr Berger. Was führt Sie heute zu mir in die Sprechstunde?"),
    ("Eddy", "Eddy (German (Germany))",
     "Seit drei Tagen schmerzt meine rechte Schulter. Besonders morgens kann ich den Arm kaum noch heben."),
    ("Anna", "Anna",
     "Kam der Schmerz nach einer Belastung, oder war er eines Morgens einfach da?"),
    ("Eddy", "Eddy (German (Germany))",
     "Ich habe am Samstag ein schweres Regal alleine nach oben getragen. Am Abend wurde es deutlich schlimmer."),
    ("Anna", "Anna",
     "Ich taste die Schulter jetzt vorsichtig ab. Bitte sagen Sie sofort Bescheid, wenn es stark zieht."),
    ("Eddy", "Eddy (German (Germany))",
     "Ja, genau dort an der Außenseite. Der Schmerz zieht von der Schulter bis in den Oberarm."),
]
male_fallbacks = [
    "Eddy (German (Germany))",
    "Reed (German (Germany))",
    "Grandpa (German (Germany))",
    "Rocko (German (Germany))",
    "Eddy (English (US))",
    "Fred",
    "Ralph",
]

def listed_voices():
    out = subprocess.check_output(["say", "-v", "?"], text=True)
    found = []
    for line in out.splitlines():
        if "#" not in line:
            continue
        left = line.split("#", 1)[0].rstrip()
        parts = left.split()
        if len(parts) < 2:
            continue
        lang = parts[-1]
        name = left[: left.rfind(lang)].strip()
        found.append((name, lang))
    return found

voices = listed_voices()
names = {name for name, _lang in voices}

def have(name):
    return name in names

anna = "Anna" if any(name == "Anna" or name.startswith("Anna ") for name, _ in voices) else None
if anna is None:
    sys.exit("say has no Anna voice")
eddy = next((name for name in male_fallbacks if have(name)), None)
if eddy is None:
    sys.exit("say has no distinct male voice (looked for Eddy de_DE, then other de_DE and en_US male voices)")
if eddy != "Eddy (German (Germany))":
    print(f"Eddy (German (Germany)) is missing; using {eddy}", file=sys.stderr)
    turns = [
        (voice, eddy if voice == "Eddy" else say_voice, text)
        for voice, say_voice, text in turns
    ]

wavs = []
script = []
clock = 0.0
for index, (voice, say_voice, text) in enumerate(turns, start=1):
    aiff = os.path.join(live, f"turn-{index}.aiff")
    wav = os.path.join(live, f"turn-{index}.wav")
    subprocess.check_call(["say", "-v", say_voice, "-o", aiff, text])
    subprocess.check_call(
        ["afconvert", "-f", "WAVE", "-d", "LEI16@16000", "-c", "1", aiff, wav])
    with wave.open(wav) as handle:
        if handle.getframerate() != rate or handle.getnchannels() != 1 or handle.getsampwidth() != 2:
            sys.exit(f"{wav} is not 16 kHz mono 16-bit")
        frames = handle.getnframes()
    seconds = frames / rate
    print(f"turn {index} {voice} {say_voice} {seconds:.2f}s")
    if not 3.5 <= seconds <= 9.0:
        sys.exit(f"turn {index} is {seconds:.2f}s, expected about 4 to 8 seconds")
    script.append({
        "voice": voice,
        "text": text,
        "start": round(clock, 3),
        "end": round(clock + seconds, 3),
    })
    clock += seconds
    if index != len(turns):
        clock += gap
    wavs.append(wav)

silence_frames = int(round(gap * rate))
silence = os.path.join(live, "silence.wav")
with wave.open(silence, "w") as handle:
    handle.setnchannels(1)
    handle.setsampwidth(2)
    handle.setframerate(rate)
    handle.writeframes(b"\x00\x00" * silence_frames)

out = os.path.join(live, "two-voices.wav")
pieces = []
for index, wav in enumerate(wavs):
    pieces.append(wav)
    if index != len(wavs) - 1:
        pieces.append(silence)

def concat_python():
    frames = []
    for path in pieces:
        with wave.open(path) as handle:
            frames.append(handle.readframes(handle.getnframes()))
    with wave.open(out, "w") as handle:
        handle.setnchannels(1)
        handle.setsampwidth(2)
        handle.setframerate(rate)
        handle.writeframes(b"".join(frames))

def concat_sox():
    subprocess.check_call(["sox", *pieces, out])

def concat_ffmpeg():
    listing = os.path.join(live, "concat.txt")
    with open(listing, "w") as handle:
        for path in pieces:
            handle.write("file '" + path.replace("'", "'\\''") + "'\n")
    subprocess.check_call([
        "ffmpeg", "-y", "-loglevel", "error", "-f", "concat", "-safe", "0", "-i", listing,
        "-c:a", "pcm_s16le", "-ar", str(rate), "-ac", "1", out,
    ])

if concat == "sox":
    concat_sox()
elif concat == "ffmpeg":
    concat_ffmpeg()
else:
    concat_python()

expected = silence_frames * (len(wavs) - 1)
for wav in wavs:
    with wave.open(wav) as handle:
        expected += handle.getnframes()
with wave.open(out) as handle:
    if handle.getframerate() != rate or handle.getnchannels() != 1 or handle.getsampwidth() != 2:
        sys.exit(f"{out} is not 16 kHz mono 16-bit")
    actual = handle.getnframes()
if actual != expected and concat != "python":
    print(f"{concat} wrote {actual} frames, expected {expected}; using python concat", file=sys.stderr)
    concat_python()
    with wave.open(out) as handle:
        actual = handle.getnframes()
if actual != expected:
    sys.exit(f"concat length {actual} frames != {expected}")
print(f"two-voices.wav {actual / rate:.2f}s")

script_path = os.path.join(live, "script.json")
with open(script_path, "w") as handle:
    json.dump(script, handle, indent=2, ensure_ascii=False)
    handle.write("\n")

config_path = os.path.join(live, "config.json")
with open(config_path, "w") as handle:
    json.dump(
        {"audio": out, "script": script_path, "allowDownload": True},
        handle,
        indent=2,
    )
    handle.write("\n")
print(f"config {config_path}")
PY

# Wait out another session's build. Do not bypass the lock.
export BUILD_LOCK_WAIT_SECONDS="${BUILD_LOCK_WAIT_SECONDS:-7200}"
export BUILD_LOCK_SLOT_WAIT_SECONDS="${BUILD_LOCK_SLOT_WAIT_SECONDS:-7200}"

status=0
bash scripts/run-tests.sh --only WhisperShortcutTests/SpeakerLabelsLiveTests >"$XCODE_LOG" 2>&1 || status=$?
cat "$XCODE_LOG"
exit "$status"
