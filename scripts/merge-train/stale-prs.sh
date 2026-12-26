#!/usr/bin/env bash
# Weekly list of old pull requests — Mondays at 08:30 under launchd.
#
# Every open PR against main (drafts included) is classified by why it is still open.
# Age is whole days since createdAt. At 3 days it goes on the list (log + state dir
# stale-last-list.txt, no mail since 2026-12-01); at 14 days it is closed and the branch is
# kept.
#
# PRs from outside contributors (anyone but the repo owner and Dependabot) are the exception: they
# are never closed here, and every open one is mailed each Monday whatever its age, drafts
# included. Nothing else tells the owner that somebody sent one. An overdue model audit or usage review (40 days without a run) mails too, as
# needs-fix. Stamps: ${MODEL_AUDIT_STATE:-~/.local/state/whispershortcut-model-audit}/last-run and
# ${USAGE_REVIEW_STATE:-~/.local/state/whispershortcut-usage-review}/last-run.
# See scripts/merge-train/README.md.
#
#     stale-prs.sh [--dry-run]   print the list, close nothing, send nothing
#
# The train's PAUSED file does not suppress this list. State dir: $MERGE_TRAIN_STATE,
# default ~/.local/state/whispershortcut-merge-train.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Survives the plist's re-exec of the origin/main copy, where SCRIPT_DIR is /tmp.
REPO_ROOT="${MERGE_TRAIN_REPO_ROOT:-$(cd "${SCRIPT_DIR}/../.." && pwd)}"

# launchd's `bash -lc` has no ~/.local/bin or Homebrew on PATH (the additions live in ~/.zshrc).
for extra in "${HOME}/.local/bin" /opt/homebrew/bin /usr/local/bin; do
    [[ -d "$extra" ]] && case ":${PATH}:" in *":${extra}:"*) ;; *) export PATH="${extra}:${PATH}" ;; esac
done

STATE="${MERGE_TRAIN_STATE:-${HOME}/.local/state/whispershortcut-merge-train}"
LABEL="${MERGE_TRAIN_LABEL:-merge-train}"
RUNS="$STATE/stale-runs.tsv"
DRY=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --dry-run) DRY=1 ;;
        *) echo "usage: stale-prs.sh [--dry-run]" >&2; exit 2 ;;
    esac
    shift
done

log()  { printf '[stale-prs %s] %s\n' "$(date +%H:%M:%S)" "$*"; }
warn() { printf '[stale-prs %s] WARN: %s\n' "$(date +%H:%M:%S)" "$*"; }
notify() {
    local title="$1" text="$2" qtitle qtext
    qtitle="$(printf '%s' "$title" | sed 's/\\/\\\\/g; s/"/\\"/g')"
    qtext="$(printf '%s' "$text" | sed 's/\\/\\\\/g; s/"/\\"/g')"
    osascript -e "display notification \"${qtext}\" with title \"${qtitle}\"" >/dev/null 2>&1 || true
}
record() {  # listed closed — listed is everyone in the mail, closed is the subset closed this run
    [[ "$DRY" == "1" ]] && return 0
    mkdir -p "$STATE"
    [[ -f "$RUNS" ]] || printf 'time\tlisted\tclosed\n' >"$RUNS"
    printf '%s\t%s\t%s\n' "$(date -u +%FT%TZ)" "$1" "$2" >>"$RUNS"
}

