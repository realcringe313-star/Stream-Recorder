#!/usr/bin/env bash
# Sniper C2 regression: a failed recording/process/upload must preserve any
# captured media as a 30-day rescue artifact BEFORE cleanup deletes it, and
# the job must conclude failure (not green) after preservation. Mirrors the
# main recorder's C2 outcome-gated artifact + final gate.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
python3 - "$ROOT/.github/workflows/stream-sniper.yml" <<'PY'
import pathlib, re, sys, yaml
w = yaml.safe_load(pathlib.Path(sys.argv[1]).read_text())
steps = w['jobs']['sniper']['steps']
names = [s.get('name', '') for s in steps]
def step(name):
    if name not in names:
        print(f'RED: missing step: {name}'); sys.exit(1)
    return steps[names.index(name)]
fail = []
def check(cond, msg):
    print(('  PASS: ' if cond else '  FAIL: ') + msg)
    if not cond:
        fail.append(msg)

rescue = step('Upload partial sniper recording on failure')
gate = step('Fail job if sniper recording or upload failed')
cleanup = step('Cleanup')
lock_release = step('Release recording lock')

expected_if = ("always() && steps.lock.outputs.proceed == 'true' && "
               "(steps.record.outputs.recording_success != 'true' || "
               "steps.process.outcome != 'success' || "
               "steps.upload.outcome != 'success')")
for label, st in (('rescue', rescue), ('gate', gate)):
    got = ' '.join(str(st.get('if', '')).split())
    check(got == expected_if, f'{label} outcome-gated on record/process/upload (got: {got})')
    check('failure()' not in got, f'{label} not gated on failure() alone')

uses = str(rescue.get('uses', ''))
m = re.fullmatch(r'actions/upload-artifact@v(\d+)', uses)
check(m is not None and int(m.group(1)) >= 4,
      f'rescue uses upload-artifact v4 or newer (got: {uses})')
with_ = rescue.get('with') or {}
check(with_.get('retention-days') == 30, 'rescue retention is 30 days')
check(with_.get('if-no-files-found') == 'ignore', 'rescue ignores no-files (nothing captured)')
check('github.run_id' in str(with_.get('name', '')), 'rescue artifact name is per-run')
paths = str(with_.get('path', ''))
check('/tmp/stream-sniper/**' in paths, 'rescue preserves RECORD_DIR contents')
check('*.mp4' in paths and '*.ts' in paths, 'rescue preserves workspace media/tracks')
check('cookies' not in paths, 'rescue never uploads cookies')

check('exit 1' in str(gate.get('run', '')), 'red gate exits 1')
check(names.index('Upload partial sniper recording on failure')
      < names.index('Fail job if sniper recording or upload failed')
      < names.index('Cleanup'),
      'rescue then gate run before cleanup deletes media')
check(names.index('Auto-retry')
      < names.index('Upload partial sniper recording on failure'),
      'notify/auto-retry still run before preservation')
check(str(cleanup.get('if', '')).strip() == 'always()', 'cleanup still always() after gate')
check('always()' in str(lock_release.get('if', '')), 'lock release still always() after gate')

# Truth table for the gated condition (proceed, recording_success, process, upload)
def gated(proceed, rec, proc, upl):
    return proceed == 'true' and (rec != 'true' or proc != 'success' or upl != 'success')
cases = [
    (('true', 'true', 'success', 'success'), False, 'full success stays green, no artifact'),
    (('true', 'false', 'skipped', 'skipped'), True, 'recording failure preserved + red'),
    (('true', 'true', 'failure', 'skipped'), True, 'process failure preserved + red'),
    (('true', 'true', 'success', 'failure'), True, 'upload failure preserved + red'),
    (('false', '', 'skipped', 'skipped'), False, 'deferred to main recorder: no gate'),
    (('', '', 'skipped', 'skipped'), False, 'not live: no gate'),
]
for args, want, msg in cases:
    check(gated(*args) == want, msg)

if fail:
    print(f'sniper rescue artifact: {len(fail)} FAILED')
    sys.exit(1)
print('GREEN: sniper rescue artifact + red gate contract passed')
PY
