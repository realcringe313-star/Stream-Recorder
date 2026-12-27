#!/usr/bin/env bash
# Pre-window self-heal for the pinger watchdog (mooda draft
# PINGER_WATCHDOG_PREWINDOW.md, 2026-12-27).
#
# GitHub repeatedly drops the evening Recorder night watch bootstrap slots
# (6:20 / 8:20 / 8:50 PM PKT); on 2026-12-26 all dropped and coverage only
# started when a check dispatched at 9:02 PM PKT. The pinger already runs at
# :23/:53 hourly, landing 8:23 and 8:53 PM PKT:
#   8:20-8:52 PM PKT  observe only (8:50 bootstrap may still land), no alert
#   8:53 PM PKT on    heal: if neither Stream Recorder nor Recorder night
#                     watch is active/queued, dispatch Recorder night watch
#                     (it waits for the 9 PM window, then bootstraps the
#                     recorder wait_for_live chain); if that dispatch fails,
#                     fall back to dispatching Stream Recorder directly.
#   after 9 PM PKT    delayed heal still heals, but only while no recorder
#                     run has started tonight; once tonight has run, the
#                     existing night alert/grace logic owns the night.
# Queued counts as coverage; a completed polling run does not. API error:
# never dispatch blind — alert and fail in heal mode. Cooldown: any
# recorder/night-watch run created in the last 10 minutes blocks a dispatch.
#
# Test hooks (never set in the workflow): PINGER_NOW_UTC=HH:MM,
# PINGER_NOW_EPOCH, PINGER_RECORDER_RUNS_FILE / PINGER_NIGHTWATCH_RUNS_FILE
# (mock run lists), PINGER_DRY_RUN=1, PINGER_DISPATCH_FAIL=nightwatch|all.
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
NOW_EPOCH="${PINGER_NOW_EPOCH:-$(date +%s)}"
H="${NOW_UTC%%:*}"; M="${NOW_UTC##*:}"
UTC_MIN=$(( 10#$H * 60 + 10#$M ))
PKT_MIN=$(( (UTC_MIN + 300) % 1440 ))

# Before 8:20 PM PKT (and after the 7 AM PKT night end): daytime pause.
if (( PKT_MIN >= 420 && PKT_MIN < 1220 )); then
  emit skipped "daytime pause (${NOW_UTC} UTC)"
  exit 0
fi
MODE="heal"
if (( PKT_MIN >= 1220 && PKT_MIN < 1253 )); then MODE="observe"; fi

API="https://api.github.com/repos/${GITHUB_REPOSITORY:-}/actions"
AUTH=(-H "Authorization: Bearer ${GH_TOKEN:-}" -H "Accept: application/vnd.github+json")

fetch_runs() { # fetch_runs <workflow-file> <mock-file-or-empty>
  if [[ -n "$2" ]]; then cat "$2"; return 0; fi
  curl -fsS --max-time 30 "${AUTH[@]}" "${API}/workflows/$1/runs?per_page=20" 2>/dev/null
}

# Prints: active_count recent10m_count tonight_count (tonight = created at
# or after 8:20 PM PKT today; only meaningful for the recorder list).
summarize() { # summarize <runs-json>
  printf '%s' "$1" | jq -r --argjson now "$NOW_EPOCH" --argjson pktmin "$PKT_MIN" '
    def epoch: (try fromdateiso8601 catch 0);
    [.workflow_runs[]] as $runs
    | [ ($runs | map(select(.status == "in_progress" or .status == "queued"
              or .status == "waiting" or .status == "requested"
              or .status == "pending")) | length),
        ($runs | map(select((.created_at | epoch) > $now - 600)) | length),
        ($runs | map(select((.created_at | epoch)
              >= $now - (($pktmin - 1220 + 1440) % 1440) * 60)) | length)
      ] | @tsv' 2>/dev/null
}

RECORDER_JSON=$(fetch_runs stream-recorder.yml "${PINGER_RECORDER_RUNS_FILE:-}") || RECORDER_JSON=""
NIGHTWATCH_JSON=$(fetch_runs recorder-night-watch.yml "${PINGER_NIGHTWATCH_RUNS_FILE:-}") || NIGHTWATCH_JSON=""
read -r REC_ACTIVE REC_RECENT REC_TONIGHT <<< "$(summarize "$RECORDER_JSON")"
read -r NW_ACTIVE NW_RECENT _ <<< "$(summarize "$NIGHTWATCH_JSON")"

if [[ ! "$REC_ACTIVE" =~ ^[0-9]+$ || ! "$NW_ACTIVE" =~ ^[0-9]+$ ]]; then
  if [[ "$MODE" == "observe" ]]; then
    echo "::warning::pre-window observe: could not read run lists; heal run will re-check"
    emit observed "observe: run lists unreadable at ${NOW_UTC} UTC, no blind dispatch"
    exit 0
  fi
  emit failed "cannot verify coverage: run-list API error at ${NOW_UTC} UTC; no blind dispatch"
  exit 1
fi

if (( REC_ACTIVE > 0 || NW_ACTIVE > 0 )); then
  emit skipped "coverage active/queued (recorder=${REC_ACTIVE} night-watch=${NW_ACTIVE})"
  exit 0
fi

if [[ "$MODE" == "observe" ]]; then
  echo "::warning::pre-window: no coverage yet, heal at 8:53 PM PKT if still missing"
  emit observed "observe: no active/queued coverage yet at ${NOW_UTC} UTC; heal at 8:53 PM PKT"
  exit 0
fi

# Delayed heal after 9 PM PKT only while tonight never started; after a
# recorder run tonight, existing night alert/grace logic owns it.
if (( PKT_MIN >= 1260 || PKT_MIN < 420 )) && (( REC_TONIGHT > 0 )); then
  emit skipped "recorder already ran tonight; night alert logic owns coverage"
  exit 0
fi

# 10-minute cooldown: a just-landed bootstrap/heal must not double-dispatch.
if (( REC_RECENT > 0 || NW_RECENT > 0 )); then
  emit skipped "cooldown: recorder/night-watch run created in last 10 minutes"
  exit 0
fi

dispatch() { # dispatch <workflow-file> <json-body> <fail-key>
  if [[ "${PINGER_DRY_RUN:-}" == "1" ]]; then
    [[ "${PINGER_DISPATCH_FAIL:-}" == "all" || "${PINGER_DISPATCH_FAIL:-}" == "$3" ]] && return 1
    return 0
  fi
  local code
  code=$(curl -sS --max-time 30 -o /tmp/pinger-dispatch.out -w "%{http_code}" \
    -X POST "${AUTH[@]}" "${API}/workflows/$1/dispatches" -d "$2" 2>/dev/null) || code="000"
  [[ "$code" == "204" ]]
}

REF="${DISPATCH_REF:-main}"
if dispatch recorder-night-watch.yml "{\"ref\":\"${REF}\"}" nightwatch; then
  emit dispatched "no active/queued coverage in pre-window; dispatched Recorder night watch at ${NOW_UTC} UTC (bootstraps appear dropped)"
  exit 0
fi
echo "::warning::night-watch dispatch failed; falling back to Stream Recorder dispatch"
if dispatch stream-recorder.yml \
    "{\"ref\":\"${REF}\",\"inputs\":{\"wait_for_live\":\"true\",\"wait_max_hours\":\"1\"}}" recorder; then
  emit dispatched "night-watch dispatch failed; dispatched Stream Recorder wait_for_live fallback at ${NOW_UTC} UTC"
  exit 0
fi
emit failed "self-heal dispatch failed (night watch and recorder fallback) at ${NOW_UTC} UTC; coverage missing"
exit 1