# loop_overdue_line <label> <state-dir> <redo-hint>: one line for the overdue mail when that loop
# has not run for 40 days. Prints nothing and returns 1 when the last run is recent enough.
loop_overdue_line() {
    local label="$1" state="$2" redo="$3" stamp last epoch now age
    stamp="${state}/last-run"
    if [[ ! -f "$stamp" ]]; then
        printf '%s seit mehr als 40 Tagen nicht gelaufen (letzter Lauf: nie). %s\n' "$label" "$redo"
        return 0
    fi
    last="$(tr -d '[:space:]' <"$stamp")"
    epoch="$(date -j -f '%Y-%m-%d' "$last" '+%s' 2>/dev/null || true)"
    if [[ -z "${epoch:-}" ]]; then
        printf '%s seit mehr als 40 Tagen nicht gelaufen (letzter Lauf: nie). %s\n' "$label" "$redo"
        return 0
    fi
    now="$(date +%s)"
    age=$(( (now - epoch) / 86400 ))
    if (( age > 40 )); then
        printf '%s seit %s Tagen nicht gelaufen (letzter Lauf: %s). %s\n' "$label" "$age" "$last" "$redo"
        return 0
    fi
    return 1
}

# One line per overdue loop, newline-separated; OVERDUE_LABELS names them for the subject.
AUDIT_LINE=""
OVERDUE_LABELS=""
add_overdue() {
    local overdue
    if overdue="$(loop_overdue_line "$@")"; then
        AUDIT_LINE="${AUDIT_LINE:+${AUDIT_LINE}$'\n'}${overdue}"
        OVERDUE_LABELS="${OVERDUE_LABELS:+${OVERDUE_LABELS} und }$1"
    fi
}
add_overdue "Modell-Audit" "${MODEL_AUDIT_STATE:-${HOME}/.local/state/whispershortcut-model-audit}" \
    "Nachholen: cd whisper-shortcut && bash scripts/model-audit-job.sh"
add_overdue "Nutzungs-Review" "${USAGE_REVIEW_STATE:-${HOME}/.local/state/whispershortcut-usage-review}" \
    "Nachholen: Claude-Desktop-Task whispershortcut-nutzungs-review starten"
# A skip before the mail is built. --dry-run still prints overdue loops.
bail() {
    if [[ "$DRY" == "1" && -n "$AUDIT_LINE" ]]; then
        printf '%s\n' "$AUDIT_LINE"
    fi
    exit 0
}

command -v gh >/dev/null 2>&1 || { warn "gh is not on PATH"; bail; }

REPO="${MERGE_TRAIN_REPO:-}"
if [[ -z "$REPO" ]]; then
    REPO="$(cd "$REPO_ROOT" 2>/dev/null && gh repo view --json nameWithOwner -q .nameWithOwner 2>/dev/null)" || REPO=""
fi
[[ -n "$REPO" ]] || { warn "could not resolve the GitHub repo (offline, or not authenticated) — nothing to do."; bail; }

mkdir -p "$STATE"
gh api user >/dev/null 2>&1 || { log "gh is offline or not authenticated — skipping."; bail; }

tmp="$(mktemp -d "${TMPDIR:-/tmp}/stale-prs.XXXXXX")" || { warn "mktemp failed"; bail; }
trap 'rm -rf "$tmp"' EXIT

if ! gh pr list --repo "$REPO" --state open --base main --limit 100 \
    --json number,title,isDraft,createdAt,headRefName,author,labels,mergeable,statusCheckRollup \
    >"$tmp/prs.json" 2>"$tmp/list.err"; then
    warn "gh pr list failed — skipping. $(head -n 1 "$tmp/list.err" 2>/dev/null)"
    bail
fi

export REPO LABEL
export REPO_OWNER="${REPO%%/*}"
cat >"$tmp/sweep.py" <<'PY'
import json, os, subprocess, sys
from datetime import datetime, timezone

REPO = os.environ["REPO"]
OWNER = os.environ["REPO_OWNER"]
OPTIN = os.environ.get("LABEL", "merge-train")
FAILED = "merge-train-failed"
PREFIX = "The merge train stopped on this PR:"
RED = {"FAILURE", "CANCELLED", "TIMED_OUT", "ACTION_REQUIRED", "ERROR", "STARTUP_FAILURE"}
OK = {"SUCCESS", "NEUTRAL", "SKIPPED"}
DEPENDABOT = {"app/dependabot", "dependabot[bot]"}
FOOTER = (
    "Opt-out-Labels: hold, needs-device-test. "
    "Alles andere ohne Konflikt und mit grüner CI mergt der Merge-Train."
)


