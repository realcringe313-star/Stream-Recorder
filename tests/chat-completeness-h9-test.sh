#!/usr/bin/env bash
# Audit H9: a partial chat (>0 messages) counted as complete, blocked
# recapture, and a smaller capture could overwrite a fuller one;
# chat_url was trusted unverified; the archiver scanned only newest six.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
Q="$ROOT/scripts/chat/chat_quality.py"
FAIL=0
ok()  { echo "  ✅ $1"; }
bad() { echo "  ❌ $1"; FAIL=$((FAIL + 1)); }
command -v node >/dev/null && command -v jq >/dev/null || { echo "  ⏭  node/jq missing"; exit 0; }

TMP=$(mktemp -d); trap 'rm -rf "$TMP"; kill ${SRV:-} 2>/dev/null' EXIT
mkdir -p "$TMP/bin" "$TMP/chat" "$TMP/www"

# chat spanning $2 seconds with $3 messages (t spread evenly)
mkchat() { python3 - "$1" "$2" "$3" <<'PY'
import json, sys
path, span, n = sys.argv[1], float(sys.argv[2]), int(sys.argv[3])
msgs = [{"t": round(span * i / max(1, n - 1), 1) if n > 1 else 0,
         "a": f"u{i}", "m": f"msg {i}"} for i in range(n)]
json.dump({"messages": msgs}, open(path, "w"))
PY
}

echo "── completeness: span/count, not >0 ──"
mkchat "$TMP/partial.json" 600 50     # 10 min of a 2h stream
python3 "$Q" stats "$TMP/partial.json" --expected-duration 7200 >/dev/null 2>&1
[[ $? -eq 5 ]] && ok "partial span (600s/7200s) is incomplete, not complete" || bad "partial span accepted"
mkchat "$TMP/full.json" 7150 500
python3 "$Q" stats "$TMP/full.json" --expected-duration 7200 >/dev/null 2>&1
[[ $? -eq 0 ]] && ok "full span is complete" || bad "full span rejected"
python3 "$Q" stats "$TMP/full.json" --expected-count 900 >/dev/null 2>&1
[[ $? -eq 5 ]] && ok "count below expected is incomplete" || bad "short count accepted"
python3 "$Q" stats "$TMP/full.json" >/dev/null 2>&1
[[ $? -eq 5 ]] && ok "no expectation = unknown, never assumed complete" || bad "unknown assumed complete"
mkchat "$TMP/late.json" 7150 10
python3 - "$TMP/late.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); d["messages"] = [dict(m, t=m["t"] + 3600) for m in d["messages"]]
json.dump(d, open(sys.argv[1], "w"))
PY
python3 "$Q" stats "$TMP/late.json" --expected-duration 7200 >/dev/null 2>&1
[[ $? -eq 5 ]] && ok "missing first hour is incomplete" || bad "late-start chat accepted"

echo "── merge: never smaller, multiplicity preserved ──"
printf '%s' '{"messages":[{"t":1,"a":"x","m":"hi"},{"t":1,"a":"x","m":"hi"},{"t":2,"a":"y","m":"yo"}]}' > "$TMP/a.json"
printf '%s' '{"messages":[{"t":1,"a":"x","m":"hi"},{"t":3,"a":"z","m":"new"}]}' > "$TMP/b.json"
python3 "$Q" merge "$TMP/a.json" "$TMP/a.json" "$TMP/b.json" >/dev/null
[[ "$(jq '.messages|length' "$TMP/a.json")" == "4" ]] \
  && ok "union keeps duplicate multiplicity + new row (3+1=4, read-merge-write)" \
  || bad "merge shrank/duplicated wrong: $(jq '.messages|length' "$TMP/a.json")"

echo "── verify-url: 200 + parse + count ──"
mkchat "$TMP/www/chat.json" 7150 500
(cd "$TMP/www" && exec python3 -m http.server 18741 >/dev/null 2>&1) & SRV=$!
sleep 1
python3 "$Q" verify-url "http://127.0.0.1:18741/chat.json" --expected-duration 7200 >/dev/null 2>&1
[[ $? -eq 0 ]] && ok "verified complete chat_url passes" || bad "good chat_url rejected"
python3 "$Q" verify-url "http://127.0.0.1:18741/missing.json" >/dev/null 2>&1
[[ $? -eq 2 ]] && ok "404 chat_url is unverified" || bad "404 chat_url trusted"
python3 "$Q" verify-url "http://127.0.0.1:18741/chat.json" --min-count 900 >/dev/null 2>&1
[[ $? -eq 2 ]] && ok "smaller chat_url fails min-count" || bad "smaller chat_url trusted"

