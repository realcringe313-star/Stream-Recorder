#!/usr/bin/env bash
# Simulation of mooda's PINGER_WATCHDOG_PREWINDOW.md test cases (mocked
# clock + run lists, dry-run dispatch). Incident replay: 2026-12-26 GitHub
# dropped 6:20/8:20/8:50 PM PKT bootstraps, pinger was daytime-paused.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/scripts/pinger-prewindow-selfheal.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAIL=0
NOW_EPOCH=1798500000

# Mock run lists with created_at relative to NOW_EPOCH.
python3 - "$TMP" "$NOW_EPOCH" <<'PY'
import json, sys
from datetime import datetime, timezone
tmp, now = sys.argv[1], int(sys.argv[2])
def iso(age_min):
    return datetime.fromtimestamp(now - age_min * 60, timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
def write(name, runs):
    with open(f'{tmp}/{name}', 'w') as f:
        json.dump({'workflow_runs': [
            {'status': s, 'created_at': iso(a)} for s, a in runs]}, f)
write('none.json', [])
write('daytime.json', [('completed', 600)])          # last run daytime
write('active.json', [('in_progress', 30)])
write('queued.json', [('queued', 30)])
write('recent.json', [('queued', 3)])                # created 3 min ago
write('tonight.json', [('completed', 40)])           # ran tonight, now done
open(f'{tmp}/broken.json', 'w').write('not json')
PY

check() { # check <label> <now-utc> <recorder> <nightwatch> <expect> <expect-rc> [dispatch-fail]
  local out rc
  out=$(PINGER_NOW_UTC="$2" PINGER_NOW_EPOCH="$NOW_EPOCH" PINGER_DRY_RUN=1 \
    PINGER_DISPATCH_FAIL="${7:-}" \
    PINGER_RECORDER_RUNS_FILE="$TMP/$3" PINGER_NIGHTWATCH_RUNS_FILE="$TMP/$4" \
    GITHUB_OUTPUT= GITHUB_STEP_SUMMARY= bash "$SCRIPT" 2>&1); rc=$?
  if [[ "$out" == *"selfheal=$5"* && "$rc" == "$6" ]]; then
    echo "GREEN $1 -> selfheal=$5 rc=$rc"
  else
    echo "RED   $1 -> $out rc=$rc (expected selfheal=$5 rc=$6)"; FAIL=1
  fi
}

# UTC = PKT-5. 15:53 UTC = 8:53 PM PKT heal; 15:23 = 8:23 PM observe.
check "1 dropped bootstrap heals"     15:53 daytime.json daytime.json dispatched 0
check "2 healthy pre-window"          15:53 active.json  daytime.json skipped 0
check "3 queued is coverage"          15:53 queued.json  daytime.json skipped 0
check "4 observe does not heal"       15:23 daytime.json daytime.json observed 0
check "5 daytime pause preserved"     10:23 none.json    none.json    skipped 0
check "6 API error heal alerts+fails" 15:53 broken.json  daytime.json failed 1
check "7 dispatch+fallback fail"      15:53 daytime.json daytime.json failed 1 all
check "7b fallback recorder heals"    15:53 daytime.json daytime.json dispatched 0 nightwatch
check "8 cooldown no double"          15:53 daytime.json recent.json  skipped 0
check "9 delayed heal 9:23 PM PKT"    16:23 daytime.json daytime.json dispatched 0
check "9b ran tonight: night logic"   16:23 tonight.json daytime.json skipped 0
check "10 normal night unchanged"     20:23 active.json  daytime.json skipped 0
check "observe API error no blind"    15:23 broken.json  daytime.json observed 0
check "completed polling not cover"   15:53 tonight.json tonight.json dispatched 0

python3 - "$ROOT" <<'PY' || FAIL=1
from pathlib import Path
import sys, yaml

root = Path(sys.argv[1])
w = yaml.safe_load((root / '.github/workflows/pinger-watchdog.yml').read_text())
on = w.get('on', w.get(True, {}))
crons = [item['cron'] for item in on['schedule']]
assert '23,53 * * * *' in crons, 'pinger :23/:53 slots = 8:23/8:53 PM PKT observe/heal'
assert w['permissions'].get('actions') == 'write', 'actions:write scoped to this workflow'
steps = w['jobs']['watchdog']['steps']
body = '\n'.join(str(s.get('run', '')) for s in steps)
assert 'pinger-prewindow-selfheal.sh' in body
assert 'DONE_AGE_MIN > 10' in body and 'coverage LOST' in body, 'night grace/alert unchanged'
notify = [s for s in steps if 'selfheal' in str(s.get('if', ''))]
assert notify and all('always()' in str(s['if']) for s in notify), \
    'Discord step must run even when heal step fails'
assert all('dispatched' in str(s['if']) and 'failed' in str(s['if'])
           and 'observed' not in str(s['if']) for s in notify)
nw = yaml.safe_load((root / '.github/workflows/recorder-night-watch.yml').read_text())
assert 'workflow_dispatch' in nw.get('on', nw.get(True, {}))
print('GREEN workflow wiring: cron, actions:write, notify-on-dispatch/fail, night logic kept')
PY

if (( FAIL )); then echo "RESULT: RED pinger pre-window self-heal"; exit 1; fi
echo "RESULT: all pinger pre-window self-heal simulation cases passed"