def trusted(author):
    login = (author or {}).get("login") or ""
    return login == OWNER or login in DEPENDABOT


def ci_of(pr):
    reds, pending, cancelled_flags = [], False, []
    entries = pr.get("statusCheckRollup") or []
    for e in entries:
        if e.get("__typename") == "StatusContext":
            name, val = e.get("context", "?"), e.get("state") or ""
        else:
            name = e.get("name", "?")
            val = (e.get("conclusion") or "") if e.get("status") == "COMPLETED" else ""
        if val in RED:
            reds.append(name)
            cancelled_flags.append(e.get("__typename") != "StatusContext" and val == "CANCELLED")
        elif val not in OK:
            pending = True
    if reds:
        # Only cancelled checks: the train re-runs those (runner outage); a real failure stays red.
        only_cancelled = all(c for c in cancelled_flags)
        if only_cancelled:
            return "pending", []
        return "red", reds
    if pending or not entries:
        return "pending", []
    return "green", []


def stopped_detail(number):
    """Text after the train's stop prefix, from the newest matching issue comment."""
    try:
        out = subprocess.run(
            ["gh", "pr", "view", str(number), "--repo", REPO, "--json", "comments"],
            check=True, capture_output=True, text=True, timeout=60)
        comments = json.loads(out.stdout).get("comments") or []
    except (OSError, subprocess.SubprocessError, json.JSONDecodeError):
        return "siehe PR"
    hits = []
    for c in comments:
        lines = (c.get("body") or "").splitlines()
        first = lines[0].strip() if lines else ""
        if first.startswith(PREFIX):
            hits.append((c.get("createdAt") or "", first[len(PREFIX):].strip()))
    if not hits:
        return "siehe PR"
    hits.sort(key=lambda h: h[0])
    return hits[-1][1] or "siehe PR"


def reason_for(pr, names):
    # First match wins. Same trust rule as train.sh.
    if "needs-device-test" in names:
        return "wartet auf Gerätetest"
    if "hold" in names:
        return "hold"
    if FAILED in names:
        return "Merge-Train gestoppt: " + stopped_detail(pr["number"])
    if pr.get("isDraft"):
        return "Draft"
    if (pr.get("mergeable") or "") == "CONFLICTING":
        return "Merge-Konflikt"
    ci, reds = ci_of(pr)
    if ci == "red":
        return "CI rot: " + ", ".join(reds)
    if ci == "pending":
        return "CI läuft / nicht gestartet"
    if not trusted(pr.get("author")) and OPTIN not in names:
        return "externer PR, wartet auf Review"
    if (pr.get("headRefName") or "").startswith("implementer/"):
        return "implementer, eigenes Merge-Fenster"
    return "grün, wartet auf den Merge-Train"


def pr_line(it):
    return f"#{it['number']} ({it['age']} T) {it['title']} — {it['reason']} — {it['url']}"


def classify(src, dest, external_path):
    """Writes the list of old PRs to `dest` and the mail lines for outside PRs to `external_path`."""
    with open(src, encoding="utf-8") as f:
        prs = json.load(f)
    now = datetime.now(timezone.utc)
    external = []
    items = []
    for pr in prs:
        created = datetime.fromisoformat(pr["createdAt"].replace("Z", "+00:00"))
        age = (now - created).days
        outside = not trusted(pr.get("author"))
        if age < 3 and not outside:
            continue
        names = {l.get("name", "") for l in (pr.get("labels") or [])}
        item = {
            "number": pr["number"],
            "age": age,
            "title": " ".join((pr.get("title") or "").split()),
            "reason": " ".join(reason_for(pr, names).splitlines()),
            "close": age >= 14 and not outside,
            "url": f"https://github.com/{REPO}/pull/{pr['number']}",
        }
        if outside:
            external.append((item, (pr.get("author") or {}).get("login") or "?"))
        if age >= 3:
            items.append(item)
    external.sort(key=lambda e: (-e[0]["age"], e[0]["number"]))
    with open(external_path, "w", encoding="utf-8") as f:
        f.writelines(f"{pr_line(it)} — von {login}\n" for it, login in external)
    with open(dest, "w", encoding="utf-8") as f:
        json.dump(items, f, ensure_ascii=False)


