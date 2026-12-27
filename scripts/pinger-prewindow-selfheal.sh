#!/usr/bin/env bash
# Pre-window self-heal for the pinger watchdog.
#
# GitHub repeatedly drops the evening Recorder night watch bootstrap slots
# (6:20 / 8:20 / 8:50 PM PKT); on 2026-12-26 all of them dropped and coverage
# only started when a human-side check dispatched at 9:02 PM PKT. The pinger
# watchdog already runs at :23/:53 every hour, so its 8:23 PM and 8:53 PM PKT
# slots land inside the pre-window. In that window only (8:20-9:10 PM PKT =
# 15:20-16:10 UTC), if neither Stream Recorder nor Recorder night watch has an
# active/queued run, dispatch Recorder night watch once; it waits for the
# 9 PM PKT window itself and then bootstraps the recorder wait_for_live chain.
# Idempotent: a dispatched night watch is active/queued, so the next slot
# sees it and skips. Outside the pre-window this never dispatches; the
# existing night alert logic in pinger-watchdog.yml is unchanged.
#
# Test hooks (never set in the workflow): PINGER_NOW_UTC=HH:MM,
# PINGER_RECORDER_RUNS_FILE / PINGER_NIGHTWATCH_RUNS_FILE (mock run lists),
# PINGER_DRY_RUN=1 (print the dispatch instead of sending it).
set -uo pipefail

emit() { # emit <selfheal> <reason>
  echo "selfheal=$1 reason=$2"
  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    echo "selfheal=$1" >> "$GITHUB_OUTPUT"
    echo "selfheal_reason=$2" >> "$GITHUB_OUTPUT"
  fi
  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    echo "pre-window self-heal: $1 ($2)" >> "$GITHUB_STEP_SUMMARY"
  fi
}

NOW_UTC="${PINGER_NOW_UTC:-$(date -u +%H:%M)}"
H="${NOW_UTC%%:*}"; M="${NOW_UTC##*:}"
MINUTES=$(( 10#$H * 60 + 10#$M ))
# 15:20-16:10 UTC = 8:20-9:10 PM PKT.
if (( MINUTES < 15 * 60 + 20 || MINUTES > 16 * 60 + 10 )); then
  emit skipped "outside pre-window (${NOW_UTC} UTC)"
  exit 0
fi

API="https://api.github.com/repos/${GITHUB_REPOSITORY:-}/actions"
AUTH=(-H "Authorization: Bearer ${GH_TOKEN:-}" -H "Accept: application/vnd.github+json")

fetch_runs() { # fetch_runs <workflow-file> <mock-file-or-empty>
  if [[ -n "$2" ]]; then cat "$2"; return 0; fi
  curl -fsS --max-time 30 "${AUTH[@]}" "${API}/workflows/$1/runs?per_page=20" 2>/dev/null
}

count_active() { # count_active <runs-json>
  printf '%s' "$1" | jq -r '
    [.workflow_runs[]
     | select(.status == "in_progress" or .status == "queued"
              or .status == "waiting" or .status == "requested"
              or .status == "pending")] | length' 2>/dev/null
}

RECORDER_JSON=$(fetch_runs stream-recorder.yml "${PINGER_RECORDER_RUNS_FILE:-}") || RECORDER_JSON=""
NIGHTWATCH_JSON=$(fetch_runs recorder-night-watch.yml "${PINGER_NIGHTWATCH_RUNS_FILE:-}") || NIGHTWATCH_JSON=""
RECORDER_ACTIVE=$(count_active "$RECORDER_JSON")
NIGHTWATCH_ACTIVE=$(count_active "$NIGHTWATCH_JSON")

# Never blind-fire: if either run list could not be read, report failure
# (the workflow alerts on this) instead of dispatching a duplicate.
if [[ ! "$RECORDER_ACTIVE" =~ ^[0-9]+$ || ! "$NIGHTWATCH_ACTIVE" =~ ^[0-9]+$ ]]; then
  emit failed "could not read recorder/night-watch run lists at ${NOW_UTC} UTC; not dispatching blind"
  exit 0
fi

if (( RECORDER_ACTIVE > 0 || NIGHTWATCH_ACTIVE > 0 )); then
  emit skipped "coverage already active/queued (recorder=${RECORDER_ACTIVE} night-watch=${NIGHTWATCH_ACTIVE})"
  exit 0
fi

# Nothing active/queued in the pre-window: every bootstrap slot was dropped
# or has not landed yet. Dispatch Recorder night watch; pre-9 PM it waits
# for the window, then dispatches the recorder wait_for_live chain.
if [[ "${PINGER_DRY_RUN:-}" == "1" ]]; then
  emit dispatched "dry-run: would dispatch recorder-night-watch.yml at ${NOW_UTC} UTC (no active/queued recorder or night watch)"
  exit 0
fi

CODE=$(curl -sS --max-time 30 -o /tmp/pinger-dispatch.out -w "%{http_code}" \
  -X POST "${AUTH[@]}" \
  "${API}/workflows/recorder-night-watch.yml/dispatches" \
  -d "{\"ref\":\"${DISPATCH_REF:-main}\"}" 2>/dev/null) || CODE="000"

if [[ "$CODE" == "204" ]]; then
  emit dispatched "dispatched Recorder night watch at ${NOW_UTC} UTC (8:20-9:10 PM PKT pre-window, no active/queued recorder or night watch)"
else
  emit failed "Recorder night watch dispatch returned HTTP ${CODE} at ${NOW_UTC} UTC"
fi
