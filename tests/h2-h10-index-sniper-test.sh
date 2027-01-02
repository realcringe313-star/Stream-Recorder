#!/usr/bin/env bash
# H2/H10 (2027-01-02): sniper is manual-only (header must not claim fictional
# triggers, complete-notify checks upload outcome); index persists before
# notify, provisional entry after first verified permanent copy, all parts
# stored, CAS writers rebuild, chat files commit separately from the index.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FAILURES=0
ok()  { echo "  ✅ $1"; }
bad() { echo "  ❌ $1"; FAILURES=$((FAILURES + 1)); }

echo "── H2: sniper header truthful, notify outcome-gated ──"
grep -q "MANUAL-ONLY" "$ROOT/.github/workflows/stream-sniper.yml" \
  && ok "sniper header says manual-only" || bad "sniper header not corrected"
grep -q 'repository_dispatch "ping-sniper"' "$ROOT/.github/workflows/stream-sniper.yml" \
  && bad "sniper header still claims ping-sniper dispatch" || ok "no fictional ping-sniper claim"
grep -q "steps.upload.outcome == 'success'" "$ROOT/.github/workflows/stream-sniper.yml" \
  && ok "sniper complete-notify checks upload outcome" || bad "sniper notify ignores upload outcome"

echo "── H10: notify after index persist in both workflows ──"
for wf in stream-recorder stream-sniper; do
  idx=$(grep -n 'name: "Update statistics"' "$ROOT/.github/workflows/$wf.yml" | cut -d: -f1)
  ntf=$(grep -n 'Notify on recording complete' "$ROOT/.github/workflows/$wf.yml" | cut -d: -f1)
  [[ -n "$idx" && -n "$ntf" && "$idx" -lt "$ntf" ]] \
    && ok "$wf: index step ($idx) before notify ($ntf)" || bad "$wf: notify still before index"
  grep -q "steps.index.outcome == 'success'" "$ROOT/.github/workflows/$wf.yml" \
    && ok "$wf: notify gated on index success" || bad "$wf: notify not gated on index"
done
grep -q "_persist_provisional_index" "$ROOT/scripts/upload-clouds.sh" \
  && ok "provisional index persisted during upload" || bad "provisional index missing"
grep -q 'git add data/chat/' "$ROOT/.github/workflows/chat-archiver.yml" \
  && ! grep -q 'git add data/chat/ data/recordings.json' "$ROOT/.github/workflows/chat-archiver.yml" \
  && ok "chat files commit separately from recordings.json" || bad "chat/index still one commit"

echo "── H10 functional: provisional entry, all parts, CAS rebuild ──"
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"
cat > "$TMP/bin/curl" <<'PY'
#!/usr/bin/env python3
import base64, json, os, pathlib, sys
state = pathlib.Path(os.environ['MOCK_STATE']); args = sys.argv[1:]
def opt(f): return args[args.index(f)+1] if f in args else None
method = opt('-X') or 'GET'; output = opt('-o')
def reply(code, body=''):
    if output: pathlib.Path(output).write_text(body)
    else: sys.stdout.write(body)
    if '%{http_code}' in (opt('-w') or ''): sys.stdout.write(str(code))
    raise SystemExit(0)
url = next((a for a in args if a.startswith('https://')), '')
if '/contents/data/recordings.json' not in url: reply(404, '{}')
remote = json.loads((state/'remote.json').read_text()); version = int((state/'version').read_text())
if method == 'PUT':
    raw = opt('-d'); payload = json.loads(pathlib.Path(raw[1:]).read_text() if raw.startswith('@') else raw)
    puts = int((state/'puts').read_text()) + 1; (state/'puts').write_text(str(puts))
    if os.environ.get('CAS') == '1' and puts == 1:
        remote.insert(0, {'video_id':'concurrent1','title':'Concurrent','date':'2026-10-01','duration_sec':600})
        version += 1
        (state/'remote.json').write_text(json.dumps(remote)); (state/'version').write_text(str(version))
        reply(409, '{"message":"conflict"}')
    if payload.get('sha') != str(version): reply(409, '{"message":"conflict"}')
    (state/'remote.json').write_text(base64.b64decode(payload['content']).decode())
    (state/'version').write_text(str(version+1))
    reply(200, '{"commit":{"sha":"offline"}}')
