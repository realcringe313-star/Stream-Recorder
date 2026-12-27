#!/usr/bin/env bash
# Regression: GitHub drops evening night-watch bootstrap slots (2026-12-26:
# all dropped, coverage restored manually 9:02 PM PKT). The pinger watchdog's
# 8:23/8:53 PM PKT slots must self-heal by dispatching Recorder night watch
# when nothing is active/queued, and must never dispatch in daytime, at
# night, or on top of existing coverage. Existing night alert logic stays.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/scripts/pinger-prewindow-selfheal.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAIL=0

printf '%s' '{"workflow_runs":[]}' > "$TMP/none.json"
printf '%s' '{"workflow_runs":[{"status":"completed"}]}' > "$TMP/completed.json"
printf '%s' '{"workflow_runs":[{"status":"in_progress"}]}' > "$TMP/active.json"
printf '%s' '{"workflow_runs":[{"status":"queued"}]}' > "$TMP/queued.json"
printf '%s' 'not json' > "$TMP/broken.json"

check() { # check <label> <now-utc> <recorder> <nightwatch> <expect>
  local out
  out=$(PINGER_NOW_UTC="$2" PINGER_DRY_RUN=1 \
    PINGER_RECORDER_RUNS_FILE="$TMP/$3" PINGER_NIGHTWATCH_RUNS_FILE="$TMP/$4" \
    GITHUB_OUTPUT= GITHUB_STEP_SUMMARY= bash "$SCRIPT")
  if [[ "$out" == *"selfheal=$5"* ]]; then
    echo "GREEN $1 -> $out"
  else
    echo "RED   $1 -> $out (expected selfheal=$5)"; FAIL=1
  fi
}

# 15:53 UTC = 8:53 PM PKT, all bootstrap slots dropped -> dispatch.
check "pre-window none dispatches"      15:53 completed.json completed.json dispatched
# 15:23 UTC = 8:23 PM PKT early slot, nothing yet -> dispatch (waits to 9 PM).
check "early pre-window dispatches"     15:23 none.json      none.json      dispatched
# Existing coverage must never get a duplicate dispatch.
check "active recorder skips"           15:53 active.json    completed.json skipped
check "queued night watch skips"        15:53 completed.json queued.json    skipped
check "active night watch skips"        15:53 completed.json active.json    skipped
# Daytime and night: never dispatch from the pre-window path.
check "daytime none skips"              10:00 none.json      none.json      skipped
check "morning none skips"              04:53 none.json      none.json      skipped
check "night none skips (alert path)"   18:53 completed.json completed.json skipped
check "after window 9:23 PM PKT skips"  16:23 completed.json completed.json skipped
# Unreadable run lists: fail loudly, never blind-fire.
check "broken run list fails"           15:53 broken.json    completed.json failed

python3 - "$ROOT" <<'PY' || FAIL=1
from pathlib import Path
import sys, yaml

root = Path(sys.argv[1])
w = yaml.safe_load((root / '.github/workflows/pinger-watchdog.yml').read_text())
on = w.get('on', w.get(True, {}))
crons = [item['cron'] for item in on['schedule']]
assert '23,53 * * * *' in crons, 'pinger slots :23/:53 must stay (8:23/8:53 PM PKT pre-window)'
assert w['permissions'].get('actions') == 'write', \
    'pinger needs actions:write scoped to this workflow to dispatch night watch'

steps = w['jobs']['watchdog']['steps']
names = [s.get('name', '') for s in steps]
assert any('self-heal' in n.lower() for n in names), 'pre-window self-heal step missing'
body = '\n'.join(str(s.get('run', '')) for s in steps)
assert 'pinger-prewindow-selfheal.sh' in body
# Existing night behavior/grace/alert logic unchanged.
assert 'DONE_AGE_MIN > 10' in body, 'hourly rollover grace must stay'
assert 'coverage LOST' in body, 'night coverage-lost alert must stay'
assert 'Night coverage is intentionally paused during daytime PKT.' in body
# Discord only on actual self-heal dispatch or failure, never on skip.
alert_steps = [s for s in steps if 'selfheal' in str(s.get('if', ''))]
assert alert_steps, 'self-heal Discord step missing'
for s in alert_steps:
    cond = str(s['if'])
    assert "dispatched" in cond and "failed" in cond and "skipped" not in cond, cond

nw = yaml.safe_load((root / '.github/workflows/recorder-night-watch.yml').read_text())
nwon = nw.get('on', nw.get(True, {}))
assert 'workflow_dispatch' in nwon, 'night watch must accept workflow_dispatch'
print('GREEN workflow wiring: cron, actions:write, self-heal step, night alert unchanged')
PY

if (( FAIL )); then echo "RESULT: RED pinger pre-window self-heal"; exit 1; fi
echo "RESULT: all pinger pre-window self-heal checks passed"