echo "── archive-chat: partial recaptured + merged, smaller never overwrites ──"
# yt-dlp stub: MOCK_SPAN/MOCK_N shape the replay it emits
cat > "$TMP/bin/yt-dlp" <<'EOF'
#!/usr/bin/env bash
out=""; prev=""
for a in "$@"; do [[ "$prev" == "-o" ]] && out="$a"; prev="$a"; done
url="${!#}"; id=$(echo "$url" | grep -oE '[A-Za-z0-9_-]{11}' | tail -1)
out="${out//%(id)s/$id}"; mkdir -p "$(dirname "$out")"
python3 - "${out}.live_chat.json" "${MOCK_SPAN:-7150}" "${MOCK_N:-500}" <<'PY'
import json, sys
path, span, n = sys.argv[1], float(sys.argv[2]), int(sys.argv[3])
with open(path, "w") as fh:
    for i in range(n):
        t = span * i / max(1, n - 1) if n > 1 else 0
        fh.write(json.dumps({"replayChatItemAction": {
            "videoOffsetTimeMsec": str(int(t * 1000)),
            "actions": [{"addChatItemAction": {"item": {"liveChatTextMessageRenderer": {
                "message": {"runs": [{"text": f"msg {i}"}]},
                "authorName": {"simpleText": f"u{i}"}}}}}]}}) + "\n")
PY
EOF
chmod +x "$TMP/bin/yt-dlp"
VID=PARTIALVID1
mkchat "$TMP/chat/$VID.json" 600 50
OUT=$(PATH="$TMP/bin:$PATH" CHAT_DIR="$TMP/chat" MOCK_SPAN=7150 MOCK_N=500 \
      bash "$ROOT/scripts/archive-chat.sh" "$VID" --expected-duration 7200 2>&1); RC=$?
[[ $RC -eq 0 ]] && ok "partial existing recaptured to complete (exit 0)" || bad "partial recapture rc=$RC: $OUT"
N=$(jq '.messages|length' "$TMP/chat/$VID.json")
[[ "$N" -ge 500 ]] && ok "merged chat holds $N messages (partial rows kept)" || bad "merged chat shrank to $N"

VID2=SMALLERVID2
mkchat "$TMP/chat/$VID2.json" 600 50
OUT=$(PATH="$TMP/bin:$PATH" CHAT_DIR="$TMP/chat" MOCK_SPAN=300 MOCK_N=5 \
      bash "$ROOT/scripts/archive-chat.sh" "$VID2" --expected-duration 7200 2>&1); RC=$?
[[ $RC -eq 5 ]] && ok "still-partial capture exits 5 (recapture pending)" || bad "partial exit rc=$RC"
N=$(jq '.messages|length' "$TMP/chat/$VID2.json")
[[ "$N" -ge 50 ]] && ok "smaller capture never overwrote fuller partial ($N kept)" || bad "smaller overwrote: $N"

echo "── publish-catbox: dead chat_url replaced, fuller verified kept ──"
mkdir -p "$TMP/pub/data/chat" "$TMP/pub/scripts/catbox"
cp "$ROOT/scripts/catbox/upload_to_catbox.sh" "$TMP/pub/scripts/catbox/"
mkchat "$TMP/pub/data/chat/abcdefghijk.json" 7150 500
printf '%s' '[{"video_id":"abcdefghijk","duration_sec":7200,"chat_url":"http://127.0.0.1:18741/missing.json"}]' \
  > "$TMP/pub/data/recordings.json"
REPO_ROOT="$TMP/pub" CATBOX_USERHASH="" CATBOX_TEST_URL="" CHAT_VERIFY_RETRIES=1 CHAT_VERIFY_SLEEP=0 \
  python3 "$ROOT/scripts/chat/publish-catbox.py" > "$TMP/pub.log" 2>&1
grep -q 'raw.githubusercontent.com' "$TMP/pub/data/recordings.json" \
  && ok "dead chat_url replaced by repo copy" || bad "dead chat_url kept: $(cat "$TMP/pub.log")"
[[ "$(jq -r '.[0].chat_messages' "$TMP/pub/data/recordings.json")" == "500" ]] \
  && ok "expected count recorded for future checks" || bad "chat_messages not recorded"
printf '%s' '[{"video_id":"abcdefghijk","duration_sec":7200,"chat_url":"http://127.0.0.1:18741/chat.json"}]' \
  > "$TMP/pub/data/recordings.json"
REPO_ROOT="$TMP/pub" CATBOX_USERHASH="" CATBOX_TEST_URL="" CHAT_VERIFY_RETRIES=1 CHAT_VERIFY_SLEEP=0 \
  python3 "$ROOT/scripts/chat/publish-catbox.py" > "$TMP/pub2.log" 2>&1
grep -q '127.0.0.1:18741/chat.json' "$TMP/pub/data/recordings.json" \
  && ok "verified fuller/equal chat_url preserved" || bad "verified chat_url replaced"

echo "── workflow: scan beyond newest six, verify chat_url ──"
WF="$ROOT/.github/workflows/chat-archiver.yml"
grep -q 'head -n "${CHAT_MAX_ITEMS:-6}"' "$WF" \
  && bad "archiver still caps scan at newest six" || ok "archiver scans all recordings by default"
grep -q 'chat_quality.py verify-url' "$WF" && grep -q 'incomplete' "$WF" \
  && ok "archiver verifies chat_url and counts incomplete separately" \
  || bad "archiver missing verify/incomplete handling"

echo
(( FAIL > 0 )) && { echo "RESULT: ❌ $FAIL failure(s)"; exit 1; }
echo "RESULT: ✅ H9 chat completeness/merge/verify"