reply(200, json.dumps({'sha':str(version),'content':base64.b64encode(json.dumps(remote).encode()).decode()}))
PY
printf '#!/bin/bash\nexit 0\n' > "$TMP/bin/sleep"
chmod +x "$TMP/bin/curl" "$TMP/bin/sleep"
printf '[{"video_id":"oldrecord01","title":"Old","date":"2026-01-01","duration_sec":600}]' > "$TMP/remote.json"
printf '1' > "$TMP/version"; printf '0' > "$TMP/puts"; : > "$TMP/gh-env"; : > "$TMP/gh-output"
run_writer() { # $1=script $2=function
  PATH="$TMP/bin:$PATH" MOCK_STATE="$TMP" CAS=1 \
    GH_PAT='offline-test-token' GITHUB_REPOSITORY='owner/repo' \
    GITHUB_ENV="$TMP/gh-env" GITHUB_OUTPUT="$TMP/gh-output" \
    STREAM_VIDEO_ID='newrecord01' STREAM_CHANNEL='The Muslim Lantern' \
    STREAM_TITLE='Split recording' RECORD_DURATION_SEC=600 RECORD_SIZE_BYTES=1024 \
    STREAM_URL='https://www.youtube.com/watch?v=newrecord01' \
    INDEX_STATUS=provisional \
    ARCHIVE_LINKS='Part1|https://archive.org/details/tml-a;Part2|https://archive.org/details/tml-b' \
    MEGA_LINKS='Part1|https://mega.nz/file/a#x;Part2|https://mega.nz/file/b#y' \
    bash -c 'source "$1/scripts/$2"; "$3"' _ "$ROOT" "$1" "$2" > "$TMP/run.log" 2>&1
}
if run_writer update-stats.sh update_recordings_json; then ok "update-stats provisional write survives CAS conflict"; else bad "update-stats provisional failed: $(tail -3 "$TMP/run.log")"; fi
jq -e '.[]|select(.video_id=="concurrent1")' "$TMP/remote.json" >/dev/null \
  && ok "concurrent writer preserved" || bad "concurrent writer erased"
jq -e '.[]|select(.video_id=="newrecord01")|(.index_status=="provisional" and (.archive_links|length)==2 and (.mega_links|length)==2 and .archive_link=="https://archive.org/details/tml-a")' "$TMP/remote.json" >/dev/null \
  && ok "provisional entry stores all parts per host" || bad "all-parts/provisional wrong: $(cat "$TMP/remote.json")"
# Gallery writer: CAS rebuild, must not touch chat_url, must keep all parts.
printf '1' > "$TMP/version"; printf '0' > "$TMP/puts"
jq 'map(if .video_id=="newrecord01" then .chat_url="https://example/chat.json" else . end)' "$TMP/remote.json" > "$TMP/r2" && mv "$TMP/r2" "$TMP/remote.json"
if run_writer update-links.sh update_recordings_json; then ok "update-links CAS rebuild succeeds"; else bad "update-links failed: $(tail -3 "$TMP/run.log")"; fi
jq -e '.[]|select(.video_id=="newrecord01")|(.chat_url=="https://example/chat.json" and (.archive_links|length)==2)' "$TMP/remote.json" >/dev/null \
  && ok "gallery writer preserves chat_url + all parts" || bad "gallery writer clobbered chat/parts"
jq -e '.[]|select(.video_id=="concurrent1")' "$TMP/remote.json" >/dev/null \
  && ok "gallery CAS preserved concurrent writer" || bad "gallery CAS erased concurrent writer"

echo ""
if (( FAILURES == 0 )); then echo "✅ h2-h10: all checks passed"; exit 0; fi
echo "❌ h2-h10: $FAILURES failure(s)"; exit 1