def close_list(src):
    with open(src, encoding="utf-8") as f:
        items = json.load(f)
    for it in items:
        if it["close"]:
            sys.stdout.write(f"{it['number']}\x1f{it['age']}\x1f{it['reason']}\n")


def render(src, closed_path, body_path):
    with open(src, encoding="utf-8") as f:
        items = json.load(f)
    closed_ids = set()
    if os.path.exists(closed_path):
        with open(closed_path, encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if line:
                    closed_ids.add(int(line))
    closed = sorted((it for it in items if it["number"] in closed_ids),
                    key=lambda it: (-it["age"], it["number"]))
    rest = sorted((it for it in items if it["number"] not in closed_ids),
                  key=lambda it: (-it["age"], it["number"]))

    parts = []
    if closed:
        parts.append("Automatisch geschlossen (14 Tage):")
        parts.extend(pr_line(it) for it in closed)
        parts.append("")
    if rest:
        parts.extend(pr_line(it) for it in rest)
        parts.append("")
    parts.append(FOOTER)
    with open(body_path, "w", encoding="utf-8") as f:
        f.write("\n".join(parts) + "\n")
    print(f"{len(items)} {len(closed)}")


mode = sys.argv[1]
if mode == "classify":
    classify(sys.argv[2], sys.argv[3], sys.argv[4])
elif mode == "close-list":
    close_list(sys.argv[2])
elif mode == "render":
    render(sys.argv[2], sys.argv[3], sys.argv[4])
else:
    sys.exit(f"unknown mode {mode}")
PY

if ! python3 "$tmp/sweep.py" classify "$tmp/prs.json" "$tmp/items.json" "$tmp/external.txt"; then
    warn "could not classify PRs — skipping."
    bail
fi

n_items="$(python3 -c 'import json,sys; print(len(json.load(open(sys.argv[1], encoding="utf-8"))))' "$tmp/items.json")" \
    || { warn "could not read the classified list — skipping."; bail; }
N_EXTERNAL="$(grep -c . "$tmp/external.txt")" || N_EXTERNAL=0
EXTERNAL_SUBJECT="${N_EXTERNAL} offene PRs von anderen"
[[ "$N_EXTERNAL" == "1" ]] && EXTERNAL_SUBJECT="1 offener PR von anderen"
if [[ "$n_items" == "0" && "$N_EXTERNAL" == "0" && -z "$AUDIT_LINE" ]]; then
    record 0 0
    log "no open PR older than 3 days."
    exit 0
fi

if [[ "$n_items" == "0" ]]; then
    record 0 0
    log "no open PR older than 3 days."
    subject="Offene PRs: keiner älter als 3 Tage"
    printf '%s\n' "${AUDIT_LINE:-Keine alten PRs.}" >"$tmp/body.txt"
else
    : >"$tmp/closed.txt"
    while IFS=$'\x1f' read -r num age reason; do
        [[ -n "${num:-}" ]] || continue
        comment="Closed automatically after 14 days open (reason: ${reason}). The branch is kept; reopen this PR or open a new one from it when it is picked up again."
        if [[ "$DRY" == "1" ]]; then
            printf '%s\n' "$num" >>"$tmp/closed.txt"
            continue
        fi
        if out="$(gh pr close "$num" --repo "$REPO" --comment "$comment" 2>&1)"; then
            log "#${num}: closed after ${age} days."
            printf '%s\n' "$num" >>"$tmp/closed.txt"
        else
            warn "#${num}: could not close — $(printf '%s' "$out" | head -n 2 | tr '\n' ' ')"
        fi
    done < <(python3 "$tmp/sweep.py" close-list "$tmp/items.json")

    if ! read -r LISTED CLOSED < <(python3 "$tmp/sweep.py" render "$tmp/items.json" "$tmp/closed.txt" "$tmp/body.txt"); then
        warn "could not render the mail — skipping."
        bail
    fi
    [[ -n "${LISTED:-}" && -n "${CLOSED:-}" ]] || { warn "could not render the mail — skipping."; bail; }

    subject="Offene PRs: ${LISTED} älter als 3 Tage"
    if [[ "$CLOSED" =~ ^[0-9]+$ ]] && (( CLOSED > 0 )); then
        subject="${subject}, ${CLOSED} geschlossen"
    fi
    if [[ -n "$AUDIT_LINE" ]]; then
        {
            printf '%s\n\n' "$AUDIT_LINE"
            cat "$tmp/body.txt"
        } >"$tmp/body-with-audit.txt"
        mv "$tmp/body-with-audit.txt" "$tmp/body.txt"
    fi
fi

if [[ "$DRY" == "1" ]]; then
    printf 'Subject: %s\n\n' "$subject"
    cat "$tmp/body.txt"
    if [[ "$N_EXTERNAL" != "0" ]]; then
        printf '\nMail: %s\n\n' "$EXTERNAL_SUBJECT"
        cat "$tmp/external.txt"
    fi
    exit 0
fi

# The list itself is never mailed (owner decision 2026-12-01): it goes to the log and to the state
# dir. Two things mail, each on its own: open PRs from outside contributors (needs-decision, owner
# decision 2026-12-26) and an overdue loop (model audit, usage review; needs-fix). Nothing else
# signals either.
mkdir -p "$STATE"
kept="${STATE}/stale-last-list.txt"
{ printf 'Subject: %s\n\n' "$subject"; cat "$tmp/body.txt"; } >"$kept" 2>/dev/null || true
log "$subject"
cat "$tmp/body.txt"

if [[ "$n_items" != "0" ]]; then
    record "$LISTED" "$CLOSED"
fi

MAIL_TO=""
send_mail() {  # subject body-file verdict-args…
    local subject="$1" body="$2"
    shift 2
    if [[ -z "$MAIL_TO" ]]; then
        CONFIG_FILE="${HOME}/.config/whispershortcut-implementer/env"
        if [[ -f "$CONFIG_FILE" ]]; then
            set -a
            # shellcheck disable=SC1090
            source "$CONFIG_FILE" || warn "could not read ${CONFIG_FILE}"
            set +a
        fi
        MAIL_TO="${AUDIT_MAIL_TO:-mail@magnus-goedde.de}"
    fi
    python3 "${REPO_ROOT}/scripts/send-report-mail.py" --to "$MAIL_TO" --subject "$subject" \
        --body-file "$body" "$@" || warn "could not send mail — see ${kept}"
}

if [[ "$N_EXTERNAL" != "0" ]]; then
    log "$EXTERNAL_SUBJECT"
    cat "$tmp/external.txt"
    send_mail "$EXTERNAL_SUBJECT" "$tmp/external.txt" \
        --verdict needs-decision --verdict-count "$N_EXTERNAL" \
        --verdict-detail "Reviewen, mergen oder schließen. Der Merge-Train nimmt sie nur mit dem Label ${LABEL} und nie als Entwurf."
    notify "PRs von anderen" "$EXTERNAL_SUBJECT"
fi

if [[ -n "$AUDIT_LINE" ]]; then
    printf '%s\n' "$AUDIT_LINE" >"$tmp/overdue.txt"
    send_mail "${OVERDUE_LABELS} überfällig" "$tmp/overdue.txt" \
        --verdict needs-fix --verdict-detail "Überfällig: ${OVERDUE_LABELS}. Nachholen wie in der Mail; nichts startet es von allein."
    notify "Überfällige Loops" "${OVERDUE_LABELS} überfällig"
fi
exit 0
